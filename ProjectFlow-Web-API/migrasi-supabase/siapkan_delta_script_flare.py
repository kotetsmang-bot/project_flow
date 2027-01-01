"""Siapkan sinkronisasi tambahan tanpa menimpa perubahan Flare yang berbeda."""

import argparse
import hashlib
import json
import re
from pathlib import Path

from baca_xlsx import baca_buku


def ident(text):
    return '"' + text.replace('"', '""') + '"'


def literal(text):
    if "\x00" in text or len(text) == 32767:
        raise ValueError("Ada sel yang perlu diperiksa.")
    return "'" + text.replace("'", "''") + "'"


def index(rows, name):
    if not rows:
        raise ValueError(f"{name}: header hilang.")
    headers = rows[0]
    if "id" not in headers or len(headers) != len(set(headers)):
        raise ValueError(f"{name}: kunci atau header tidak valid.")
    fields = [i for i, col in enumerate(headers) if col and not re.search(r"pass|secret|token", col, re.I)]
    result = {}
    for row in rows[1:]:
        if not any(row):
            continue
        item = {headers[i]: row[i] if i < len(row) else "" for i in fields}
        key = item["id"]
        if not key.strip() or key in result:
            raise ValueError(f"{name}: ID kosong atau ganda.")
        result[key] = item
    return [headers[i] for i in fields], result


def prepare(before, after, metadata, backup_schema, output):
    if not re.fullmatch(r"projectflow_delta_backup_[0-9_]+", backup_schema):
        raise ValueError("Nama cadangan tidak valid.")
    types = json.loads(metadata.read_text(encoding="utf-8-sig"))
    old, new = baca_buku(before), baca_buku(after)
    if set(old) != set(new) or set(new) != set(types):
        raise ValueError("Daftar tab berubah. Periksa pemetaan terlebih dahulu.")
    changes = {}
    for name in sorted(new):
        if old[name] == new[name]:
            continue
        if name in ("Users", "RoleMenuPermissions"):
            raise ValueError(f"{name} berubah. Tinjau akun dan izin secara terpisah.")
        a_fields, a = index(old[name], name)
        b_fields, b = index(new[name], name)
        if a_fields != b_fields or any(types[name].get(c) != "text" for c in a_fields):
            raise ValueError(f"{name}: struktur atau tipe kolom perlu ditinjau.")
        if set(a) - set(b):
            raise ValueError(f"{name}: ada data yang dihapus di Script. Perlu keputusan terpisah.")
        updates = [(k, a[k], b[k]) for k in a.keys() & b.keys() if a[k] != b[k]]
        inserts = [b[k] for k in b.keys() - a.keys()]
        if updates or inserts:
            changes[name] = (b_fields, sorted(updates), sorted(inserts, key=lambda x: x["id"]))

    if not changes:
        output.write_text("-- Tidak ada perubahan data.\n", encoding="utf-8")
        return {}
    tag = "$pf_delta_" + hashlib.sha256(after.read_bytes()).hexdigest()[:16] + "$"
    lines = ["BEGIN;", "SET LOCAL standard_conforming_strings = on;", "SET LOCAL lock_timeout = '3s';"]
    targets = ["projectflow_import." + ident(n) for n in changes]
    lines.append("LOCK TABLE " + ", ".join(targets) + " IN SHARE ROW EXCLUSIVE MODE NOWAIT;")
    lines.append(f"CREATE SCHEMA {backup_schema};")
    lines.append(f"REVOKE ALL ON SCHEMA {backup_schema} FROM PUBLIC, anon, authenticated;")
    for name, target in zip(changes, targets):
        saved = backup_schema + "." + ident(name)
        lines.append(f"CREATE TABLE {saved} AS SELECT * FROM {target};")
        lines.append(f"ALTER TABLE {saved} ENABLE ROW LEVEL SECURITY;")
        lines.append(f"REVOKE ALL ON TABLE {saved} FROM PUBLIC, anon, authenticated;")

    def match(fields, row):
        columns = ", ".join("t." + ident(c) for c in fields)
        values = ", ".join(literal(row[c]) for c in fields)
        return f"ROW({columns}) IS NOT DISTINCT FROM ROW({values})"

    statements = []
    for name, (fields, updates, inserts) in changes.items():
        target = "projectflow_import." + ident(name)
        cols = ", ".join(map(ident, fields))
        for key, old_row, new_row in updates:
            key_sql = literal(key)
            old_match, new_match = match(fields, old_row), match(fields, new_row)
            assignments = ", ".join(
                f"{ident(c)} = {literal(new_row[c])}" for c in fields if old_row[c] != new_row[c]
            )
            statements.append(
                f"IF EXISTS (SELECT 1 FROM {target} t WHERE t.\"id\" = {key_sql} AND {new_match}) THEN NULL; "
                f"ELSIF EXISTS (SELECT 1 FROM {target} t WHERE t.\"id\" = {key_sql} AND {old_match}) THEN "
                f"UPDATE {target} SET {assignments} WHERE \"id\" = {key_sql}; "
                f"ELSE RAISE EXCEPTION 'Konflik perubahan {name}; sinkronisasi dibatalkan.'; END IF;"
            )
        for row in inserts:
            key_sql = literal(row["id"])
            new_match = match(fields, row)
            values = ", ".join(literal(row[c]) for c in fields)
            statements.append(
                f"IF EXISTS (SELECT 1 FROM {target} t WHERE t.\"id\" = {key_sql} AND {new_match}) THEN NULL; "
                f"ELSIF EXISTS (SELECT 1 FROM {target} t WHERE t.\"id\" = {key_sql}) THEN "
                f"RAISE EXCEPTION 'ID {name} sudah berbeda di Flare.'; ELSE "
                f"INSERT INTO {target} ({cols}) VALUES ({values}); END IF;"
            )
        for row in [*(x[2] for x in updates), *inserts]:
            statements.append(
                f"IF NOT EXISTS (SELECT 1 FROM {target} t WHERE t.\"id\" = {literal(row['id'])} "
                f"AND {match(fields, row)}) THEN RAISE EXCEPTION 'Verifikasi {name} gagal.'; END IF;"
            )
    body = "\n".join(statements)
    if tag in body:
        raise ValueError("Pemisah SQL bertabrakan dengan isi data.")
    lines.append(f"DO {tag} BEGIN\n{body}\nEND; {tag};")
    lines.append("COMMIT;")
    output.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return {n: {"changed": len(v[1]), "added": len(v[2])} for n, v in changes.items()}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("before", "after", "metadata"):
        parser.add_argument(name, type=Path)
    parser.add_argument("backup_schema")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    print(json.dumps(prepare(args.before, args.after, args.metadata, args.backup_schema, args.output)))
