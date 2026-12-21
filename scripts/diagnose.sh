#!/usr/bin/env bash
# Diagnóstico de solo lectura del experimento modo-monitor. No modifica nada.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
BACKUP=""

usage() {
    cat <<'EOF'
Uso: diagnose.sh [--backup DIRECTORIO] [--sysroot RUTA]

Muestra (solo lectura): módulos brcmfmac cargados y su ruta efectiva, firmware
instalado y su versión, capacidades de iw phy, estado de wlan0/NetworkManager,
gh0st-wifi-rebind, watchdog de rollback, espacio libre y errores recientes de
brcmfmac/sdio. Con --backup compara además el firmware/módulos actuales con el
manifiesto del backup. No requiere sudo salvo para leer un backup root-only o
dmesg. --sysroot solo se usa con MM_TEST_MODE=1.
EOF
}

while (($#)); do
    case $1 in
        --backup)
            (($# >= 2)) || mm_die "--backup requiere una ruta."
            BACKUP=$2
            shift 2
            ;;
        --sysroot)
            (($# >= 2)) || mm_die "--sysroot requiere una ruta."
            SYSROOT=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            mm_die "Opción desconocida: $1"
            ;;
    esac
done

mm_require_host
KVER=$(uname -r)
STATE_DIR=$(mm_syspath /var/lib/modo-monitor)
OK_FILE=$(mm_syspath /run/modo-monitor/ok)
LOG=$(mm_syspath /home/christian/backup-modo-monitor/rollback.log)

section() { printf '\n== %s ==\n' "$*"; }
show() {
    # Muestra la salida del comando si la herramienta existe; nunca aborta.
    local cmd=$1
    shift
    if command -v "$cmd" >/dev/null 2>&1; then
        "$cmd" "$@" 2>&1 || printf '(salida %s: comando con error)\n' "$?"
    else
        printf '(%s no está disponible)\n' "$cmd"
    fi
}

section "Identidad"
printf 'hostname: %s\n' "$(hostname)"
printf 'kernel:   %s\n' "$KVER"
printf 'arch:     %s\n' "$(uname -m)"
printf 'usuario:  %s (uid=%s)\n' "$(id -un)" "$(id -u)"

section "Enlace de rescate eth0"
show ip -br addr show dev eth0
show ip route show dev eth0

section "Módulos brcm"
if command -v lsmod >/dev/null 2>&1; then
    lsmod | grep -E '^(brcmfmac|brcmutil)' || printf '(brcmfmac/brcmutil no cargados)\n'
fi
for name in brcmfmac brcmfmac_cyw brcmfmac_wcc brcmfmac_bca brcmutil; do
    if command -v modinfo >/dev/null 2>&1; then
        printf -- '-- %s: %s\n' "$name" "$(modinfo -n "$name" 2>/dev/null || echo 'no resuelto')"
        printf '   vermagic: %s\n' "$(modinfo -F vermagic "$name" 2>/dev/null || echo '-')"
    fi
done

section "Firmware instalado"
for f in \
    "$(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.bin)" \
    "$(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.txt)" \
    "$(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.clm_blob)"; do
    if [[ -f $f ]]; then
        printf '%s\n  sha256=%s  bytes=%s\n' "$f" \
            "$(sha256sum "$f" | awk '{print $1}')" "$(stat -c %s "$f")"
    else
        printf '%s (ausente)\n' "$f"
    fi
done
if [[ -f $(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.bin) ]]; then
    strings -- "$(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.bin)" 2>/dev/null \
        | grep -a 'Version:' | tail -n 2 || true
fi

section "wlan0 / iw"
show iw dev
show iw phy
if command -v iw >/dev/null 2>&1; then
    printf -- '-- modos anunciados:\n'
    iw phy 2>/dev/null | grep -iA2 'Supported interface modes' || true
    iw phy 2>/dev/null | grep -i 'monitor' || printf '(monitor no anunciado)\n'
fi
show nmcli dev status
show rfkill list

section "gh0st-wifi-rebind"
if mm_is_test; then
    printf '[test] se omite systemctl; se mira el fixture si existe\n'
else
    systemctl show gh0st-wifi-rebind.service -p LoadState -p ActiveState -p SubState -p UnitFileState 2>/dev/null || true
fi
[[ -e $(mm_rebind_state_file) ]] && { printf -- '-- estado guardado:\n'; cat "$(mm_rebind_state_file)"; }

section "Watchdog de rollback"
if mm_is_test; then
    printf '[test] se omite systemctl; estado en %s\n' "$STATE_DIR"
else
    systemctl list-timers --all modo-monitor-rollback.timer 2>/dev/null || true
fi
[[ -f $STATE_DIR/watchdog.env ]] && { printf -- '-- watchdog.env:\n'; cat "$STATE_DIR/watchdog.env"; } \
    || printf '(sin watchdog.env)\n'
[[ -f $OK_FILE ]] && { printf -- '-- confirmación presente:\n'; cat "$OK_FILE"; } \
    || printf '(sin /run/modo-monitor/ok)\n'
[[ -f $STATE_DIR/rollback-failed ]] && { printf -- '-- fallo previo:\n'; cat "$STATE_DIR/rollback-failed"; }
[[ -d $(mm_originals_dir) ]] && { printf -- '-- originales guardados:\n'; cat "$(mm_originals_manifest)" 2>/dev/null || true; } \
    || printf '(sin originales guardados)\n'
[[ -d $STATE_DIR/quarantine ]] && { printf -- '-- cuarentena:\n'; find "$STATE_DIR/quarantine" -mindepth 1 -maxdepth 3 | sed "s|^$STATE_DIR/quarantine/||"; } || true
[[ -f $LOG ]] && { printf -- '-- últimas líneas de rollback.log:\n'; tail -n 20 "$LOG"; }

if [[ -n $BACKUP ]]; then
    section "Comparación con el backup"
    BACKUP=$(readlink -f "$BACKUP")
    mm_verify_backup "$BACKUP"
    while read -r expected rel; do
        expected=${expected%$'\r'}
        rel=${rel%$'\r'}
        [[ -n $rel ]] || continue
        path=$(mm_syspath "/$rel")
        actual=$(mm_sha256_file "$path")
        if [[ ${actual,,} == "${expected,,}" && -n $actual ]]; then
            printf 'OK      %s\n' "$rel"
        elif [[ -z $actual ]]; then
            printf 'FALTA   %s\n' "$rel"
        else
            printf 'CAMBIA  %s (backup=%s actual=%s)\n' "$rel" "${expected:0:12}" "${actual:0:12}"
        fi
    done < "$BACKUP/restore-payload.sha256"
fi

section "Espacio en disco"
show df -h /

section "dmesg reciente (brcmfmac/sdio/mmc)"
if dmesg >/dev/null 2>&1; then
    dmesg | grep -Ei 'brcmfmac|brcmutil|sdio|mmc1|cfg80211' | tail -n 40 || true
else
    printf '(dmesg requiere root; ejecute el diagnóstico con sudo si lo necesita)\n'
fi

printf '\nDiagnóstico completado (solo lectura).\n'
