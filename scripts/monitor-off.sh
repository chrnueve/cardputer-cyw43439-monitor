#!/usr/bin/env bash
# Vuelve wlan0 a modo managed (nexctl mon 0 antes del cambio de tipo), idempotente.
# Endurecido F9: reintenta nexctl/iw y espera entre pasos.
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

log() { printf '[monitor-off] %s\n' "$*" >&2; }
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
CONN=${POS[1]-Manda Carallo}

[[ $IFACE =~ ^[A-Za-z0-9_.:-]+$ ]] || die "Nombre de interfaz no válido: $IFACE"
[[ $IFACE != eth* ]] || die "Estos scripts nunca tocan $IFACE; use la interfaz WiFi (wlan0)."
[[ $WAIT_SECS =~ ^[0-9]+$ ]] || die "--wait debe ser un entero en segundos."
((WAIT_SECS >= 0 && WAIT_SECS <= 600)) || die "--wait fuera de rango (0-600)."

iw_info() { "$IW" dev "$IFACE" info 2>/dev/null || true; }
iface_type() { iw_info | awk '/^[[:space:]]*type /{print $2; exit}'; }

wait_for_iface() {
    local waited=0 type
    type=$(iface_type)
    [[ -z $type ]] || return 0
    if ((WAIT_SECS == 0)); then die "$IFACE no existe."; fi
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

nmcli_connected() {
    "$NMCLI" -t -f DEVICE,STATE dev status 2>/dev/null \
        | awk -F: -v d="$IFACE" '$1 == d && $2 ~ /^connected/ {found=1} END {exit !found}'
}

connect_wlan0() {
    local i
    if nmcli_connected; then
        log "$IFACE ya está conectada en NetworkManager."
        return 0
    fi
    for ((i=1; i<=3; i++)); do
        if [[ -n $CONN ]] && "$NMCLI" con up id "$CONN" >/dev/null 2>&1; then
            log "Conectado el perfil '$CONN'."
            return 0
        fi
        if "$NMCLI" dev connect "$IFACE" >/dev/null 2>&1; then
            log "NetworkManager conectó $IFACE."
            return 0
        fi
        "$SLEEP" 1
    done
    log "AVISO: $IFACE quedó managed, pero NetworkManager no la reconectó."
    return 1
}

bring_down_monitor() {
    local type i managed_ok=0
    type=$(iface_type)
    # Let the firmware settle after a capture before disabling monitor mode;
    # calling nexctl mon 0 immediately after tcpdump triggered traps in F9.
    "$SLEEP" 2
    nexctl_mon 0 0
    "$SLEEP" 1
    if [[ $type == monitor ]]; then
        log "$IFACE está en monitor; se devuelve a managed."
        run_soft "$IP" link set "$IFACE" down
        "$SLEEP" 1
        for ((i=1; i<=3; i++)); do
            if run "$IW" dev "$IFACE" set type managed; then managed_ok=1; break; fi
            if ((i < 3)); then
                log "Cambio a managed falló (intento $i); se reintenta..."
                run_soft "$IP" link set "$IFACE" down
                "$SLEEP" 1
            fi
        done
        ((managed_ok)) || return 1
        run "$IP" link set "$IFACE" up || return 1
    else
        log "$IFACE ya está en modo '$type'; se asegura up y conexión."
        run "$IP" link set "$IFACE" up || return 1
    fi
    run_soft "$NMCLI" dev set "$IFACE" managed yes
    "$SLEEP" 1
    connect_wlan0 || true
    [[ $(iface_type) == managed ]]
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
    if bring_down_monitor; then break; fi
    if ((attempt >= 3)); then
        die "No se pudo devolver $IFACE a managed tras 3 intentos."
    fi
    log "El intento $attempt falló; se espera a que $IFACE vuelva y se repite."
    wait_for_iface
done

if nmcli_connected; then
    log "MANAGED_OK iface=$IFACE conn=$CONN"
else
    log "MANAGED_WARN iface=$IFACE conn=$CONN (sin conexión de NetworkManager)"
fi
"$IP" -br addr show "$IFACE" | sed -n '1p' || true