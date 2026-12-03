#!/usr/bin/env bash
set -euo pipefail
staged="${1:?Pass the staged configuration directory}"
cd /opt/jobdam
exec 9>.deploy-fe.lock
flock -w 60 9
source "$staged/scripts/deploy-common.sh"
load_images

sync_mysql_root_secret
sync_mysql_app_secrets
select_compose compose
python3 "$staged/scripts/render-api-secret.py"
python3 "$staged/scripts/render-backend-auth.py"
python3 "$staged/scripts/render-provider-secrets.py"
ensure_evidence_dir
test -s letsencrypt/live/jobdam-dev/fullchain.pem
test -s letsencrypt/live/jobdam-dev/privkey.pem

files=(compose.dev.yaml compose.dev-db.yaml nginx/default.conf scripts/deploy-fe.sh scripts/deploy-be.sh scripts/deploy-recommendation.sh scripts/deploy-common.sh scripts/cleanup_dev_images.py
    scripts/render-api-secret.py scripts/render-backend-auth.py scripts/render-provider-secrets.py scripts/verify-edge.py scripts/tls-common.sh scripts/renew-dev-tls.sh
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
select_compose staged_compose "$staged"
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
        # Infra does not change the BE image, so no migration runs here.
        { ! app_db_configured || verify_backend_db; } &&
        python3 scripts/verify-edge.py &&
        install -m 644 systemd/jobdam-tls-renew.service systemd/jobdam-tls-renew.timer /etc/systemd/system/ &&
        systemctl daemon-reload &&
        systemctl enable --now jobdam-tls-renew.timer
}

if copy_files && apply; then
    save_images
    maintain_dev_images clean
    echo "Infra applied. FE/BE/recommendation images retained; MySQL is healthy; internal links verified."
    app_db_configured || echo "App DB accounts not configured yet; backend runs without DB credentials."
else
    echo "Infra verification failed. Restoring previous configuration files." >&2
    for file in "${files[@]}"; do
        if [[ -f "$backup/$file" ]]; then cp "$backup/$file" "$file"; else rm -f -- "$file"; fi
    done
    # The previous release may still verify HTTP rather than HTTPS.
    # Sourcing never removes functions, so drop this release's helpers first:
    # an older restored deploy-common.sh has no app DB override (and the file
    # was just removed), while a restored newer-or-equal one redefines them.
    unset -f select_compose app_db_configured
    source scripts/deploy-common.sh
    if declare -F select_compose >/dev/null; then select_compose compose; fi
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
