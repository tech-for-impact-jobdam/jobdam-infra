#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
exec 9>.deploy-fe.lock
flock -w 60 9
source scripts/deploy-common.sh
load_images
sync_mysql_root_secret
previous=$BE_IMAGE
export BE_IMAGE="${1:?Pass the ECR backend image address}"
validate_image be "$BE_IMAGE" || { echo "Invalid backend image address" >&2; exit 1; }
ecr_login
trap 'docker logout 578631215504.dkr.ecr.ap-southeast-2.amazonaws.com >/dev/null 2>&1 || true' EXIT
maintain_dev_images record
"${compose[@]}" pull backend
if "${compose[@]}" up -d --no-deps --pull never --wait --wait-timeout 120 backend &&
    verify_internal && verify_frontend && verify_backend_recommendation; then
    save_images
    maintain_dev_images clean
    echo "Backend deployed; frontend image and DB volume retained."
else
    export BE_IMAGE=$previous
    "${compose[@]}" up -d --no-deps --pull never --wait --wait-timeout 120 backend
    verify_internal || echo "Backend rollback verification failed" >&2
    exit 1
fi
