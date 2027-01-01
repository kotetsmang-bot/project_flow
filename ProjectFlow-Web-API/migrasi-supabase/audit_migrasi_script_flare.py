"""Bandingkan ekspor Script dengan cadangan Flare secara lokal, tanpa mengubah keduanya."""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path

from baca_xlsx import baca_buku


def records(book, name):
    rows = book.get(name, [])
    if not rows:
        return []
    headers = rows[0]
    if len(headers) != len(set(headers)):
        raise ValueError(f"{name}: nama kolom ganda")
    return [dict(zip(headers, row)) for row in rows[1:] if any(row)]


def normalize(value):
    return str(value or "").strip().casefold()


def escape(value):
    return str(value or "").replace("|", "\\|").replace("\n", " ")


def valid_progress(value):
    try:
        return 1 <= float(value or 0) <= 100
    except (TypeError, ValueError):
        return False


def make_report(xlsx, backup):
    book = baca_buku(xlsx)
    snapshot = json.loads(backup.read_text(encoding="utf-8-sig"))
    live = snapshot["tables"]
    if snapshot.get("project_ref") != "rbdqwkokjryjkkdnzodi":
        raise ValueError("Cadangan berasal dari proyek Supabase yang berbeda.")
    source = {name: records(book, name) for name in book}
    lines = [
        "# Pemeriksaan migrasi Script ke Flare",
        "",
        f"Ekspor sumber: `{xlsx.name}`.",
        f"Cadangan Flare: `{backup.name}`, diambil {snapshot['captured_at']}.",
        "",
        "Pemeriksaan ini hanya membaca berkas. Belum ada data bisnis yang dipindahkan.",
        "",
        "## Jumlah data",
        "",
        "| Bagian | Script | Flare |",
        "| --- | ---: | ---: |",
    ]
    for name in sorted(source):
        lines.append(f"| {escape(name)} | {len(source[name])} | {len(live.get(name, []))} |")

    lines.extend(["", "## Kecocokan yang perlu ditinjau", ""])
    for name, label in (("Projects", "name"), ("JobOrders", "jobOrderNo")):
        by_label = defaultdict(list)
        for row in source[name]:
            if normalize(row.get(label)):
                by_label[normalize(row.get(label))].append(row)
        for target in live.get(name, []):
            for original in by_label.get(normalize(target.get(label)), []):
                if original.get("id") == target.get("id"):
                    continue
                differing = sorted(
                    key for key in set(original) & set(target)
                    if str(original.get(key) or "") != str(target.get(key) or "")
                )
                lines.append(
                    f"- **{name}** · {escape(original.get(label))} memiliki ID berbeda. "
                    f"Kolom berbeda: {', '.join(differing)}."
                )
                if name == "JobOrders":
                    lines.append(
                        f"  Judul di Script: {escape(original.get('title'))}. "
                        f"Judul di Flare: {escape(target.get('title'))}."
                    )

    lines.extend(["", "## Akun dan persetujuan", ""])
    profiles = {normalize(p.get("username")): p for p in live["app_users"]}
    missing = []
    for user in source.get("Users", []):
        username = normalize(user.get("username"))
        profile = profiles.get(username)
        if not profile:
            missing.append(username)
            continue
        if normalize(user.get("role")) != normalize(profile.get("role")):
            lines.append(
                f"- Role {escape(username)} berbeda, Script {escape(user.get('role'))}, "
                f"Flare {escape(profile.get('role'))}. Pertahankan akses Flare sampai ditinjau."
            )
    lines.append(f"- Akun Script yang belum ada di direktori Flare: {len(missing)}.")
    for username in missing:
        lines.append(f"  Username untuk aktivasi melalui admin: {escape(username)}.")
    invalid = [
        row for row in source.get("TaskProgressUpdates", [])
        if not valid_progress(row.get("requestedProgress"))
    ]
    invalid_ids = {row.get("id") for row in invalid}
    approved = sum(
        normalize(row.get("decision")) == "approved" and row.get("updateId") in invalid_ids
        for row in source.get("TaskProgressReviews", [])
    )
    lines.append(
        f"- Riwayat progres di luar rentang 1–100%: {len(invalid)}; "
        f"persetujuan terkait: {approved}. Nilainya perlu dipertahankan sebagai riwayat "
        "atau diperbaiki berdasarkan bukti."
    )

    lines.extend(["", "## Pemeriksaan hubungan data sumber", ""])
    links = [
        ("Tasks", "projectId", "Projects"), ("Subtasks", "taskId", "Tasks"),
        ("Subtasks", "parentSubtaskId", "Subtasks"),
        ("TaskProgressUpdates", "taskId", "Tasks"),
        ("TaskProgressEvidence", "updateId", "TaskProgressUpdates"),
        ("TaskProgressReviews", "updateId", "TaskProgressUpdates"),
        ("JobOrderHistory", "jobOrderId", "JobOrders"),
        ("JobOrderEvidence", "jobOrderId", "JobOrders"),
        ("JobOrderMessages", "jobOrderId", "JobOrders"),
        ("FieldFormEvidence", "fieldFormId", "FieldForms"),
        ("Comments", "taskId", "Tasks"), ("Materials", "projectId", "Projects"),
        ("Materials", "taskId", "Tasks"), ("Materials", "subtaskId", "Subtasks"),
        ("Materials", "jobOrderId", "JobOrders"),
        ("ToolTransactions", "materialId", "Materials"),
    ]
    for child, field, parent in links:
        ids = {row.get("id") for row in source.get(parent, [])}
        references = [row[field] for row in source.get(child, []) if row.get(field)]
        missing_count = sum(value not in ids for value in references)
        if missing_count:
            lines.append(f"- {child}.{field}: {missing_count} referensi tidak ditemukan.")
    if lines[-1] == "## Pemeriksaan hubungan data sumber":
        lines.append("Semua hubungan yang diperiksa ditemukan di ekspor sumber.")

    lines.extend([
        "", "## Sebelum pindah pengguna", "",
        "1. Tentukan penanganan proyek dan nomor JO yang cocok di atas.",
        "2. Pertahankan akun Auth dan hak akses Flare yang sudah berjalan.",
        "3. Hentikan sementara perubahan di Script, lalu unduh ekspor terakhir.",
        "4. Periksa kembali akses file Drive dan penyimpanan bukti.",
        "5. Jalankan migrasi terkontrol dan periksa hasil sebelum mengarahkan pengguna.",
        "",
        "Cadangan ini mencakup data tabel dan profil aplikasi. Berkas Drive/Storage, "
        "skema database, dan kredensial Supabase Auth tidak termasuk.",
    ])
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("xlsx", type=Path)
    parser.add_argument("backup", type=Path)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    report = make_report(args.xlsx, args.backup)
    args.report.write_text(report, encoding="utf-8")
    print(f"Laporan pemeriksaan tersimpan di {args.report}")


if __name__ == "__main__":
    main()
