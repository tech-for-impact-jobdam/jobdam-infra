#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
exec 9>.deploy-fe.lock
flock -w 60 9
source scripts/deploy-common.sh
load_images
sync_provider_secrets recommendation
previous=$RECOMMENDATION_IMAGE
[[ -n "$previous" ]] || { echo "Apply recommendation infrastructure first" >&2; exit 1; }
export RECOMMENDATION_IMAGE="${1:?Pass the ECR recommendation image address}"
validate_image recommendation "$RECOMMENDATION_IMAGE" || { echo "Invalid recommendation image address" >&2; exit 1; }
ecr_login
trap 'docker logout 578631215504.dkr.ecr.ap-southeast-2.amazonaws.com >/dev/null 2>&1 || true' EXIT
maintain_dev_images record
"${compose[@]}" pull recommendation
if "${compose[@]}" up -d --no-deps --pull never --wait --wait-timeout 120 recommendation &&
    verify_internal && verify_frontend && python3 scripts/verify-edge.py; then
    save_images
    maintain_dev_images clean
    echo "Recommendation deployed; FE/BE images and DB volume retained."
else
    export RECOMMENDATION_IMAGE=$previous
    "${compose[@]}" up -d --no-deps --pull never --wait --wait-timeout 120 recommendation
    verify_recommendation || echo "Recommendation rollback verification failed" >&2
    exit 1
fi
