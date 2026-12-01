#!/bin/sh
# Print the plain-HTTP subscription URLs for this node (IP + port, no TLS).
CREDS=/root/.config/opencode/secrets/proxy-node/creds.env
TOKEN=$(grep '^SUB_TOKEN=' "$CREDS" 2>/dev/null | cut -d= -f2)
if [ -z "$TOKEN" ]; then echo "SUB_TOKEN not found"; exit 1; fi
IP=$(grep '^NODE_IP=' "$CREDS" 2>/dev/null | cut -d= -f2)
[ -z "$IP" ] && IP=$(grep '^NODE_HOST=' "$CREDS" 2>/dev/null | cut -d= -f2)
PORT=$(grep '^SUB_PORT=' "$CREDS" 2>/dev/null | cut -d= -f2)
PORT=${PORT:-80}
if [ "$PORT" = "80" ]; then BASE="http://${IP}"; else BASE="http://${IP}:${PORT}"; fi
echo "${BASE}/${TOKEN}/clash.yaml"
echo "${BASE}/${TOKEN}/mihomo.yaml"
echo "${BASE}/${TOKEN}/singbox.json"
echo "${BASE}/${TOKEN}/v2ray.txt"
