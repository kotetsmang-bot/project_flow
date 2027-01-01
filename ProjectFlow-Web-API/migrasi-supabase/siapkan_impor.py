"""Siapkan SQL untuk salinan privat data operasional ProjectFlow dari Google Sheets."""

import argparse
import json
import os
from pathlib import Path
import sys
from tempfile import NamedTemporaryFile
from zipfile import BadZipFile

from baca_xlsx import baca_buku


SCHEMA = "projectflow_import"
CATALOG = Path(__file__).with_name("schema.json")


def ident(name):
    return '"' + name.replace('"', '""') + '"'


def literal(value):
    return "'" + value.replace("'", "''") + "'"


def rows_for_import(sheet, rows, spec):
    if not rows or not any(any(row) for row in rows):
        return []
    columns = spec["headers"]
    source = [col.strip() for col in rows[0]]
    populated_headers = [col for col in source if col]
    if len(populated_headers) != len(set(populated_headers)):
        raise ValueError(f"{sheet}: ada nama kolom ganda.")
    missing = set(spec["primaryKey"]) - set(source)
    if missing:
        raise ValueError(f"{sheet}: kolom kunci hilang: {', '.join(sorted(missing))}.")
    excluded = set(spec.get("exclude", []))
    positions = [source.index(col) if col in source else None for col in columns]
    key_indices = [columns.index(col) for col in spec["primaryKey"]]
    known = set(columns) | excluded
    result = []
    keys = set()
    for number, row in enumerate(rows[1:], 2):
        if not any(row):
            continue
        for index, cell in enumerate(row):
            if not cell:
                continue
            header = source[index] if index < len(source) else ""
            if header not in known:
                raise ValueError(f"{sheet}, baris {number}: kolom {index + 1} berisi data di luar skema. Periksa pemetaan sebelum impor.")
            if header in excluded:
                continue
            if "\x00" in cell or len(cell) == 32767:
                raise ValueError(f"{sheet}, baris {number}, kolom {header}: periksa karakter NUL atau batas panjang sel Excel pada sumber.")
        values = [row[i] if i is not None and i < len(row) else "" for i in positions]
        key = tuple(values[i] for i in key_indices)
        if not all(part.strip() for part in key) or key in keys:
            raise ValueError(f"{sheet}, baris {number}: kunci kosong atau ganda.")
        keys.add(key)
        result.append(values)
    return result


def write_sheet(sql, name, spec, rows, replace_snapshot=False):
    # Staging mengikuti kolom sumber agar ID, catatan, JSON dan referensi Drive tetap utuh.
    target = f"{SCHEMA}.{ident(name)}"
    temp_name = ident("pf_incoming_" + name)
    incoming = f"pg_temp.{temp_name}"
    columns = ", ".join(ident(col) for col in spec["headers"])
    column_defs = ", ".join(ident(col) + " text" for col in spec["headers"])
    key = ", ".join(ident(col) for col in spec["primaryKey"])
    sql.write(f"CREATE TABLE IF NOT EXISTS {target} ({column_defs}, PRIMARY KEY ({key}));\n")
    sql.write(f"ALTER TABLE {target} ENABLE ROW LEVEL SECURITY;\n")
    sql.write(f"REVOKE ALL ON {target} FROM PUBLIC, anon, authenticated;\n")
    if replace_snapshot:
        sql.write(f"TRUNCATE TABLE {target};\n")
    sql.write(f"CREATE TEMP TABLE {temp_name} (LIKE {target}) ON COMMIT DROP;\n")
    for start in range(0, len(rows), 100):
        batch = rows[start:start + 100]
        sql.write(f"INSERT INTO {incoming} ({columns}) VALUES\n")
        sql.write(",\n".join("(" + ", ".join(literal(cell) for cell in row) + ")" for row in batch))
        sql.write(";\n")
    sql.write(f"INSERT INTO {target} ({columns}) SELECT {columns} FROM {incoming} ON CONFLICT ({key}) DO NOTHING;\n")
    # Periksa kesetaraan nilai, termasuk baris berlebih dari impor lama. Konflik
    # menggagalkan seluruh transaksi alih-alih menimpa data yang sudah berbeda.
    sql.write(f"""DO $pf_verify$
BEGIN
  IF (SELECT count(*) FROM {target}) <> {len(rows)}
     OR EXISTS (SELECT {columns} FROM {incoming} EXCEPT SELECT {columns} FROM {target}) THEN
    RAISE EXCEPTION 'Isi tabel {name} berbeda dengan ekspor. Impor dibatalkan.';
  END IF;
END;
$pf_verify$;
""")


def prepare(path, replace_snapshot=False):
    if path.suffix.lower() != ".xlsx" or not path.is_file():
        raise ValueError("Pilih file .xlsx hasil unduhan spreadsheet ProjectFlow.")
    specs = json.loads(CATALOG.read_text(encoding="utf-8-sig"))["sheets"]
    book = baca_buku(path, nama_sheet=set(specs))
    missing = sorted(set(specs) - set(book))
    if missing:
        raise ValueError("Ekspor belum lengkap. Tab aplikasi yang belum ditemukan: " + ", ".join(missing))

    dest = path.with_suffix(".projectflow.sql")
    temporary = None
    counts = {}
    try:
        with NamedTemporaryFile(mode="w", encoding="utf-8", newline="\n",
                                dir=path.parent, prefix="pf-import-", suffix=".tmp", delete=False) as sql:
            temporary = Path(sql.name)
            sql.write("BEGIN;\nSET LOCAL standard_conforming_strings = on;\n")
            sql.write("SELECT pg_advisory_xact_lock(14637, 2511);\n")
            sql.write(f"CREATE SCHEMA IF NOT EXISTS {SCHEMA};\n")
            sql.write(f"REVOKE ALL ON SCHEMA {SCHEMA} FROM PUBLIC, anon, authenticated;\n")
            for name, spec in specs.items():
                rows = rows_for_import(name, book[name], spec)
                write_sheet(sql, name, spec, rows, replace_snapshot=replace_snapshot)
                counts[name] = len(rows)
            sql.write("COMMIT;\n")
            totals = "\n  UNION ALL\n  ".join(
                f"SELECT count(*) AS n FROM {SCHEMA}.{ident(name)}" for name in counts
            )
            sql.write(f"SELECT sum(n) AS jumlah_baris_terverifikasi FROM (\n  {totals}\n) AS totals;\n")
        os.replace(temporary, dest)
    finally:
        if temporary is not None and temporary.exists():
            temporary.unlink()
    return dest, counts


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("xlsx", type=Path, help="Lokasi ekspor .xlsx dari spreadsheet ProjectFlow aktif")
    parser.add_argument(
        "--replace-snapshot", action="store_true",
        help="Buat SQL impor final yang mengganti isi salinan projectflow_import dalam satu transaksi.",
    )
    try:
        args = parser.parse_args()
        if args.replace_snapshot:
            print("PERHATIAN: SQL yang dihasilkan akan mengosongkan dan mengisi ulang tabel projectflow_import saat dijalankan.")
            print("Spreadsheet sumber tidak disentuh. Jalankan hanya untuk snapshot final sebelum cutover.")
            if input("Ketik SINKRONKAN untuk lanjut: ").strip() != "SINKRONKAN":
                sys.exit("Impor snapshot tidak dibuat.")
        dest, counts = prepare(args.xlsx.resolve(), replace_snapshot=args.replace_snapshot)
    except (ValueError, OSError, BadZipFile) as exc:
        sys.exit(str(exc))
    for name, count in counts.items():
        print(f"{name}: {count}")
    print(f"SQL siap: {dest}")
