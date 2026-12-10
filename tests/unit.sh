#!/bin/bash
# Unit tests of the management API daemon, inside a freshly built image (the
# daemon depends on the image's Python and openssl).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMG="$(docker build -q "$ROOT_DIR/nginx-auto-tls-proxy")"
tar -C "$ROOT_DIR/tests/unit" -cf - . \
    | docker run --rm -i --entrypoint sh "$IMG" -c \
        'mkdir -p /tmp/unit && tar -C /tmp/unit -xf - && cd /tmp && python3 -I /tmp/unit/test_proxy_api.py'
