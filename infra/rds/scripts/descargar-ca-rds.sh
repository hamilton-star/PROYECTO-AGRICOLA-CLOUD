#!/usr/bin/env bash
# Descarga el bundle de CA de Amazon RDS (válido para todas las regiones) en
# microservicios/certs/global-bundle.pem para validar TLS (verify-full).
set -euo pipefail
DESTINO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/microservicios/certs/global-bundle.pem"
curl -fsSL --proto '=https' https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem -o "$DESTINO"
grep -q "BEGIN CERTIFICATE" "$DESTINO" || { echo "El archivo descargado no es un PEM válido" >&2; rm -f "$DESTINO"; exit 1; }
echo "Bundle de CA guardado en $DESTINO ($(grep -c 'BEGIN CERTIFICATE' "$DESTINO") certificados)"
