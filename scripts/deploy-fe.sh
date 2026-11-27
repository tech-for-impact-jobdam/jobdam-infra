#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
exec 9>.deploy-fe.lock
flock -w 60 9
source scripts/deploy-common.sh
load_images
sync_mysql_root_secret
previous=$FE_IMAGE
previous_base_url=$BE_BASE_URL
export FE_IMAGE="${1:?Pass the ECR frontend image address}"
validate_image fe "$FE_IMAGE" || { echo "Invalid frontend image address" >&2; exit 1; }
export BE_BASE_URL="${2-$BE_BASE_URL}"
validate_be_url "$BE_BASE_URL" || { echo "Invalid BE_BASE_URL" >&2; exit 1; }
ecr_login
trap 'docker logout 578631215504.dkr.ecr.ap-southeast-2.amazonaws.com >/dev/null 2>&1 || true' EXIT
maintain_dev_images record
"${compose[@]}" pull frontend
if "${compose[@]}" up -d --no-deps --pull never frontend &&
    "${compose[@]}" exec -T nginx nginx -s reload &&
    verify_frontend && verify_internal; then
    save_images
    maintain_dev_images clean
    echo "Frontend image and runtime configuration deployed; backend and DB retained."
else
    export FE_IMAGE=$previous
    export BE_BASE_URL=$previous_base_url
    "${compose[@]}" up -d --no-deps --pull never frontend
    "${compose[@]}" exec -T nginx nginx -s reload
    verify_frontend || echo "Frontend rollback verification failed" >&2
    exit 1
fi
