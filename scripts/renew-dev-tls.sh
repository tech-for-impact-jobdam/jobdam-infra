#!/usr/bin/env bash
set -euo pipefail
cd /opt/jobdam
exec 9>.deploy-fe.lock
flock -w 180 9
source scripts/deploy-common.sh
source scripts/tls-common.sh
load_images
# --dry-run can be supplied manually for the staging-CA renewal test.
maintain_dev_images record
certbot renew --cert-name jobdam-dev --webroot --webroot-path /var/www/acme \
    --non-interactive --no-random-sleep-on-renew "$@"
"${compose[@]}" exec -T nginx nginx -t
"${compose[@]}" exec -T nginx nginx -s reload
verify_frontend
maintain_dev_images clean
echo "Certificate renewal check and nginx reload completed."
