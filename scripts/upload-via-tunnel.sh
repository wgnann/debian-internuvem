#!/usr/bin/env bash
#
# Envia o VHD do Debian 13 para a SSVM da interNuvem usando um túnel SSH
# pela máquina template-uploader (200.144.254.25:2230), que está na mesma
# rede da SSVM. O curl roda localmente (onde o VHD está) e o túnel
# encaminha localhost:LOCAL_PORT -> template-uploader -> SSVM:443.
#
# Uso:
#   scripts/upload-via-tunnel.sh <ID> <METADATA> <EXPIRES> <SIGNATURE>
#
# Os quatro valores vêm da resposta de getUploadParamsForTemplate
# (janela de ~10 minutos — execute assimreceivedos valores).
set -euo pipefail

JUMP="${JUMP:-debian@200.144.254.25}"
JUMP_PORT="${JUMP_PORT:-2230}"
SSVM_IP="200.144.255.108"
SSVM_HOST="200-144-255-108.internuvem.usp.br"
LOCAL_PORT="${LOCAL_PORT:-9443}"
VHD="${VHD:-}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ -n "$VHD" ] || VHD="$SCRIPT_DIR/../build/image_trixie_internuvem_amd64.vhd"

ID="${1:?uso: upload-via-tunnel.sh <ID> <METADATA> <EXPIRES> <SIGNATURE>}"
META="${2:?faltou METADATA}"
EXP="${3:?faltou EXPIRES}"
SIG="${4:?faltou SIGNATURE}"

[ -f "$VHD" ] || { echo "ERRO: VHD não encontrado: $VHD" >&2; exit 1; }

echo "VHD: $VHD ($(du -h "$VHD" | cut -f1))"
echo "Template ID: $ID"
echo "Janela expira em: $EXP"
echo "Abrindo túnel: localhost:$LOCAL_PORT -> $JUMP:$JUMP_PORT -> $SSVM_IP:443"

ssh -f -N -L "$LOCAL_PORT:$SSVM_IP:443" \
    -o BatchMode=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
    -o ExitOnForwardFailure=yes -p "$JUMP_PORT" "$JUMP"

TUNNEL_PATTERN="ssh -f -N -L $LOCAL_PORT:$SSVM_IP:443"
cleanup() { pkill -f "$TUNNEL_PATTERN" 2>/dev/null || true; }
trap cleanup EXIT

echo "Enviando..."
curl -sS --max-time 7200 \
     -H "Expect:" \
     -H "X-signature: $SIG" \
     -H "X-metadata: $META" \
     -H "X-expires: $EXP" \
     -H "X-Forwarded-Host: $SSVM_HOST" \
     --resolve "$SSVM_HOST:$LOCAL_PORT:127.0.0.1" \
     -F "file=@$VHD" \
     "https://$SSVM_HOST:$LOCAL_PORT/upload/$ID?uuid=$ID" \
     -w '\n[HTTP %{http_code} | %{size_upload} bytes | %{time_total}s]\n'
