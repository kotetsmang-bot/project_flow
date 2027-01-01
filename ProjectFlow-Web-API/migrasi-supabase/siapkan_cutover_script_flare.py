"""Siapkan pemindahan snapshot Script dengan cadangan dan pemeriksaan transaksi.

Hanya menghasilkan SQL lokal. Tidak menghubungi Supabase atau mengubah sumber.
"""

import argparse
import hashlib
import json
import re
from datetime import datetime
from pathlib import Path

from baca_xlsx import baca_buku


def ident(value):
    return '"' + value.replace('"', '""') + '"'


def literal(value):
    if "\x00" in value or len(value) == 32767:
        raise ValueError("Ada sel yang tidak aman atau mencapai batas panjang Excel.")
    return "'" + value.replace("'", "''") + "'"


def prepare(xlsx, metadata, backup_schema, output):
    if not re.fullmatch(r"projectflow_backup_[0-9_]+", backup_schema):
        raise ValueError("Nama cadangan tidak valid.")
    columns = json.loads(metadata.read_text(encoding="utf-8-sig"))
    specs = json.loads(Path(__file__).with_name("schema.json").read_text(encoding="utf-8-sig"))["sheets"]
    book = baca_buku(xlsx)
    if set(book) != set(columns):
        raise ValueError("Daftar tab sumber berbeda dari tabel Flare. Periksa pemetaan dahulu.")
    keys = {name: specs.get(name, {}).get("primaryKey", ["id"]) for name in columns}
    data = {}
    for name, types in columns.items():
        rows = book[name]
        if not rows:
            raise ValueError(f"{name}: header tidak ditemukan.")
        headers = rows[0]
        if len(headers) != len(set(headers)):
            raise ValueError(f"{name}: header ganda.")
        fields = []
        for header in headers:
            if not header:
                continue
            if name == "Users" and re.search(r"pass|secret|token", header, re.I):
                continue
            if header not in types:
                raise ValueError(f"{name}: kolom {header} belum dipetakan.")
            if types[header] not in ("text", "timestamp with time zone"):
                raise ValueError(f"{name}: tipe {header} belum didukung.")
            fields.append(header)
        if not all(key in fields for key in keys[name]):
            raise ValueError(f"{name}: kolom kunci hilang.")
        positions = {field: headers.index(field) for field in fields}
        result, seen = [], set()
        for row in rows[1:]:
            if not any(row):
                continue
            if any(value and i >= len(headers) for i, value in enumerate(row)):
                raise ValueError(f"{name}: ada data di luar header.")
            values = {field: row[i] if i < len(row) else "" for field, i in positions.items()}
            key = tuple(values[field] for field in keys[name])
            if not all(part.strip() for part in key) or key in seen:
                raise ValueError(f"{name}: kunci kosong atau ganda.")
            seen.add(key)
            for field, value in values.items():
                literal(value)
                if types[field] == "timestamp with time zone":
                    try:
                        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
                        if parsed.tzinfo is None:
                            raise ValueError()
                    except ValueError:
                        raise ValueError(f"{name}: waktu {field} harus memiliki zona waktu.") from None
            if name == "JobOrderMessages" and not 1 <= len(values["message"]) <= 2000:
                raise ValueError("Pesan Job Order di luar batas panjang.")
            result.append([values[field] for field in fields])
        data[name] = (fields, result)

    def target(name):
        return "projectflow_import." + ident(name)

    def stage(name):
        return "pg_temp." + ident("pf_stage_" + name)

    def backup(name):
        return backup_schema + "." + ident(name)

    lines = ["BEGIN;", "SET LOCAL standard_conforming_strings = on;",
             "SET LOCAL lock_timeout = '3s';",
             "-- Semua nilai berasal dari snapshot Script. Kredensial login tidak diimpor."]
    for name, (fields, rows) in data.items():
        cols = ", ".join(map(ident, fields))
        lines.append(f"CREATE TEMP TABLE {ident('pf_stage_' + name)} (LIKE {target(name)} INCLUDING DEFAULTS) ON COMMIT DROP;")
        for offset in range(0, len(rows), 100):
            values = ",\n".join("(" + ", ".join(map(literal, row)) + ")" for row in rows[offset:offset + 100])
            lines.append(f"INSERT INTO {stage(name)} ({cols}) VALUES\n{values};")

    # Kunci diperoleh setelah persiapan agar periode penguncian singkat.
    lines.append(f'LOCK TABLE {target("TaskProgressUpdates")}, {target("TaskProgressReviews")} IN ACCESS EXCLUSIVE MODE NOWAIT;')
    all_targets = ", ".join([*(target(name) for name in data), "public.projectflow_app_users"])
    lines.append(f"LOCK TABLE {all_targets} IN SHARE ROW EXCLUSIVE MODE NOWAIT;")
    checks = []
    for name in [*data, "AppUsers"]:
        live = target(name) if name != "AppUsers" else "public.projectflow_app_users"
        saved = backup(name)
        checks.append(
            f"IF EXISTS ((SELECT * FROM {live} EXCEPT ALL SELECT * FROM {saved}) "
            f"UNION ALL (SELECT * FROM {saved} EXCEPT ALL SELECT * FROM {live})) THEN "
            f"RAISE EXCEPTION 'Cadangan {name} sudah berubah; pemindahan dibatalkan.'; END IF;"
        )
    checks.extend([
        f"""IF EXISTS (
          SELECT 1 FROM {stage("Users")} s JOIN public.projectflow_app_users p
          ON p.legacy_user_id = s."id" OR lower(trim(p.username)) = lower(trim(s."username"))
          WHERE p.legacy_user_id <> s."id" OR lower(trim(p.username)) <> lower(trim(s."username"))
        ) THEN RAISE EXCEPTION 'ID dan username akun bertabrakan.'; END IF;""",
        f"""IF EXISTS (
          SELECT 1 FROM {stage("Users")} s JOIN {target("Users")} u
          ON u."id" = s."id" OR lower(trim(u."username")) = lower(trim(s."username"))
          WHERE u."id" <> s."id" OR lower(trim(u."username")) <> lower(trim(s."username"))
        ) THEN RAISE EXCEPTION 'Direktori akun memiliki ID atau username ganda.'; END IF;""",
        f"""IF EXISTS (
          SELECT 1 FROM {stage("Users")} s
          WHERE NOT EXISTS (SELECT 1 FROM public.projectflow_app_users p WHERE p.legacy_user_id = s."id")
            AND (lower(trim(s."role")) NOT IN ('admin','director','project_manager','supervisor','coordinator','technician','rnd','warehouse')
              OR lower(trim(s."status")) NOT IN ('active','inactive')
              OR lower(trim(s."username")) !~ '^[a-z0-9._@-]{{3,60}}$'
              OR EXISTS (SELECT 1 FROM auth.users a WHERE lower(trim(a.email)) = lower(trim(s."email")) AND nullif(trim(s."email"), '') IS NOT NULL)
              OR EXISTS (SELECT 1 FROM public.projectflow_app_users p WHERE lower(trim(p.email)) = lower(trim(s."email")) AND nullif(trim(s."email"), '') IS NOT NULL))
        ) THEN RAISE EXCEPTION 'Profil baru perlu ditinjau sebelum aktivasi.'; END IF;""",
    ])
    for name in ("Activity", "RoleMenuPermissions"):
        fields, _ = data[name]
        cols = ", ".join(map(ident, fields))
        if name == "RoleMenuPermissions":
            checks.append(
                f"IF EXISTS ((SELECT {cols} FROM {stage(name)} EXCEPT ALL SELECT {cols} FROM {target(name)}) "
                f"UNION ALL (SELECT {cols} FROM {target(name)} EXCEPT ALL SELECT {cols} FROM {stage(name)})) "
                "THEN RAISE EXCEPTION 'Izin menu berubah; perlu ditinjau.'; END IF;"
            )
        else:
            match = " AND ".join(f"s.{ident(k)} = t.{ident(k)}" for k in keys[name])
            a = ", ".join("s." + ident(k) for k in fields)
            b = ", ".join("t." + ident(k) for k in fields)
            checks.append(
                f"IF EXISTS (SELECT 1 FROM {stage(name)} s JOIN {target(name)} t ON {match} "
                f"WHERE ROW({a}) IS DISTINCT FROM ROW({b})) THEN "
                "RAISE EXCEPTION 'Riwayat aktivitas memiliki ID berbeda isi.'; END IF;"
            )
    lines.append("DO $pf_preflight$ BEGIN\n" + "\n".join(checks) + "\nEND; $pf_preflight$;")

    # Riwayat lama dapat memuat progres 0%. Guard untuk pengajuan baru
    # dipulihkan dalam transaksi yang sama setelah riwayat historis disalin.
    guards = [
        ("TaskProgressUpdates", "projectflow_task_progress_nonzero_guard"),
        ("TaskProgressReviews", "projectflow_task_progress_review_nonzero_guard"),
    ]
    for name, trigger in guards:
        lines.append(f"ALTER TABLE {target(name)} DISABLE TRIGGER {ident(trigger)};")
    preserved = {"Users", "RoleMenuPermissions", "Activity"}
    for name in data:
        if name not in preserved:
            lines.append(f"DELETE FROM {target(name)};")
    for name, (fields, _) in data.items():
        if name == "RoleMenuPermissions":
            continue
        cols = ", ".join(map(ident, fields))
        conflict = ""
        if name in ("Users", "Activity"):
            key = ", ".join(map(ident, keys[name]))
            conflict = f" ON CONFLICT ({key}) DO NOTHING"
        lines.append(f"INSERT INTO {target(name)} ({cols}) SELECT {cols} FROM {stage(name)}{conflict};")
    for name, trigger in guards:
        lines.append(f"ALTER TABLE {target(name)} ENABLE TRIGGER {ident(trigger)};")
    lines.append(f"""INSERT INTO public.projectflow_app_users (
      legacy_user_id, username, email, full_name, department, position, phone, role,
      additional_roles, avatar, status, password_reset_required
    )
    SELECT trim(s."id"), lower(trim(s."username")), nullif(lower(trim(s."email")), ''),
      coalesce(s."fullName", ''), coalesce(s."department", ''), coalesce(s."position", ''),
      coalesce(s."phone", ''), lower(trim(s."role")),
      coalesce(nullif(trim(s."additionalRoles"), ''), '[]'), coalesce(s."avatar", ''),
      lower(trim(s."status")), true
    FROM {stage("Users")} s
    WHERE NOT EXISTS (SELECT 1 FROM public.projectflow_app_users p WHERE p.legacy_user_id = trim(s."id"));""")
    verification = []
    for name, (fields, _) in data.items():
        if name == "Users":
            continue
        cols = ", ".join(map(ident, fields))
        verification.append(
            f"IF EXISTS (SELECT {cols} FROM {stage(name)} EXCEPT ALL SELECT {cols} FROM {target(name)}) "
            f"THEN RAISE EXCEPTION 'Verifikasi {name} gagal.'; END IF;"
        )
        if name not in preserved:
            verification.append(
                f"IF (SELECT count(*) FROM {stage(name)}) <> (SELECT count(*) FROM {target(name)}) "
                f"THEN RAISE EXCEPTION 'Jumlah {name} tidak cocok.'; END IF;"
            )
    verification.append(
        f'IF EXISTS (SELECT 1 FROM {stage("Users")} s WHERE NOT EXISTS '
        '(SELECT 1 FROM public.projectflow_app_users p WHERE p.legacy_user_id = trim(s."id") '
        'AND lower(trim(p.username)) = lower(trim(s."username")))) '
        "THEN RAISE EXCEPTION 'Profil pengguna belum lengkap.'; END IF;"
    )
    lines.append("DO $pf_verify$ BEGIN\n" + "\n".join(verification) + "\nEND; $pf_verify$;")
    lines.append("COMMIT;")
    sql = "\n".join(lines) + "\n"
    if len(sql.encode("utf-8")) > 900_000:
        raise ValueError("SQL terlalu besar untuk satu transaksi melalui konektor.")
    output.write_text(sql, encoding="utf-8")
    return {name: len(rows) for name, (_, rows) in data.items()}, hashlib.sha256(xlsx.read_bytes()).hexdigest()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("xlsx", type=Path)
    parser.add_argument("metadata", type=Path)
    parser.add_argument("backup_schema")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    counts, checksum = prepare(args.xlsx, args.metadata, args.backup_schema, args.output)
    print(f"SQL siap. Tabel {len(counts)}, baris sumber {sum(counts.values())}, SHA256 sumber {checksum}.")
