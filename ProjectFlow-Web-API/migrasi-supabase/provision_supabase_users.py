"""Invite active ProjectFlow accounts to Supabase Auth without exporting passwords.

Run locally after 03_auth_profiles.sql. The service-role key is requested with
hidden input and is never saved or printed by this script.
"""
from getpass import getpass
from collections import Counter
import json
import urllib.error
import urllib.parse
import urllib.request


PROJECT_URL = "https://rbdqwkokjryjkkdnzodi.supabase.co"
REDIRECT_URL = "https://dkotets.kotetsmang.workers.dev/"


def request_json(url, key, method="GET", payload=None):
    headers = {"apikey": key, "Authorization": "Bearer " + key, "Content-Type": "application/json"}
    body = json.dumps(payload).encode("utf-8") if payload is not None else None
    request = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            raw = response.read().decode("utf-8")
            return response.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as error:
        raw = error.read().decode("utf-8", errors="replace")
        try:
            details = json.loads(raw)
        except json.JSONDecodeError:
            details = {}
        return error.code, details


def main():
    print("ProjectFlow: kirim undangan pengaturan password ke email akun aktif.")
    key = getpass("Supabase service_role key (tidak ditampilkan): ").strip()
    if not key:
        print("Dibatalkan: service_role key kosong.")
        return

    query = urllib.parse.urlencode({"select": "legacy_user_id,username,email,status", "status": "eq.active", "limit": "1000"})
    status, users = request_json(PROJECT_URL + "/rest/v1/projectflow_app_users?" + query, key)
    if status != 200 or not isinstance(users, list):
        print("Gagal membaca direktori akun dari Supabase. Periksa project dan service_role key.")
        return

    email_counts = Counter(str(user.get("email") or "").strip().lower() for user in users if str(user.get("email") or "").strip())
    invited = 0
    skipped = sum(1 for user in users if not str(user.get("email") or "").strip() or "@" not in str(user.get("email") or ""))
    failed = 0
    for user in users:
        email = str(user.get("email") or "").strip().lower()
        username = str(user.get("username") or "").strip()
        if not email or "@" not in email:
            continue
        if email_counts[email] != 1:
            skipped += 1
            continue
        invite_url = PROJECT_URL + "/auth/v1/invite?" + urllib.parse.urlencode({"redirect_to": REDIRECT_URL})
        result_status, result = request_json(invite_url, key, "POST", {"email": email, "data": {"username": username}})
        if 200 <= result_status < 300:
            invited += 1
        elif result_status in (400, 409, 422) and any(word in json.dumps(result).lower() for word in ("already", "exists", "registered")):
            skipped += 1
        else:
            failed += 1
    print("Selesai. Undangan terkirim: %d, dilewati: %d, gagal: %d." % (invited, skipped, failed))
    if skipped:
        print("Akun dilewati termasuk akun tanpa email valid atau yang sudah terdaftar di Supabase Auth.")
    if failed:
        print("Sebagian undangan gagal. Periksa konfigurasi email Supabase dan batas pengiriman undangan.")


if __name__ == "__main__":
    main()
