#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
workspace=$(mktemp -d)
trap 'rm -rf -- "$workspace"' EXIT
mkdir "$workspace/bin" "$workspace/case"
cat > "$workspace/bin/aws" <<'MOCK'
#!/usr/bin/env bash
if [[ "$MOCK_AWS" == failure ]]; then
    echo "AccessDenied" >&2
    exit 1
fi
printf '%s\n' "$MOCK_PARAMETER"
MOCK
cat > "$workspace/bin/docker" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == ps ]]; then
    if [[ "$MOCK_DB" != absent ]]; then echo test-db; fi
elif [[ "$1" == exec ]]; then
    IFS= read -r provided
    [[ "$MOCK_DB" == accept && "$provided" == "$MOCK_PARAMETER" ]] || exit 1
else
    exit 1
fi
MOCK
chmod +x "$workspace/bin/"*
export PATH="$workspace/bin:$PATH"
export MOCK_AWS=success MOCK_DB=absent
export MOCK_PARAMETER
MOCK_PARAMETER=$(printf '%064d' 1)
cd "$workspace/case"
source "$repo/scripts/deploy-common.sh"

check_output() {
    [[ "$output" != *"$MOCK_PARAMETER"* ]] || { echo "Secret leaked in output"; exit 1; }
    [[ -z "$(find secrets -name '.mysql-root-password.*' -print)" ]] || exit 1
}
output=$(sync_mysql_root_secret 2>&1)
check_output
cmp -s secrets/mysql-root-password <(printf '%s\n' "$MOCK_PARAMETER")
inode=$(stat -c %i secrets/mysql-root-password)
export MOCK_DB=accept
output=$(sync_mysql_root_secret 2>&1)
check_output
[[ "$inode" == "$(stat -c %i secrets/mysql-root-password)" ]]
echo "PASS: retrieval, restore, DB authentication and existing mount inode preservation"

export MOCK_AWS=failure
if output=$(sync_mysql_root_secret 2>&1); then exit 1; fi
check_output
cmp -s secrets/mysql-root-password <(printf '%s\n' "$MOCK_PARAMETER")
echo "PASS: retrieval failure preserves current credential"

export MOCK_AWS=success
saved=$MOCK_PARAMETER
export MOCK_PARAMETER=invalid
if output=$(sync_mysql_root_secret 2>&1); then exit 1; fi
[[ "$output" != *"$saved"* ]]
cmp -s secrets/mysql-root-password <(printf '%s\n' "$saved")
export MOCK_PARAMETER=$saved
echo "PASS: invalid parameter is rejected"

chmod 600 secrets/mysql-root-password
printf '%064d\n' 2 > secrets/mysql-root-password
if output=$(sync_mysql_root_secret 2>&1); then exit 1; fi
check_output
cmp -s secrets/mysql-root-password <(printf '%064d\n' 2)
echo "PASS: changed parameter cannot overwrite an existing credential"

rm secrets/mysql-root-password
export MOCK_DB=reject
if output=$(sync_mysql_root_secret 2>&1); then exit 1; fi
check_output
[[ ! -e secrets/mysql-root-password ]]
echo "PASS: DB authentication failure cannot install a credential"
