#!/usr/bin/env bash
# Activa modo monitor en wlan0 (CYW43439 nexmon) de forma idempotente y
# tolerante a que la interfaz desaparezca tras un crash del firmware (SDIO).
# Secuencia validada: disconnect/down -> type monitor -> up -> canal -> nexctl mon 2.
# Endurecido F9: reintenta canal/nexctl y no continúa si el canal no queda fijado.
set -euo pipefail

NEXCTL=${NEXCTL:-/opt/modo-monitor/bin/nexctl}
WAIT_SECS=${WAIT_SECS:-30}
DRY_RUN=${DRY_RUN:-0}
IW=${IW:-iw}
IP=${IP:-ip}
NMCLI=${NMCLI:-nmcli}
SLEEP=${SLEEP:-sleep}
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

log() { printf '[monitor-on] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

run() {
    if ((DRY_RUN)); then
        printf '[dry-run]' >&2
        printf ' %q' "$@" >&2
        printf '\n' >&2
    else
        "$@"
    fi
}

run_soft() {
    if ((DRY_RUN)); then
        run "$@"
    else
        "$@" >/dev/null 2>&1 || true
    fi
}

POS=()
while (($#)); do
    case $1 in
        --dry-run) DRY_RUN=1; shift ;;
        --wait)
            (($# >= 2)) || die "--wait requiere segundos."
            WAIT_SECS=$2
            shift 2
            ;;
        -h|--help) exit 0 ;;
        --) shift; POS+=("$@"); break ;;
        -*) die "Opción desconocida: $1" ;;
        *) POS+=("$1"); shift ;;
    esac
done
IFACE=${POS[0]:-wlan0}
CHAN=${POS[1]:-6}

[[ $IFACE =~ ^[A-Za-z0-9_.:-]+$ ]] || die "Nombre de interfaz no válido: $IFACE"
[[ $IFACE != eth* ]] || die "Estos scripts nunca tocan $IFACE; use la interfaz WiFi (wlan0)."
[[ $WAIT_SECS =~ ^[0-9]+$ ]] || die "--wait debe ser un entero en segundos."
((WAIT_SECS >= 0 && WAIT_SECS <= 600)) || die "--wait fuera de rango (0-600)."
[[ $CHAN =~ ^[0-9]+$ ]] || die "El canal debe ser un número."
((CHAN >= 1 && CHAN <= 14)) || die "Canal $CHAN fuera de 2,4 GHz (1-14)."

iw_info() { "$IW" dev "$IFACE" info 2>/dev/null || true; }
iface_type() { iw_info | awk '/^[[:space:]]*type /{print $2; exit}'; }

wait_for_iface() {
    local waited=0 type
    type=$(iface_type)
    [[ -z $type ]] || return 0
    if ((WAIT_SECS == 0)); then
        die "$IFACE no existe."
    fi
    log "La interfaz $IFACE no existe todavía; se espera hasta ${WAIT_SECS}s..."
    while ((waited < WAIT_SECS)); do
        "$SLEEP" 1
        waited=$((waited + 1))
        type=$(iface_type)
        if [[ -n $type ]]; then
            log "$IFACE reapareció a los ${waited}s (tipo $type)."
            return 0
        fi
    done
    die "$IFACE no reapareció en ${WAIT_SECS}s."
}

nexctl_mon() {
    local mode=$1 required=${2:-1} i
    if ! command -v "$NEXCTL" >/dev/null 2>&1; then
        if ((required)); then log "ERROR: no existe nexctl en $NEXCTL."; return 1; fi
        log "AVISO: no existe nexctl en $NEXCTL."
        return 0
    fi
    for ((i=1; i<=3; i++)); do
        if run "$NEXCTL" mon "$mode"; then return 0; fi
        if ((i < 3)); then "$SLEEP" 1; fi
    done
    if ((required)); then
        log "ERROR: nexctl mon $mode falló tras 3 intentos."
        return 1
    fi
    log "AVISO: nexctl mon $mode falló (puede que ya estuviera en ese modo)."
    return 0
}

bring_up_monitor() {
    local type ch_ok=0 i
    type=$(iface_type)
    if [[ $type == monitor ]]; then
        log "$IFACE ya está en modo monitor; se asegura up, canal y nexctl."
        "$IP" link set "$IFACE" up || return 1
        "$SLEEP" 1
        for ((i=1; i<=5; i++)); do
            if "$IW" dev "$IFACE" set channel "$CHAN"; then ch_ok=1; break; fi
            if ((i < 5)); then "$SLEEP" 1; fi
        done
        ((ch_ok)) || { log "ERROR: no se pudo fijar canal $CHAN."; return 1; }
        nexctl_mon 2 0 || return 1
        return 0
    fi
    log "$IFACE está en modo '$type'; se cambia a monitor."
    run_soft "$NMCLI" dev disconnect "$IFACE"
    run_soft "$NMCLI" dev set "$IFACE" managed no
    run_soft "$IP" link set "$IFACE" down
    "$SLEEP" 1
    run "$IW" dev "$IFACE" set type monitor || return 1
    run "$IP" link set "$IFACE" up || return 1
    "$SLEEP" 1
    for ((i=1; i<=5; i++)); do
        if run "$IW" dev "$IFACE" set channel "$CHAN"; then ch_ok=1; break; fi
        if ((i < 5)); then
            log "Canal $CHAN no se fijó (intento $i); se reintenta..."
            "$SLEEP" 1
            run_soft "$IP" link set "$IFACE" down
            run_soft "$IP" link set "$IFACE" up
            "$SLEEP" 1
        fi
    done
    ((ch_ok)) || { log "ERROR: no se pudo fijar canal $CHAN tras 5 intentos."; return 1; }
    "$SLEEP" 1
    nexctl_mon 2 1 || return 1
    [[ $(iface_type) == monitor ]]
}

if ((DRY_RUN)); then
    log "Plan (no se ejecuta nada)."
    exit 0
fi

((EUID == 0)) || die "Ejecuta con sudo (root)."
command -v "$IW" >/dev/null 2>&1 || die "No existe iw."
command -v "$IP" >/dev/null 2>&1 || die "No existe ip."
command -v "$NMCLI" >/dev/null 2>&1 || die "No existe nmcli."

attempt=0
wait_for_iface
while :; do
    attempt=$((attempt + 1))
    if bring_up_monitor; then break; fi
    if ((attempt >= 3)); then
        die "No se pudo poner $IFACE en monitor tras 3 intentos."
    fi
    log "El intento $attempt falló; se espera a que $IFACE vuelva y se repite."
    wait_for_iface
done

if ! iw_info | grep 'channel' >/dev/null; then
    die "$IFACE no tiene canal configurado tras la secuencia."
fi
log "MONITOR_OK iface=$IFACE canal=$CHAN"
iw_info | sed -n '1,12p'