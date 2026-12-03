#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
exec 9>.deploy-fe.lock
flock -w 60 9
source scripts/deploy-common.sh
load_images
python3 scripts/render-backend-auth.py
sync_provider_secrets backend
ensure_evidence_dir
ensure_evidence_dir
sync_mysql_root_secret
sync_mysql_app_secrets
select_compose compose
previous=$BE_IMAGE
export BE_IMAGE="${1:?Pass the ECR backend image address}"
validate_image be "$BE_IMAGE" || { echo "Invalid backend image address" >&2; exit 1; }
ecr_login
trap 'docker logout 578631215504.dkr.ecr.ap-southeast-2.amazonaws.com >/dev/null 2>&1 || true' EXIT
maintain_dev_images record
"${compose[@]}" pull backend

if app_db_configured; then
    # Schema first, with the new image, while the previous backend keeps serving.
    tag=${BE_IMAGE##*:}
    backup=$(backup_app_db "${tag:0:12}") || exit 1
    echo "Pre-migration DB backup: $PWD/$backup"
    if ! "${compose[@]}" run --rm --no-deps --pull never -T migrate; then
        echo "Migration failed; backend was NOT replaced and keeps running $previous." >&2
        echo "Schema changes may be partially applied. Pre-migration backup: $PWD/$backup" >&2
        exit 1
    fi
else
    echo "App DB accounts are not configured; DB backup and migration skipped."
fi

verify_db() {
    if app_db_configured; then verify_backend_db; fi
}

if "${compose[@]}" up -d --no-deps --pull never --wait --wait-timeout 120 backend &&
    verify_internal && verify_frontend && verify_backend_recommendation && verify_db; then
    save_images
    maintain_dev_images clean
    echo "Backend deployed; frontend image and DB volume retained."
else
    export BE_IMAGE=$previous
    "${compose[@]}" up -d --no-deps --pull never --wait --wait-timeout 120 backend
    verify_internal || echo "Backend rollback verification failed" >&2
    echo "Backend image rolled back. Applied migrations are NOT rolled back (not a database/schema rollback)." >&2
    exit 1
fi
