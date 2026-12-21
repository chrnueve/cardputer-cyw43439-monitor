#!/bin/sh
# Restaurador de rescate copiado por backup-stock.sh a /boot/firmware.
# Se ejecuta EN EL DISPOSITIVO desde la partición FAT32:
#   sudo sh restore.sh --dry-run
#   sudo sh restore.sh
# No toca config.txt, cmdline.txt, overlays, eth0 ni NetworkManager.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
DRY_RUN=0
SAVE_CURRENT=1
KVER=$(uname -r 2>/dev/null || true)
MANIFEST="$HERE/SHA256SUMS"
FILES="$HERE/files"
PREV="/home/christian/backup-modo-monitor/rescue-pre-$(date +%Y%m%d-%H%M%S)"

usage() {
    cat <<'EOF'
Uso: restore.sh [--dry-run] [--no-save] [--kernel VERSION]

Verifica SHA256SUMS y restaura los archivos stock de files/ en /<ruta>.
Guarda antes los archivos actuales en /home/christian/backup-modo-monitor/.
Después ejecuta depmod y recarga brcmfmac. Ejecutar con sudo.
EOF
}

while [ $# -gt 0 ]; do
    case $1 in
        --dry-run) DRY_RUN=1; shift ;;
        --no-save) SAVE_CURRENT=0; shift ;;
        --kernel) [ $# -ge 2 ] || { echo "falta la versión del kernel" >&2; exit 1; }; KVER=$2; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "opción desconocida: $1" >&2; exit 1 ;;
    esac
done

[ "$(id -u)" = 0 ] || { echo "ejecute con sudo (root)" >&2; exit 1; }
[ -f "$MANIFEST" ] || { echo "falta $MANIFEST" >&2; exit 1; }
[ -d "$FILES" ] || { echo "falta $FILES" >&2; exit 1; }

echo ">> verificando la copia de rescate"
(cd "$FILES" && sha256sum --quiet -c ../SHA256SUMS) || {
    echo "la verificación ha fallado; no se restaura nada" >&2
    exit 1
}

# Lista y valida rutas antes de tocar nada.
LIST=$(mktemp)
trap 'rm -f "$LIST"' EXIT
awk '{ $1=""; sub(/^ +/,""); sub(/^\*/,""); print }' "$MANIFEST" > "$LIST"
while IFS= read -r path; do
    [ -n "$path" ] || continue
    case $path in
        lib/firmware/*|lib/modules/*) ;;
        *) echo "ruta fuera de alcance en el manifiesto: $path" >&2; exit 1 ;;
    esac
    [ -f "$FILES/$path" ] || { echo "falta el archivo: $FILES/$path" >&2; exit 1; }
done < "$LIST"

if [ -n "$KVER" ]; then
    while IFS= read -r path; do
        case $path in
            lib/modules/*)
                case $path in
                    "lib/modules/$KVER/"*) ;;
                    *) echo "AVISO: $path no es del kernel actual $KVER" >&2 ;;
                esac
                ;;
        esac
    done < "$LIST"
fi

if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] se restaurarían estos archivos:"
    sed 's|^|  /|' "$LIST"
    echo "[dry-run] no se ha escrito nada"
    exit 0
fi

if [ "$SAVE_CURRENT" = 1 ]; then
    echo ">> guardando copia de los archivos actuales en $PREV"
    while IFS= read -r path; do
        if [ -e "/$path" ] || [ -L "/$path" ]; then
            mkdir -p "$PREV/$(dirname "$path")"
            cp -a "/$path" "$PREV/$path"
        fi
    done < "$LIST"
fi

echo ">> restaurando archivos stock"
while IFS= read -r path; do
    mkdir -p "/$(dirname "$path")"
    cp -f "$FILES/$path" "/$path"
    echo "   /$path"
done < "$LIST"
sync

if command -v depmod >/dev/null 2>&1 && [ -n "$KVER" ]; then
    echo ">> depmod -a $KVER"
    depmod -a "$KVER" || echo "AVISO: depmod ha fallado" >&2
fi
if command -v systemctl >/dev/null 2>&1; then
    systemctl unmask --runtime gh0st-wifi-rebind.service >/dev/null 2>&1 || true
fi
if command -v modprobe >/dev/null 2>&1; then
    modprobe -r brcmfmac_cyw 2>/dev/null || true
    modprobe -r brcmfmac 2>/dev/null || true
    sleep 1
    modprobe brcmfmac 2>/dev/null || true
    modprobe brcmfmac_cyw 2>/dev/null || true
    sleep 3
fi
echo ">> restauración terminada; compruebe: iw dev; ip -br addr; nmcli dev status"
echo ">> si wlan0 no vuelve, reinicie y, si tampoco, use la copia del PC (rescue-from-sd.sh)."
