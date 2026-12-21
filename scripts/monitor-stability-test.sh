#!/usr/bin/env bash
# Prueba de estabilidad del modo monitor: N ciclos monitor -> captura -> managed
# con registro, contadores y detección de crash del firmware (dmesg).
# Por defecto es --dry-run: no toca el dispositivo. En el equipo se ejecuta
# como root (sudo) con --yes. No llama a sudo por sí mismo.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
MONITOR_ON="$SCRIPT_DIR/monitor-on.sh"
MONITOR_OFF="$SCRIPT_DIR/monitor-off.sh"

CYCLES=3
CHANNEL=6
CAPTURE_SECS=5
MAX_FRAMES=200
IFACE=wlan0
CONN="Manda Carallo"
DELAY=2
WAIT_SECS=30
DRY_RUN=1
NO_RESTORE=0
WORK_DIR=""
LOG_FILE=""
PCAP_DIR=""
# Comandos sustituibles solo para pruebas locales; en el equipo son los reales.
TCPDUMP=${TCPDUMP:-tcpdump}
TIMEOUT=${TIMEOUT:-timeout}
DMESG=${DMESG:-dmesg}
LSMOD=${LSMOD:-lsmod}
SLEEP=${SLEEP:-sleep}
IW=${IW:-iw}
NMCLI=${NMCLI:-nmcli}
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

# Patrones de crash del firmware/SDIO vistos en F2 (dongle trap, re-enumeración).
CRASH_RE='brcmf_fw_crashed|dongle trap|firmware crash|brcmfmac.*(crash|fault|timeout)|sdio.*(reset|re-?enumerat)|mmc[0-9]+:.*(timeout|error -110)'

usage() {
    cat <<'EOF'
Uso: monitor-stability-test.sh [opciones]

Ejecuta N ciclos: monitor-on -> captura con tcpdump -> monitor-off, contando
éxitos, fallos, crashes del firmware (dmesg) y pérdidas de interfaz.

Opciones:
  --cycles N         ciclos (1-50; por defecto 3)
  --channel C        canal 2,4 GHz (1-14; por defecto 6)
  --capture-secs S   segundos de captura por ciclo (1-120; por defecto 5)
  --max-frames N     frames máximos por captura (por defecto 200)
  --iface IF         interfaz WiFi (por defecto wlan0; nunca eth*)
  --conn PERFIL      perfil de NetworkManager (por defecto "Manda Carallo")
  --delay S          espera entre ciclos (por defecto 2)
  --wait S           espera máxima a que wlan0 reaparezca tras un crash (30)
  --work-dir DIR     dónde guardar pcap y log (por defecto en
                     /home/christian/backup-modo-monitor/monitor-stability-<fecha>)
  --yes              ejecución REAL (requiere root); sin esto solo dry-run
  --dry-run          fuerza el modo plan (por defecto)
  --no-restore-on-fail  no intenta volver a managed al salir si algo falla
  -h, --help         esta ayuda

Salida: resumen con contadores y código 0 solo si no hubo fallos ni crashes.
EOF
}

log() {
    if [[ -n $LOG_FILE ]]; then
        printf '[stability] %s\n' "$*" | tee -a "$LOG_FILE" >&2
    else
        printf '[stability] %s\n' "$*" >&2
    fi
}
die() { log "ERROR: $*"; exit 1; }

need_val() { (($2 >= 2)) || die "$1 requiere un valor."; }
while (($#)); do
    case $1 in
        --cycles) need_val "$1" $#; CYCLES=$2; shift 2 ;;
        --channel) need_val "$1" $#; CHANNEL=$2; shift 2 ;;
        --capture-secs) need_val "$1" $#; CAPTURE_SECS=$2; shift 2 ;;
        --max-frames) need_val "$1" $#; MAX_FRAMES=$2; shift 2 ;;
        --iface) need_val "$1" $#; IFACE=$2; shift 2 ;;
        --conn) need_val "$1" $#; CONN=$2; shift 2 ;;
        --delay) need_val "$1" $#; DELAY=$2; shift 2 ;;
        --wait) need_val "$1" $#; WAIT_SECS=$2; shift 2 ;;
        --work-dir) need_val "$1" $#; WORK_DIR=$2; shift 2 ;;
        --yes) DRY_RUN=0; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        --no-restore-on-fail) NO_RESTORE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Opción desconocida: $1 (use --help)" ;;
    esac
done

