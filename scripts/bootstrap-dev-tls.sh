#!/usr/bin/env bash
# Run once on EC2 before applying the HTTPS compose/configuration.
set -euo pipefail
staged="$(cd "${1:?Pass staged repository directory}" && pwd)"
cd /opt/jobdam
exec 9>.deploy-fe.lock
flock -w 120 9
source scripts/deploy-common.sh
source "$staged/scripts/tls-common.sh"
load_images
if [[ -s letsencrypt/live/jobdam-dev/fullchain.pem ]]; then
    echo "Existing certificate found; bootstrap skipped."
    exit 0
fi
install -d -m 700 letsencrypt acme/logs
install -d -m 755 acme/webroot
python3 "$staged/scripts/cleanup_dev_images.py" record "$certbot_image"
docker pull "$certbot_image"
backup=$(mktemp -d)
cp nginx/default.conf "$backup/default.conf"
restore() {
    cp "$backup/default.conf" nginx/default.conf
    "${compose[@]}" up -d --no-deps nginx &&
        "${compose[@]}" exec -T nginx nginx -t &&
        "${compose[@]}" exec -T nginx nginx -s reload
    rm -rf -- "$backup"
}
trap restore EXIT
cat > "$backup/override.yaml" <<'YAML'
services:
  nginx:
    volumes:
      - /opt/jobdam/acme/webroot:/var/www/acme:ro
YAML
cat > nginx/default.conf <<'NGINX'
server {
    listen 80 default_server;
    server_name _;
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/acme;
        try_files $uri =404;
    }
    location / {
        resolver 127.0.0.11 valid=5s ipv6=off;
        set $frontend frontend:3000;
        proxy_pass http://$frontend;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
NGINX
"${compose[@]}" -f "$backup/override.yaml" up -d --no-deps nginx
"${compose[@]}" exec -T nginx nginx -t
"${compose[@]}" exec -T nginx nginx -s reload
certbot certonly --webroot --webroot-path /var/www/acme \
    --cert-name jobdam-dev \
    -d jobdam-dev.duckdns.org -d jobdam-api-dev.duckdns.org \
    --non-interactive --agree-tos --register-unsafely-without-email
echo "Certificate obtained; previous HTTP configuration is being restored until HTTPS deployment."
