#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
workspace=$(mktemp -d)
trap 'rm -rf -- "$workspace"' EXIT
mkdir -p "$workspace/bin" "$workspace/case/scripts"
export REAL_COMMON="$repo/scripts/deploy-common.sh"
export MOCK_RUNNING_BE_URL=http://backend:4000/api
export MOCK_UP_LOG="$workspace/up.log"
cat > "$workspace/bin/docker" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == ps ]]; then
    echo test-frontend
elif [[ "$1" == exec ]]; then
    echo "$MOCK_RUNNING_BE_URL"
elif [[ "$1" == compose && " $* " == *" up "* ]]; then
    printf '%s %s\n' "$BE_BASE_URL" "$FE_IMAGE" >> "$MOCK_UP_LOG"
fi
MOCK
chmod +x "$workspace/bin/docker"
export PATH="$workspace/bin:$PATH"
cd "$workspace/case"
source "$REAL_COMMON"
for value in http://backend:4000/api https://staging.example.com/v2/api http://localhost:4000; do
    validate_be_url "$value"
done
for value in '' ftp://backend/api 'https://user:password@host/api' 'https://host/api?key=value' 'https://host/a b' 'https://host:99999/api'; do
    if validate_be_url "$value"; then echo "Invalid URL accepted"; exit 1; fi
done
load_frontend_env
[[ "$BE_BASE_URL" == "$MOCK_RUNNING_BE_URL" ]]
save_frontend_env
export MOCK_RUNNING_BE_URL=http://different:4000/api
load_frontend_env
[[ "$BE_BASE_URL" == http://backend:4000/api ]]
echo "PASS: URL validation, existing-container migration and persisted runtime settings"

cp "$repo/scripts/deploy-fe.sh" scripts/deploy-fe.sh
cat > scripts/deploy-common.sh <<'MOCK'
source "$REAL_COMMON"
load_images() {
    export FE_IMAGE=578631215504.dkr.ecr.ap-southeast-2.amazonaws.com/jobdam-fe:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    export BE_IMAGE=578631215504.dkr.ecr.ap-southeast-2.amazonaws.com/jobdam-be:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    # Same image restoration semantics as the real helper.
    if [[ -f .images.env ]]; then
        while IFS='=' read -r key value; do export "$key=$value"; done < .images.env
    fi
    load_frontend_env
}
sync_mysql_root_secret() { :; }
maintain_dev_images() { :; }
ecr_login() { :; }
verify_frontend() { :; }
verify_internal() { [[ "$BE_BASE_URL" != http://unreachable:4000/api ]]; }
MOCK
image=578631215504.dkr.ecr.ap-southeast-2.amazonaws.com/jobdam-fe:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
bash scripts/deploy-fe.sh "$image" https://staging.example.com/v2/api >/dev/null
grep -qx 'BE_BASE_URL=https://staging.example.com/v2/api' .frontend.env
cp .frontend.env "$workspace/previous.env"
cp .images.env "$workspace/previous-images.env"
if bash scripts/deploy-fe.sh "$image" http://unreachable:4000/api >/dev/null; then
    echo "Failed verification incorrectly reported success"
    exit 1
fi
cmp -s .frontend.env "$workspace/previous.env"
cmp -s .images.env "$workspace/previous-images.env"
[[ "$(tail -n 1 "$MOCK_UP_LOG")" == "https://staging.example.com/v2/api $image" ]]
echo "PASS: deployment persists the URL; failed deployment restores URL and image"