[[ $IFACE =~ ^[A-Za-z0-9_.:-]+$ ]] || die "Nombre de interfaz no válido: $IFACE"
[[ $IFACE != eth* ]] || die "Esta prueba nunca toca $IFACE; use la interfaz WiFi (wlan0)."
for v in CYCLES:1:50 CHANNEL:1:14 CAPTURE_SECS:1:120 MAX_FRAMES:1:100000 DELAY:0:60 WAIT_SECS:0:600; do
    name=${v%%:*}; rest=${v#*:}; min=${rest%%:*}; max=${rest#*:}
    val=${!name}
    [[ $val =~ ^[0-9]+$ ]] || die "--$name debe ser un número (valor: $val)."
    val=$((10#$val))
    ((val >= min && val <= max)) || die "--$name fuera de rango ($min-$max): $val"
    printf -v "$name" '%s' "$val"
done

for f in "$MONITOR_ON" "$MONITOR_OFF"; do
    [[ -f $f ]] || die "Falta $f (los scripts deben estar juntos)."
    bash -n "$f" || die "$f no pasa bash -n."
done

if ((!DRY_RUN)); then
    ((EUID == 0)) || die "La prueba real requiere root (sudo). En local use el dry-run."
    for c in "$IW" "$TCPDUMP" "$TIMEOUT" "$NMCLI"; do
        command -v "$c" >/dev/null 2>&1 || die "No existe el comando $c."
    done
fi

TS=$(date +%Y%m%d-%H%M%S)
LOG_FILE=""
PCAP_DIR=""
if ((!DRY_RUN)); then
    WORK_DIR=${WORK_DIR:-/home/christian/backup-modo-monitor/monitor-stability-$TS}
    install -d "$WORK_DIR"
    chmod 0700 "$WORK_DIR"
    PCAP_DIR=$WORK_DIR
    LOG_FILE="$WORK_DIR/stability.log"
    : > "$LOG_FILE"
    chmod 0600 "$LOG_FILE"
fi

OK=0
FAIL=0
CRASHES=0
IFACE_LOST=0
CAPTURES_EMPTY=0
SUMMARY_DONE=0
RESTORE_PENDING=0

iface_present() { "$IW" dev "$IFACE" info >/dev/null 2>&1; }

dmesg_mark() {
    local n
    if ! "$DMESG" >/dev/null 2>&1; then
        printf '\n'
        return 0
    fi
    n=$("$DMESG" 2>/dev/null | wc -l)
    printf '%s\n' "$n"
}

dmesg_since() {
    local mark=$1
    [[ $mark =~ ^[0-9]+$ ]] || return 0
    "$DMESG" 2>/dev/null | tail -n +"$((mark + 1))" || true
}

module_loaded() {
    "$LSMOD" 2>/dev/null | awk '$1 ~ /^brcmfmac/ {found=1} END {exit !found}'
}

check_crash() {
    local mark=$1 lines count line crashed=0
    lines=$(dmesg_since "$mark")
    if [[ -n $lines ]]; then
        count=$(printf '%s\n' "$lines" | grep -Eic "$CRASH_RE" || true)
        if ((count > 0)); then
            crashed=1
            log "  CRASH del firmware detectado en dmesg:"
            while IFS= read -r line; do
                log "    dmesg: $line"
            done < <(printf '%s\n' "$lines" | grep -Ei "$CRASH_RE" | tail -n 8)
        fi
    fi
    if ! module_loaded; then
        crashed=1
        log "  brcmfmac no está cargado (posible crash o rollback del watchdog)."
    fi
    if ((crashed)); then
        CRASHES=$((CRASHES + 1))
    fi
    return 0
}

run_logged() {
    if ((DRY_RUN)); then
        "$@"
    elif [[ -n $LOG_FILE ]]; then
        "$@" 2>&1 | tee -a "$LOG_FILE"
    else
        "$@"
    fi
}

capture_cycle() {
    local pcap=$1 rc=0 link
    if ((DRY_RUN)); then
        log "  [dry-run] $TIMEOUT -s INT $CAPTURE_SECS $TCPDUMP -i $IFACE -w $pcap -c $MAX_FRAMES"
        return 0
    fi
    "$TIMEOUT" -s INT "$CAPTURE_SECS" "$TCPDUMP" -i "$IFACE" -w "$pcap" -c "$MAX_FRAMES" \
        2>>"$LOG_FILE" || rc=$?
    # 124 es lo normal: expira el plazo y tcpdump cierra el pcap.
    if ((rc != 0 && rc != 124)); then
        log "  AVISO: tcpdump terminó con rc=$rc"
    fi
    if [[ ! -s $pcap ]]; then
        log "  captura vacía: $pcap"
        return 1
    fi
    link=$("$TCPDUMP" -r "$pcap" -c 1 2>&1 | head -n1 || true)
    log "  captura: $pcap ($(stat -c %s -- "$pcap") bytes)"
    [[ -z $link ]] || log "  $link"
    case $link in
        *EN10MB*) log "  AVISO: DLT EN10MB (quirk conocido: el payload es radiotap)." ;;
    esac
    return 0
}

run_cycle() {
    local n=$1 pcap mark on_ok=0 off_ok=0 cap_ok=0 crashes_before=$CRASHES
    local -a dry=()
    if ((DRY_RUN)); then dry=(--dry-run); fi
    pcap="${PCAP_DIR:-/tmp/monitor-stability}/cycle-$n.pcap"
    log "=== Ciclo $n/$CYCLES ==="
    mark=$(dmesg_mark)

    log "monitor-on"
    if run_logged bash "$MONITOR_ON" "${dry[@]}" --wait "$WAIT_SECS" "$IFACE" "$CHANNEL"; then
        on_ok=1
    else
        log "  monitor-on: FALLO"
    fi
    if ((on_ok)) && ((!DRY_RUN)); then
        RESTORE_PENDING=1
        if ! iface_present; then
            IFACE_LOST=$((IFACE_LOST + 1))
            log "  interfaz $IFACE ausente tras monitor-on"
        fi
    fi

    if ((on_ok)); then
        if capture_cycle "$pcap"; then
            cap_ok=1
        else
            CAPTURES_EMPTY=$((CAPTURES_EMPTY + 1))
        fi
    fi

    log "monitor-off"
    if run_logged bash "$MONITOR_OFF" "${dry[@]}" --wait "$WAIT_SECS" "$IFACE" "$CONN"; then
        off_ok=1
        RESTORE_PENDING=0
    else
        log "  monitor-off: FALLO"
    fi
    # Una sola comprobación por ciclo: cubre crash durante monitor o captura.
    if ((!DRY_RUN)); then check_crash "$mark"; fi

    if ((on_ok && cap_ok && off_ok)) && ((CRASHES == crashes_before)); then
        OK=$((OK + 1))
        log "  ciclo $n: OK"
    else
        FAIL=$((FAIL + 1))
        log "  ciclo $n: FALLO (on=$on_ok captura=$cap_ok off=$off_ok crashes=$((CRASHES - crashes_before)))"
    fi
    ((off_ok)) || return 1
    return 0
}

summary() {
    ((SUMMARY_DONE)) && return 0
    SUMMARY_DONE=1
    log "Resumen: ciclos=$CYCLES OK=$OK FALLO=$FAIL crashes=$CRASHES interfaz-perdida=$IFACE_LOST capturas-vacias=$CAPTURES_EMPTY"
    if ((DRY_RUN)); then
        log "Dry-run: no se ha tocado el dispositivo ni se ha creado nada."
    else
        log "PCAPs y log en: $WORK_DIR"
    fi
    if ((FAIL == 0 && CRASHES == 0)); then
        log "Resultado: ESTABLE"
    else
        log "Resultado: INESTABLE (revise el log y dmesg)"
    fi
}

on_exit() {
    local rc=$?
    if ((!DRY_RUN && !NO_RESTORE && RESTORE_PENDING)); then
        log "Restaurando managed antes de salir..."
        bash "$MONITOR_OFF" --wait "$WAIT_SECS" "$IFACE" "$CONN" || log "AVISO: no se pudo restaurar managed."
    fi
    summary
    exit "$rc"
}
trap on_exit EXIT

log "Prueba de estabilidad: ciclos=$CYCLES canal=$CHANNEL captura=${CAPTURE_SECS}s iface=$IFACE"
if ((DRY_RUN)); then
    log "Modo dry-run (por defecto): no se ejecuta nada real. En el equipo: sudo $0 --yes"
else
    log "Modo REAL: se pondrá $IFACE en monitor y se capturará tráfico."
fi

for ((i = 1; i <= CYCLES; i++)); do
    if ! run_cycle "$i"; then
        log "No se pudo volver a managed; se detiene la prueba."
        break
    fi
    if ((i < CYCLES)); then "$SLEEP" "$DELAY"; fi
done

if ((FAIL > 0 || CRASHES > 0)); then
    exit 1
fi
