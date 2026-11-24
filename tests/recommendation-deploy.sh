#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
workspace=$(mktemp -d)
trap 'rm -rf -- "$workspace"' EXIT
mkdir -p "$workspace/bin" "$workspace/case/scripts"
export REAL_COMMON="$repo/scripts/deploy-common.sh"
export MOCK_UP_LOG="$workspace/up.log"
export MOCK_REMOVED="$workspace/removed.log"
cat > "$workspace/bin/docker" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == compose && " $* " == *" up "* ]]; then
    printf '%s\n' "$RECOMMENDATION_IMAGE" >> "$MOCK_UP_LOG"
elif [[ "$1 $2" == 'image ls' ]]; then
    [[ "$3" == "$MOCK_REPO" ]] || exit 1
    printf '%s\n' "$MOCK_PREVIOUS" "$MOCK_CURRENT" "$MOCK_IN_USE" "$MOCK_REPO:latest" "$FE_IMAGE"
elif [[ "$1 $2" == 'container ls' ]]; then
    [[ "$3" == -a ]] || exit 1
    echo "$MOCK_IN_USE"
elif [[ "$1 $2" == 'image rm' ]]; then
    [[ $# == 3 ]] || exit 1
    grep -Fxq "RECOMMENDATION_IMAGE=$MOCK_CURRENT" .images.env || exit 1
    echo "$3" >> "$MOCK_REMOVED"
fi
MOCK
chmod +x "$workspace/bin/docker"
export PATH="$workspace/bin:$PATH"
cd "$workspace/case"
registry=578631215504.dkr.ecr.ap-southeast-2.amazonaws.com
old=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
new=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
bad=cccccccccccccccccccccccccccccccccccccccc
export MOCK_REPO="$registry/jobdam-recommendation"
export MOCK_PREVIOUS="$MOCK_REPO:$old" MOCK_CURRENT="$MOCK_REPO:$new"
export MOCK_IN_USE="$MOCK_REPO:dddddddddddddddddddddddddddddddddddddddd"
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
[[ "$(cat "$MOCK_REMOVED")" == "$MOCK_PREVIOUS" ]]
grep -qx "RECOMMENDATION_IMAGE=$registry/jobdam-recommendation:$new" .images.env
grep -qx "FE_IMAGE=$registry/jobdam-fe:$old" .images.env
grep -qx "BE_IMAGE=$registry/jobdam-be:$old" .images.env
cp .images.env "$workspace/previous-images.env"
if bash scripts/deploy-recommendation.sh "$registry/jobdam-recommendation:$bad" >/dev/null; then
    echo "Failed recommendation incorrectly reported success"; exit 1
fi
cmp -s .images.env "$workspace/previous-images.env"
[[ "$(cat "$MOCK_REMOVED")" == "$MOCK_PREVIOUS" ]]
[[ "$(tail -n 1 "$MOCK_UP_LOG")" == "$registry/jobdam-recommendation:$new" ]]
echo "PASS: recommendation bootstrap, state persistence, FE/BE preservation and rollback"
