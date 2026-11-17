#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
workspace=$(mktemp -d)
trap 'rm -rf -- "$workspace"' EXIT
mkdir -p "$workspace/bin" "$workspace/case/scripts"
export REAL_COMMON="$repo/scripts/deploy-common.sh"
export MOCK_UP_LOG="$workspace/up.log"
cat > "$workspace/bin/docker" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == compose && " $* " == *" up "* ]]; then
    printf '%s\n' "$RECOMMENDATION_IMAGE" >> "$MOCK_UP_LOG"
fi
MOCK
chmod +x "$workspace/bin/docker"
export PATH="$workspace/bin:$PATH"
cd "$workspace/case"
registry=578631215504.dkr.ecr.ap-southeast-2.amazonaws.com
old=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
new=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
bad=cccccccccccccccccccccccccccccccccccccccc
printf 'FE_IMAGE=%s/jobdam-fe:%s\nBE_IMAGE=%s/jobdam-be:%s\n' "$registry" "$old" "$registry" "$old" > .images.env
printf 'BE_BASE_URL=http://backend:4000/api\n' > .frontend.env
source "$REAL_COMMON"
export RECOMMENDATION_IMAGE="$registry/jobdam-recommendation:$old"
load_images
save_images
unset RECOMMENDATION_IMAGE
load_images
[[ "$RECOMMENDATION_IMAGE" == "$registry/jobdam-recommendation:$old" ]]
cp "$repo/scripts/deploy-recommendation.sh" scripts/deploy-recommendation.sh
cat > scripts/deploy-common.sh <<'MOCK'
source "$REAL_COMMON"
ecr_login() { :; }
verify_internal() { [[ "$RECOMMENDATION_IMAGE" != *:cccccccccccccccccccccccccccccccccccccccc ]]; }
verify_frontend() { :; }
verify_recommendation() { :; }
MOCK
echo 'print("edge verification mocked")' > scripts/verify-edge.py
bash scripts/deploy-recommendation.sh "$registry/jobdam-recommendation:$new" >/dev/null
grep -qx "RECOMMENDATION_IMAGE=$registry/jobdam-recommendation:$new" .images.env
grep -qx "FE_IMAGE=$registry/jobdam-fe:$old" .images.env
grep -qx "BE_IMAGE=$registry/jobdam-be:$old" .images.env
cp .images.env "$workspace/previous-images.env"
if bash scripts/deploy-recommendation.sh "$registry/jobdam-recommendation:$bad" >/dev/null; then
    echo "Failed recommendation incorrectly reported success"; exit 1
fi
cmp -s .images.env "$workspace/previous-images.env"
[[ "$(tail -n 1 "$MOCK_UP_LOG")" == "$registry/jobdam-recommendation:$new" ]]
echo "PASS: recommendation bootstrap, state persistence, FE/BE preservation and rollback"
