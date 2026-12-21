#!/usr/bin/env bash
# Valida un firmware candidato en [host] en una sola transacción:
# backup verificado -> watchdog armado -> instalación -> prueba rápida ->
# prueba completa -> confirmación. Si algo falla, restaura el stock.
# Lo ejecuta el usuario en el equipo con sudo; no pide contraseña.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BACKUP_SCRIPT="$SCRIPT_DIR/backup-stock.sh"
INSTALL_SCRIPT="$SCRIPT_DIR/install-experimental.sh"
RESTORE_SCRIPT="$SCRIPT_DIR/restore-stock.sh"
ARM_SCRIPT="$SCRIPT_DIR/arm-rollback.sh"
CONFIRM_SCRIPT="$SCRIPT_DIR/confirm-ok.sh"
STABILITY_SCRIPT="$SCRIPT_DIR/monitor-stability-test.sh"

FIRMWARE=""
SHA256=""
BACKUP=""
WORK_DIR=""
CHANNEL=6
QUICK_CYCLES=5
QUICK_CAPTURE=2
FULL_CYCLES=20
FULL_CAPTURE=5
DEADLINE=1800
WAIT_SECS=30
CONN="[ssid]"
IFACE=wlan0
DRY_RUN=0
YES=0
ALLOW_NO_ETH0=0
KEEP_WATCHDOG=0
NO_RESCUE_COPY=0

LOG_FILE=""
PHASE=init
FAILED=0
SUMMARY_DONE=0
QUICK_RC=""
FULL_RC=""
CONFIRMED=0
START_EPOCH=0
allow_arg=()

usage() {
    cat <<'EOF'
Uso: test-firmware-candidate.sh --firmware RUTA --sha256 HASH [opciones]

Instala un firmware candidato y lo valida con ciclos de monitor, dejando el
equipo en stock si algo falla. Ejecutar en [host] con sudo.

Pasos:
  1. Verifica el SHA-256 del candidato.
  2. Crea (o reutiliza) un backup verificado del firmware/módulos actuales.
  3. Arma el watchdog de rollback con ese backup.
  4. Instala el candidato (install-experimental.sh) y recarga el driver.
  5. Prueba rápida (5 ciclos por defecto); si pasa, prueba completa (20).
  6. Si todo pasa, confirm-ok.sh desarma el watchdog. Si algo falla,
     restore-stock.sh restaura el stock y se desarma el watchdog.

Opciones:
  --firmware RUTA        binario candidato (obligatorio; p. ej. /home/[user]/f1/...)
  --sha256 HASH          SHA-256 esperado del candidato (obligatorio; también --firmware-sha256)
  --backup DIR           backup a usar: si existe se verifica y se reutiliza; si no,
                         se crea ahí (por defecto <work-dir>/backup)
  --work-dir DIR         logs y pcaps (por defecto
                         /home/[user]/backup-modo-monitor/fw-validation-<fecha>)
  --channel C            canal 2,4 GHz (1-14; por defecto 6)
  --quick-cycles N       ciclos de la prueba rápida (por defecto 5)
  --quick-capture-secs S captura por ciclo en la prueba rápida (por defecto 2)
  --cycles N             ciclos de la prueba completa (por defecto 20)
  --capture-secs S       captura por ciclo en la prueba completa (por defecto 5)
  --deadline S           plazo del watchdog en segundos (por defecto 1800)
  --wait S               espera máxima a que wlan0 reaparezca (30)
  --conn PERFIL          perfil de NetworkManager ("[ssid]")
  --iface IF             interfaz WiFi (wlan0; nunca eth*)
  --allow-no-eth0        permite seguir sin la IP de rescate en eth0 (solo con acceso físico)
  --keep-watchdog-on-fail deja el watchdog armado si la restauración falla
  --no-rescue-copy       no escribe la copia de rescate en /boot/firmware al hacer el backup
  --yes                  ejecución real (obligatorio; sin --yes se aborta salvo --dry-run)
  --dry-run              solo imprime el plan
  -h, --help             esta ayuda
EOF
}

