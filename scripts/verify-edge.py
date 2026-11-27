#!/usr/bin/env python3
"""Verify HTTPS and access boundaries locally with valid public certificates."""
import http.client
import json
from pathlib import Path
import socket
import ssl

FE = "jobdam-dev.duckdns.org"
API = "jobdam-api-dev.duckdns.org"


def request(domain, path="/", headers=None, tls=True):
    context = ssl.create_default_context()
    connection = http.client.HTTPConnection("127.0.0.1", 443 if tls else 80, timeout=10)
    raw = socket.create_connection(("127.0.0.1", 443 if tls else 80), timeout=10)
    try:
        connection.sock = context.wrap_socket(raw, server_hostname=domain) if tls else raw
        connection.request("GET", path, headers={"Host": domain, **(headers or {})})
        response = connection.getresponse()
        return response.status, response.read(), dict(response.getheaders())
    finally:
        connection.close()
        raw.close()


def verify():
    key = Path("secrets/dev-api-key").read_text().strip()
    assert request(FE)[0] == 200, "FE HTTPS"
    status, _, headers = request(FE, "/?check=1", tls=False)
    assert status == 308 and headers["Location"] == f"https://{FE}/?check=1", "FE redirect"
    assert request(API, "/api/health", tls=False)[0] == 403, "HTTP API denied"
    for headers in ({}, {"X-Dev-Api-Key": "wrong"}, {"X-Dev-Api-Key": key.upper()}):
        assert request(API, "/", headers)[0] == 401, "Default backend route requires dev key"
        assert request(API, "/api/health", headers)[0] == 401, "Invalid/missing key denied"
        assert request(API, "/v1/auth/session", headers)[0] == 401, "Versioned API requires dev key"
    status, body, _ = request(API, "/api/health", {"X-Dev-Api-Key": key})
    assert status == 200 and json.loads(body) == {"status": "ok", "service": "jobdam-be"}, "Valid API key"
    assert request(API, "/recommendation/health", tls=False)[0] == 403, "HTTP recommendation denied"
    for headers in ({}, {"X-Dev-Api-Key": "wrong"}, {"X-Dev-Api-Key": key.upper()}):
        assert request(API, "/recommendation/health", headers)[0] == 401, "Invalid/missing recommendation key denied"
    status, body, _ = request(API, "/recommendation/health", {"X-Dev-Api-Key": key})
    assert status == 200 and json.loads(body) == {"status": "ok", "service": "jobdam-recommendation"}, "Valid recommendation API key"
    for path in ("/docs", "/docs/swagger-ui.css", "/docs/swagger-ui-bundle.js", "/docs/swagger-ui-init.js", "/docs/swagger-ui-standalone-preset.js", "/docs-yaml"):
        assert request(API, path)[0] == 200, f"Public Swagger resource: {path}"
    status, body, _ = request(API, "/docs-json")
    assert status == 200, "Public OpenAPI document"
    spec = json.loads(body)
    assert "/api/health" in spec["paths"], "Health operation documented"
    assert spec["components"]["securitySchemes"]["devApiKey"]["name"] == "X-Dev-Api-Key", "Dev key header"
    assert spec["security"] == [{"devApiKey": []}], "Dev key required"
    assert request(API, "/", {"X-Dev-Api-Key": key})[0] == 200, "NestJS root reachable without a path prefix"
    probe = "/edge-routing-check/missing"
    assert request(API, probe)[0] == 401, "New backend paths require a key"
    status, body, _ = request(API, probe, {"X-Dev-Api-Key": key})
    assert status == 404 and json.loads(body).get("message") == f"Cannot GET {probe}", "NestJS handles unknown paths"
    for path in ("/recommendation", "/recommendation/docs", "/recommendation/openapi.json", "/recommendation/unknown"):
        assert request(API, path, {"X-Dev-Api-Key": key})[0] == 404, f"Unknown API route: {path}"
    assert request(FE, "/api/health")[0] == 404, "FE cannot proxy BE without a key"
    assert request(FE, "/recommendation/health")[0] == 404, "FE cannot proxy recommendation without a key"
    try:
        request("127.0.0.1", tls=False)
    except http.client.RemoteDisconnected:
        pass
    else:
        raise AssertionError("Default HTTP vhost must drop the connection")
    try:
        request("unknown.invalid")
    except ssl.SSLError:
        pass
    else:
        raise AssertionError("Unknown TLS SNI must be rejected")
    try:
        request(API, "/api/health", {"Host": "unknown.invalid", "X-Dev-Api-Key": key})
    except http.client.RemoteDisconnected:
        pass
    else:
        raise AssertionError("Unknown HTTPS Host must be rejected")
    print("HTTPS, redirect, API key, route and direct-IP/Host boundaries verified.")


if __name__ == "__main__":
    verify()
