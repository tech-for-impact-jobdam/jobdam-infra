#!/usr/bin/env bash
set -euo pipefail
staged="${1:?Pass the staged configuration directory}"
cd /opt/jobdam
exec 9>.deploy-fe.lock
flock -w 60 9
source "$staged/scripts/deploy-common.sh"
load_images

# Generate once on EC2; never print or transfer the password.
install -d -m 700 secrets
if [[ ! -s secrets/mysql-root-password ]]; then
    if docker volume inspect jobdam-dev-mysql-data >/dev/null 2>&1; then
        echo "DB volume exists but its password file is missing; restore the secret." >&2
        exit 1
    fi
    (umask 077; openssl rand -hex 32 > secrets/mysql-root-password)
fi
# The MySQL process runs as a non-root container user. Only root can traverse
# the host's 0700 secrets directory; the file is mounted read-only in db only.
chmod 444 secrets/mysql-root-password

files=(compose.dev.yaml nginx/default.conf scripts/deploy-fe.sh scripts/deploy-be.sh scripts/deploy-common.sh)
backup=$(mktemp -d)
cleanup() {
    rm -rf -- "$backup"
    docker logout 578631215504.dkr.ecr.ap-southeast-2.amazonaws.com >/dev/null 2>&1 || true
}
trap cleanup EXIT
for file in "${files[@]}"; do
    if [[ -f "$file" ]]; then cp --parents "$file" "$backup"; fi
done
for file in "$staged"/scripts/*.sh; do bash -n "$file"; done
staged_compose=(docker compose -p jobdam-dev -f "$staged/compose.dev.yaml")
"${staged_compose[@]}" config --quiet
ecr_login
"${staged_compose[@]}" pull backend db
"${staged_compose[@]}" run --rm --no-deps --pull never -T nginx nginx -t

copy_files() {
    local file
    for file in "${files[@]}"; do cp "$staged/$file" "$file" || return 1; done
}

apply() {
    "${compose[@]}" up -d --pull never --wait --wait-timeout 240 db backend frontend nginx &&
        "${compose[@]}" exec -T nginx nginx -t &&
        "${compose[@]}" exec -T nginx nginx -s reload &&
        verify_frontend && verify_internal
}

if copy_files && apply; then
    save_images
    echo "Infra applied. FE/BE images retained; MySQL is healthy; internal links verified."
else
    echo "Infra verification failed. Restoring previous configuration files." >&2
    for file in "${files[@]}"; do
        if [[ -f "$backup/$file" ]]; then cp "$backup/$file" "$file"; else rm -f -- "$file"; fi
    done
    # Initial rollback may restore the old FE/nginx-only configuration.
    mapfile -t services < <("${compose[@]}" config --services)
    if ! { "${compose[@]}" up -d --pull never --wait --wait-timeout 180 "${services[@]}" &&
        "${compose[@]}" exec -T nginx nginx -s reload && verify_frontend; }; then
        echo "Rollback verification failed; inspect the stack." >&2
    fi
    echo "MySQL data and secret retained. This is not a database/schema rollback." >&2
    exit 1
fi
