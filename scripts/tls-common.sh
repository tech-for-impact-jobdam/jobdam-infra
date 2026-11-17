#!/usr/bin/env bash
# Certbot 5.10.0, pinned to the manifest verified during bootstrap.
certbot_image=certbot/certbot@sha256:c5698da859429ccee0fcc299a8000368198222d1f9e789ab6e388b491e8ce06d
certbot() {
    docker run --rm \
        -v /opt/jobdam/letsencrypt:/etc/letsencrypt \
        -v /opt/jobdam/acme/webroot:/var/www/acme \
        -v /opt/jobdam/acme/logs:/var/log/letsencrypt \
        "$certbot_image" "$@"
}
