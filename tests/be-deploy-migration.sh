#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
workspace=$(mktemp -d)
trap 'rm -rf -- "$workspace"' EXIT
mkdir -p "$workspace/bin" "$workspace/case/scripts" "$workspace/case/secrets"
export REAL_COMMON="$repo/scripts/deploy-common.sh"
export MOCK_LOG="$workspace/compose.log"
# Records every compose action that matters: migration runs and backend swaps.
cat > "$workspace/bin/docker" <<'MOCK'
#!/usr/bin/env bash
[[ "$1" == compose ]] || exit 0
files=$(printf '%s ' "$@" | grep -o 'compose.dev-db.yaml' || true)
if [[ " $* " == *" run "* ]]; then
    printf 'migrate %s %s\n' "$BE_IMAGE" "$files" >> "$MOCK_LOG"
    [[ "$MOCK_MIGRATE" == success ]]
elif [[ " $* " == *" exec "* ]]; then
    IFS= read -r provided
    [[ "$MOCK_DUMP" == success && "$provided" == "$(printf '%064d' 9)" ]] || exit 1
    echo "-- MySQL dump of jobdam"
elif [[ " $* " == *" up "* ]]; then
    printf 'up %s %s\n' "$BE_IMAGE" "$files" >> "$MOCK_LOG"
fi
MOCK
chmod +x "$workspace/bin/docker"
export PATH="$workspace/bin:$PATH"
cd "$workspace/case"
registry=578631215504.dkr.ecr.ap-southeast-2.amazonaws.com
old=$registry/jobdam-be:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
new=$registry/jobdam-be:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
broken=$registry/jobdam-be:cccccccccccccccccccccccccccccccccccccccc
printf 'FE_IMAGE=%s/jobdam-fe:%s\nBE_IMAGE=%s\n' "$registry" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "$old" > .images.env
printf 'BE_BASE_URL=http://backend:4000/api\n' > .frontend.env
cp "$repo/scripts/deploy-be.sh" scripts/deploy-be.sh
printf '# Auth parameters are covered in test_backend_auth.py\n' > scripts/render-backend-auth.py
cat > scripts/deploy-common.sh <<'MOCK'
source "$REAL_COMMON"
sync_mysql_root_secret() { :; }
sync_mysql_app_secrets() { :; }
sync_provider_secrets() { :; }
ecr_login() { :; }
ensure_evidence_dir() { :; }
maintain_dev_images() { :; }
backup_app_db() { echo "backups/jobdam-test-$1.sql"; }
verify_internal() { :; }
verify_frontend() { :; }
verify_backend_recommendation() { :; }
verify_backend_db() { [[ "$BE_IMAGE" != *:cccccccccccccccccccccccccccccccccccccccc ]]; }
MOCK
export MOCK_MIGRATE=success
deploy() {
    : > "$MOCK_LOG"
    if ! bash scripts/deploy-be.sh "$1" > "$workspace/output" 2>&1; then
        cat "$workspace/output" >&2
        return 1
    fi
}

deploy "$new"
[[ "$(cat "$MOCK_LOG")" == "up $new " ]]
grep -qx "BE_IMAGE=$new" .images.env
grep -q 'migration skipped' "$workspace/output"
echo "PASS: without app DB accounts the backend deploys with no backup or migration"

printf '%064d\n' 1 > secrets/mysql-app-password
printf '%064d\n' 2 > secrets/mysql-migrator-password
cp .images.env "$workspace/previous-images.env"
export MOCK_MIGRATE=failure
if deploy "$old"; then echo "Failed migration incorrectly reported success"; exit 1; fi
[[ "$(cat "$MOCK_LOG")" == "migrate $old compose.dev-db.yaml" ]]
cmp -s .images.env "$workspace/previous-images.env"
grep -q 'backend was NOT replaced' "$workspace/output"
grep -q 'backups/jobdam-test-aaaaaaaaaaaa.sql' "$workspace/output"
echo "PASS: failed migration leaves the running backend and image state untouched"

export MOCK_MIGRATE=success
deploy "$old"
[[ "$(cat "$MOCK_LOG")" == "migrate $old compose.dev-db.yaml"$'\n'"up $old compose.dev-db.yaml" ]]
grep -qx "BE_IMAGE=$old" .images.env
echo "PASS: migration runs with the new image before the backend is replaced"

cp .images.env "$workspace/previous-images.env"
if deploy "$broken"; then echo "Failed DB health incorrectly reported success"; exit 1; fi
[[ "$(tail -n 1 "$MOCK_LOG")" == "up $old compose.dev-db.yaml" ]]
cmp -s .images.env "$workspace/previous-images.env"
grep -q 'migrations are NOT rolled back' "$workspace/output"
echo "PASS: failed DB health rolls back the image and states the schema is not rolled back"

# Real backup helper: root password via stdin, 0700/0600, newest 10 kept.
printf '%064d
' 9 > secrets/mysql-root-password
mkdir -p backups
for day in 01 02 03 04 05 06 07 08 09 10 11; do
    : > "backups/jobdam-202601${day}T000000Z-old.sql"
done
export MOCK_DUMP=success
backup=$(source "$REAL_COMMON" && backup_app_db label)
[[ "$backup" == backups/jobdam-*-label.sql && -s "$backup" ]]
[[ "$(stat -c %a backups)" == 700 && "$(stat -c %a "$backup")" == 600 ]]
[[ "$(find backups -name 'jobdam-*.sql' | wc -l)" == 10 && ! -e backups/jobdam-20260102T000000Z-old.sql ]]
export MOCK_DUMP=failure
if (source "$REAL_COMMON" && backup_app_db label2) 2>/dev/null; then echo "Failed dump reported success"; exit 1; fi
[[ -z "$(find backups -name '*label2*' -o -name '.jobdam-backup.*')" ]]
echo "PASS: backup uses private files, keeps the newest 10 and leaves nothing on failure"
