#!/usr/bin/env bash
# Preflight check for running dbt and Terraform against Snowflake locally.
# Verifies configuration only; it never prints or transmits key material.
set -uo pipefail

cd "$(dirname "$0")/.."
fail=0
ok()   { echo "  ok    $1"; }
bad()  { echo "  FAIL  $1"; fail=1; }

echo "Checking local setup..."

if [ -f .env ]; then ok ".env found"; else bad ".env missing (cp .env.example .env)"; fi

if [ -f .env ]; then
  set -a; . ./.env; set +a
  for v in SNOWFLAKE_ACCOUNT SNOWFLAKE_USER SNOWFLAKE_PRIVATE_KEY_PATH; do
    if [ -n "${!v:-}" ]; then ok "$v is set"; else bad "$v is empty"; fi
  done

  key="${SNOWFLAKE_PRIVATE_KEY_PATH:-}"
  if [ -n "$key" ] && [ -f "$key" ]; then
    ok "private key file exists"
    perms=$(stat -f '%Lp' "$key" 2>/dev/null || stat -c '%a' "$key")
    if [ "$perms" = "600" ] || [ "$perms" = "400" ]; then ok "key permissions $perms"; else bad "key permissions $perms (run: chmod 600 \"$key\")"; fi
    if head -1 "$key" | grep -q "BEGIN PRIVATE KEY"; then ok "key is PKCS#8 (unencrypted)"; else bad "key is not an unencrypted PKCS#8 file (expected 'BEGIN PRIVATE KEY')"; fi
    case "$key" in
      "$PWD"/*) bad "key is inside the repository; move it outside" ;;
      *) ok "key is outside the repository" ;;
    esac
  else
    bad "private key not found at SNOWFLAKE_PRIVATE_KEY_PATH"
  fi
fi

for t in git python3 openssl; do
  if command -v "$t" >/dev/null; then ok "$t installed"; else bad "$t missing"; fi
done
for t in dbt terraform; do
  if command -v "$t" >/dev/null || [ -x ".venv/bin/$t" ]; then ok "$t installed"; else echo "  note  $t not found (make setup installs dbt; install terraform separately)"; fi
done

if [ "$fail" -eq 0 ]; then echo "Ready. Next: make dbt-debug"; else echo "Fix the items above, then re-run."; fi
exit "$fail"
