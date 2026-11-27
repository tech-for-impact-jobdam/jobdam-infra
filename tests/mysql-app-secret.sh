#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
workspace=$(mktemp -d)
trap 'rm -rf -- "$workspace"' EXIT
mkdir "$workspace/bin" "$workspace/case"
# MOCK_APP / MOCK_MIGRATOR: a value, "missing" (ParameterNotFound) or "failure".
cat > "$workspace/bin/aws" <<'MOCK'
#!/usr/bin/env bash
while [[ $# -gt 0 && "$1" != --name ]]; do shift; done
case "$2" in
    /jobdam/dev/mysql/app-password) value=$MOCK_APP ;;
    /jobdam/dev/mysql/migrator-password) value=$MOCK_MIGRATOR ;;
    *) exit 1 ;;
esac
case "$value" in
    missing) echo "An error occurred (ParameterNotFound) when calling the GetParameter operation" >&2; exit 254 ;;
    failure) echo "AccessDenied" >&2; exit 254 ;;
esac
printf '%s\n' "$value"
MOCK
cat > "$workspace/bin/docker" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == ps ]]; then
    if [[ "$MOCK_DB" != absent ]]; then echo test-db; fi
elif [[ "$1" == exec ]]; then
    IFS= read -r provided
    case " $* " in
        *" jobdam_app "*) expected=$MOCK_APP ;;
        *" jobdam_migrator "*) expected=$MOCK_MIGRATOR ;;
        *) exit 1 ;;
    esac
    [[ "$MOCK_DB" == accept && "$provided" == "$expected" ]] || exit 1
else
    exit 1
fi
MOCK
chmod +x "$workspace/bin/"*
export PATH="$workspace/bin:$PATH"
export MOCK_DB=absent MOCK_APP=missing MOCK_MIGRATOR=missing
app=$(printf '%064d' 1)
migrator=$(printf '%064d' 2)
cd "$workspace/case"
source "$repo/scripts/deploy-common.sh"

check_output() {
    [[ "$output" != *"$app"* && "$output" != *"$migrator"* ]] || { echo "Secret leaked in output"; exit 1; }
    [[ -z "$(find secrets -name '.mysql-app.*' -print)" ]] || { echo "Temporary files left"; exit 1; }
}
no_copies() {
    [[ ! -e secrets/mysql-app-password && ! -e secrets/mysql-migrator-password ]]
}

output=$(sync_mysql_app_secrets 2>&1)
check_output
no_copies
[[ "$output" == *"not configured"* ]]
if app_db_configured; then exit 1; fi  # `! cmd` would not trip set -e
select_compose compose
[[ "${compose[*]}" == "docker compose -p jobdam-dev -f compose.dev.yaml" ]]
echo "PASS: absent Parameters only warn and keep the base Compose stack"

export MOCK_APP=$app
if output=$(sync_mysql_app_secrets 2>&1); then exit 1; fi
check_output
no_copies
echo "PASS: only one Parameter present stops without installing anything"

export MOCK_MIGRATOR=$migrator
output=$(sync_mysql_app_secrets 2>&1)
check_output
cmp -s secrets/mysql-app-password <(printf '%s\n' "$app")
cmp -s secrets/mysql-migrator-password <(printf '%s\n' "$migrator")
[[ "$(stat -c %a secrets/mysql-app-password)" == 444 && "$(stat -c %a secrets/mysql-migrator-password)" == 444 ]]
app_db_configured
select_compose compose
[[ "${compose[*]}" == "docker compose -p jobdam-dev -f compose.dev.yaml -f compose.dev-db.yaml" ]]
select_compose staged /tmp/stage
[[ "${staged[*]}" == "docker compose -p jobdam-dev -f /tmp/stage/compose.dev.yaml -f /tmp/stage/compose.dev-db.yaml" ]]
inode=$(stat -c %i secrets/mysql-app-password)
export MOCK_DB=accept
output=$(sync_mysql_app_secrets 2>&1)
check_output
[[ "$inode" == "$(stat -c %i secrets/mysql-app-password)" ]]
echo "PASS: retrieval, 0444 copies, DB authentication, inode preservation and DB override selection"

export MOCK_APP=failure
if output=$(sync_mysql_app_secrets 2>&1); then exit 1; fi
check_output
cmp -s secrets/mysql-app-password <(printf '%s\n' "$app")
export MOCK_APP=missing MOCK_MIGRATOR=missing
if output=$(sync_mysql_app_secrets 2>&1); then exit 1; fi
check_output
cmp -s secrets/mysql-app-password <(printf '%s\n' "$app")
echo "PASS: retrieval failure or deleted Parameters keep the current copies and stop"

export MOCK_APP=invalid MOCK_MIGRATOR=$migrator
if output=$(sync_mysql_app_secrets 2>&1); then exit 1; fi
check_output
cmp -s secrets/mysql-app-password <(printf '%s\n' "$app")
echo "PASS: invalid Parameter is rejected"

export MOCK_APP=$(printf '%064d' 3)
if output=$(sync_mysql_app_secrets 2>&1); then exit 1; fi
[[ "$output" != *"$MOCK_APP"* ]]
check_output
cmp -s secrets/mysql-app-password <(printf '%s\n' "$app")
echo "PASS: changed Parameter cannot overwrite an existing copy"

rm -f secrets/mysql-app-password secrets/mysql-migrator-password
export MOCK_APP=$app MOCK_DB=reject
if output=$(sync_mysql_app_secrets 2>&1); then exit 1; fi
check_output
no_copies
echo "PASS: DB authentication failure installs neither credential"
