#!/usr/bin/env bash
set -euo pipefail
staged="${1:?Pass the staged configuration directory}"
cd /opt/jobdam
exec 9>.deploy-fe.lock
flock -w 60 9
source "$staged/scripts/deploy-common.sh"
load_images

sync_mysql_root_secret
python3 "$staged/scripts/render-api-secret.py"
test -s letsencrypt/live/jobdam-dev/fullchain.pem
test -s letsencrypt/live/jobdam-dev/privkey.pem

files=(compose.dev.yaml nginx/default.conf scripts/deploy-fe.sh scripts/deploy-be.sh scripts/deploy-recommendation.sh scripts/deploy-common.sh scripts/cleanup_dev_images.py
    scripts/render-api-secret.py scripts/verify-edge.py scripts/tls-common.sh scripts/renew-dev-tls.sh
    systemd/jobdam-tls-renew.service systemd/jobdam-tls-renew.timer)
mkdir -p systemd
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
maintain_dev_images record
"${staged_compose[@]}" pull backend db recommendation
"${staged_compose[@]}" run --rm --no-deps --pull never -T nginx nginx -t

copy_files() {
    local file
    for file in "${files[@]}"; do cp "$staged/$file" "$file" || return 1; done
}

apply() {
    "${compose[@]}" up -d --pull never --wait --wait-timeout 240 db recommendation backend frontend nginx &&
        "${compose[@]}" exec -T nginx nginx -t &&
        "${compose[@]}" exec -T nginx nginx -s reload &&
        verify_frontend && verify_internal &&
        python3 scripts/verify-edge.py &&
        install -m 644 systemd/jobdam-tls-renew.service systemd/jobdam-tls-renew.timer /etc/systemd/system/ &&
        systemctl daemon-reload &&
        systemctl enable --now jobdam-tls-renew.timer
}

if copy_files && apply; then
    save_images
    maintain_dev_images clean
    echo "Infra applied. FE/BE/recommendation images retained; MySQL is healthy; internal links verified."
else
    echo "Infra verification failed. Restoring previous configuration files." >&2
    for file in "${files[@]}"; do
        if [[ -f "$backup/$file" ]]; then cp "$backup/$file" "$file"; else rm -f -- "$file"; fi
    done
    # The previous release may still verify HTTP rather than HTTPS.
    source scripts/deploy-common.sh
    if [[ -f systemd/jobdam-tls-renew.service && -f systemd/jobdam-tls-renew.timer ]]; then
        install -m 644 systemd/jobdam-tls-renew.service systemd/jobdam-tls-renew.timer /etc/systemd/system/
        systemctl daemon-reload
        systemctl enable --now jobdam-tls-renew.timer
    else
        systemctl disable --now jobdam-tls-renew.timer 2>/dev/null || true
        rm -f /etc/systemd/system/jobdam-tls-renew.service /etc/systemd/system/jobdam-tls-renew.timer
        systemctl daemon-reload
    fi
    # Initial rollback may restore the old FE/nginx-only configuration.
    mapfile -t services < <("${compose[@]}" config --services)
    if ! printf '%s\n' "${services[@]}" | grep -qx recommendation; then
        "${staged_compose[@]}" stop recommendation || true
    fi
    if ! { "${compose[@]}" up -d --pull never --wait --wait-timeout 180 "${services[@]}" &&
        "${compose[@]}" exec -T nginx nginx -s reload && verify_frontend; }; then
        echo "Rollback verification failed; inspect the stack." >&2
    fi
    echo "MySQL data and secret retained. This is not a database/schema rollback." >&2
    exit 1
fi