log() {
    if [[ -n $LOG_FILE ]]; then
        printf '[validacion] %s\n' "$*" | tee -a "$LOG_FILE" >&2
    else
        printf '[validacion] %s\n' "$*" >&2
    fi
}
die() { log "ERROR: $*"; exit 1; }

run_print() {
    printf '[dry-run]' >&2
    printf ' %q' "$@" >&2
    printf '\n' >&2
}

# Ejecuta una etapa duplicando su salida en el log. En dry-run solo la imprime.
run_stage() {
    if ((DRY_RUN)); then
        run_print "$@"
        return 0
    fi
    "$@" 2>&1 | tee -a "$LOG_FILE"
}

need_val() { (($2 >= 2)) || die "$1 requiere un valor."; }
while (($#)); do
    case $1 in
        --firmware) need_val "$1" $#; FIRMWARE=$2; shift 2 ;;
        --sha256|--firmware-sha256) need_val "$1" $#; SHA256=$2; shift 2 ;;
        --backup) need_val "$1" $#; BACKUP=$2; shift 2 ;;
        --work-dir) need_val "$1" $#; WORK_DIR=$2; shift 2 ;;
        --channel) need_val "$1" $#; CHANNEL=$2; shift 2 ;;
        --quick-cycles) need_val "$1" $#; QUICK_CYCLES=$2; shift 2 ;;
        --quick-capture-secs) need_val "$1" $#; QUICK_CAPTURE=$2; shift 2 ;;
        --cycles) need_val "$1" $#; FULL_CYCLES=$2; shift 2 ;;
        --capture-secs) need_val "$1" $#; FULL_CAPTURE=$2; shift 2 ;;
        --deadline) need_val "$1" $#; DEADLINE=$2; shift 2 ;;
        --wait) need_val "$1" $#; WAIT_SECS=$2; shift 2 ;;
        --conn) need_val "$1" $#; CONN=$2; shift 2 ;;
        --iface) need_val "$1" $#; IFACE=$2; shift 2 ;;
        --allow-no-eth0) ALLOW_NO_ETH0=1; shift ;;
        --keep-watchdog-on-fail) KEEP_WATCHDOG=1; shift ;;
        --no-rescue-copy) NO_RESCUE_COPY=1; shift ;;
        --yes) YES=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Opción desconocida: $1 (use --help)" ;;
    esac
done

[[ -n $FIRMWARE ]] || die "Falta --firmware."
[[ -n $SHA256 ]] || die "Falta --sha256 (o --firmware-sha256)."
SHA256=${SHA256//$'\r'/}
SHA256=${SHA256// /}
[[ $SHA256 =~ ^[0-9a-fA-F]{64}$ ]] || die "SHA-256 no válido: $SHA256"
SHA256=${SHA256,,}
[[ -f $FIRMWARE && ! -L $FIRMWARE ]] || die "El candidato debe ser un archivo regular (no symlink): $FIRMWARE"
[[ -s $FIRMWARE ]] || die "El candidato está vacío: $FIRMWARE"
actual=$(sha256sum -- "$FIRMWARE" | awk '{print $1}')
[[ $actual == "$SHA256" ]] || die "SHA-256 no coincide: esperado $SHA256, real $actual"
[[ $IFACE =~ ^[A-Za-z0-9_.:-]+$ ]] || die "Nombre de interfaz no válido: $IFACE"
[[ $IFACE != eth* ]] || die "Este flujo nunca toca $IFACE; use la interfaz WiFi (wlan0)."
for v in CHANNEL:1:14 QUICK_CYCLES:1:50 QUICK_CAPTURE:1:120 FULL_CYCLES:1:50 FULL_CAPTURE:1:120 DEADLINE:30:3600 WAIT_SECS:0:600; do
    name=${v%%:*}; rest=${v#*:}; min=${rest%%:*}; max=${rest#*:}
    val=${!name}
    [[ $val =~ ^[0-9]+$ ]] || die "--$name debe ser un número (valor: $val)."
    val=$((10#$val))
    ((val >= min && val <= max)) || die "--$name fuera de rango ($min-$max): $val"
    printf -v "$name" '%s' "$val"
done
for f in "$BACKUP_SCRIPT" "$INSTALL_SCRIPT" "$RESTORE_SCRIPT" "$ARM_SCRIPT" "$CONFIRM_SCRIPT" "$STABILITY_SCRIPT"; do
    [[ -f $f ]] || die "Falta $f (los scripts deben estar juntos)."
    bash -n "$f" || die "$f no pasa bash -n."
done

if ((ALLOW_NO_ETH0)); then allow_arg=(--allow-no-eth0); fi

TS=$(date +%Y%m%d-%H%M%S)
WORK_DIR=${WORK_DIR:-/home/[user]/backup-modo-monitor/fw-validation-$TS}
BACKUP=${BACKUP:-$WORK_DIR/backup}

# Resumen final, también si el script muere a mitad.
summary() {
    ((SUMMARY_DONE)) && return 0
    SUMMARY_DONE=1
    log "Resumen: candidato=$SHA256 backup=$BACKUP"
    log "  prueba rápida: ${QUICK_RC:-no ejecutada}; prueba completa: ${FULL_RC:-no ejecutada}; confirmado: $([[ $CONFIRMED == 1 ]] && echo si || echo no)"
    if ((DRY_RUN)); then
        log "Dry-run: no se ha tocado el dispositivo."
    else
        log "Log: $LOG_FILE"
    fi
}

# Restaura el stock y desarma el watchdog. Idempotente.
fail_and_restore() {
    ((FAILED)) && return 0
    FAILED=1
    log "La validación no ha pasado; se restaura el stock desde $BACKUP."
    # El watchdog se deja armado hasta después de restaurar: si la restauración
    # manual se colgara, el temporizador sigue siendo la red de seguridad.
    local restore_ok=0
    if run_stage bash "$RESTORE_SCRIPT" --backup "$BACKUP" --yes "${allow_arg[@]}"; then
        restore_ok=1
        log "Stock restaurado."
    else
        log "ERROR: la restauración manual falló; revise dmesg y el plan de rescate por SD."
    fi
    if ((restore_ok || !KEEP_WATCHDOG)); then
        run_stage bash "$CONFIRM_SCRIPT" --disarm-only \
            || log "AVISO: no se pudo desarmar el watchdog; revíselo con confirm-ok.sh."
    else
        log "Se deja el watchdog armado para que reintente la restauración al vencer."
    fi
    return 0
}

on_exit() {
    local rc=$?
    if ((rc != 0)) && ((!FAILED)) && [[ $PHASE == armed || $PHASE == installed ]]; then
        fail_and_restore || true
    fi
    summary
    exit "$rc"
}
trap on_exit EXIT

if ((DRY_RUN)); then
    log "Plan de validación (dry-run, no se ejecuta nada):"
    log "  1. candidato $FIRMWARE con sha256 $SHA256 ya verificado"
    log "  2. backup verificado en $BACKUP (se crea si no existe)"
    log "  3. $ARM_SCRIPT --backup $BACKUP --deadline $DEADLINE ${allow_arg[*]:-}"
    log "  4. $INSTALL_SCRIPT --backup $BACKUP --firmware $FIRMWARE --firmware-sha256 $SHA256 --yes"
    log "  5. $STABILITY_SCRIPT --yes --cycles $QUICK_CYCLES --channel $CHANNEL --capture-secs $QUICK_CAPTURE --wait $WAIT_SECS"
    log "  6. si pasa: $STABILITY_SCRIPT --yes --cycles $FULL_CYCLES --channel $CHANNEL --capture-secs $FULL_CAPTURE --wait $WAIT_SECS"
    log "  7. si todo pasa: $CONFIRM_SCRIPT; si algo falla: $RESTORE_SCRIPT --backup $BACKUP --yes y $CONFIRM_SCRIPT --disarm-only"
    log "  logs y pcaps en $WORK_DIR"
    exit 0
fi

((YES)) || die "La ejecución real requiere --yes tras revisar el plan (use --dry-run)."
((EUID == 0)) || die "Ejecuta con sudo (root) en [host]."
[[ $(hostname) == [host] ]] || die "Este flujo solo se ejecuta en [host] (host actual: $(hostname))."

install -d "$WORK_DIR"
chmod 0700 "$WORK_DIR"
LOG_FILE="$WORK_DIR/validation.log"
: > "$LOG_FILE"
chmod 0600 "$LOG_FILE"
START_EPOCH=$(date +%s)
log "Validación de firmware candidato: $FIRMWARE"
log "SHA-256 esperado: $SHA256 (verificado)"
log "Kernel: $(uname -r); host: $(hostname)"

# --- 1-2. backup verificado ------------------------------------------------
PHASE=prepared
if [[ -d $BACKUP ]]; then
    log "Se reutiliza el backup existente: $BACKUP (se verifica antes de usarlo)."
    bash "$RESTORE_SCRIPT" --backup "$BACKUP" --dry-run --yes "${allow_arg[@]}" >/dev/null \
        || die "El backup existente no pasa la verificación; no se instala nada."
else
    backup_args=(--dest "$BACKUP")
    if ((NO_RESCUE_COPY)); then backup_args+=(--no-rescue-copy); fi
    log "Creando backup del firmware/módulos actuales en $BACKUP..."
    run_stage bash "$BACKUP_SCRIPT" "${backup_args[@]}" \
        || die "El backup falló; no se instala nada."
fi
log "Backup listo: $BACKUP"
log "Firmware actual: $(sha256sum -- /lib/firmware/cypress/cyfmac43439-sdio.bin | awk '{print $1}')"

# --- 3. watchdog ----------------------------------------------------------
log "Armando watchdog (plazo ${DEADLINE}s)..."
run_stage bash "$ARM_SCRIPT" --backup "$BACKUP" --deadline "$DEADLINE" "${allow_arg[@]}" \
    || die "No se pudo armar el watchdog; no se instala el candidato."
PHASE=armed

# --- 4. instalación -------------------------------------------------------
log "Instalando el candidato y recargando el driver..."
PHASE=installed
if ! run_stage bash "$INSTALL_SCRIPT" --backup "$BACKUP" \
        --firmware "$FIRMWARE" --firmware-sha256 "$SHA256" --yes "${allow_arg[@]}"; then
    log "La instalación/recarga del candidato falló."
    fail_and_restore
    exit 1
fi

# --- 5-6. pruebas de estabilidad ------------------------------------------
log "Prueba rápida: $QUICK_CYCLES ciclos, captura ${QUICK_CAPTURE}s..."
QUICK_RC=0
run_stage bash "$STABILITY_SCRIPT" --yes --cycles "$QUICK_CYCLES" --channel "$CHANNEL" \
    --capture-secs "$QUICK_CAPTURE" --wait "$WAIT_SECS" --iface "$IFACE" --conn "$CONN" \
    --work-dir "$WORK_DIR/quick" || QUICK_RC=$?
if ((QUICK_RC != 0)); then
    log "La prueba rápida falló (rc=$QUICK_RC)."
    fail_and_restore
    exit 1
fi

elapsed=$(($(date +%s) - START_EPOCH))
if ((elapsed > DEADLINE - 300)); then
    log "AVISO: el watchdog vence en ~$((DEADLINE - elapsed))s; la prueba completa puede ser interrumpida por la restauración."
fi

log "Prueba completa: $FULL_CYCLES ciclos, captura ${FULL_CAPTURE}s..."
FULL_RC=0
run_stage bash "$STABILITY_SCRIPT" --yes --cycles "$FULL_CYCLES" --channel "$CHANNEL" \
    --capture-secs "$FULL_CAPTURE" --wait "$WAIT_SECS" --iface "$IFACE" --conn "$CONN" \
    --work-dir "$WORK_DIR/full" || FULL_RC=$?
if ((FULL_RC != 0)); then
    log "La prueba completa falló (rc=$FULL_RC)."
    fail_and_restore
    exit 1
fi

# --- 7. confirmación ------------------------------------------------------
log "Validación superada; se confirma y se desarma el watchdog..."
run_stage bash "$CONFIRM_SCRIPT" || die "No se pudo confirmar el experimento; revise /run/modo-monitor/ok."
PHASE=done
CONFIRMED=1
log "VALIDACION_OK: el candidato $SHA256 pasó $QUICK_CYCLES + $FULL_CYCLES ciclos sin crashes."
log "El firmware candidato queda instalado y el watchdog desarmado."
