#!/usr/bin/env bash
# Arma un watchdog systemd que restaura stock si no aparece /run/modo-monitor/ok.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077

DRY_RUN=0
YES=0
PERSIST_REBOOT=0
ALLOW_NO_ETH0=0
DEADLINE=480
BACKUP=""
UNIT=modo-monitor-rollback
RESTORE_SCRIPT="$SCRIPT_DIR/restore-stock.sh"

usage() {
    cat <<'EOF'
Uso: arm-rollback.sh --backup DIRECTORIO [--deadline SEGUNDOS]
                    [--persist-reboot --yes] [--restore-script RUTA]
                    [--allow-no-eth0] [--dry-run] [--sysroot RUTA]

Arma modo-monitor-rollback.timer; plazo por defecto: 480 segundos.
Un watchdog anterior inactivo (restos tras reinicio o un intento fallido) se
retira automáticamente; si sigue activo hay que usar confirm-ok.sh antes.
El modo normal usa systemd-run transitorio y NO sobrevive a un reinicio.
--persist-reboot crea temporalmente /etc/systemd/system/modo-monitor-rollback.*
y los habilita en timers.target: requiere --yes y aprobación explícita del usuario.
Semántica tras reinicio (modo persistente): /run/modo-monitor/ok desaparece y el
temporizador vuelve a contar el plazo COMPLETO desde que arranca; si nadie
confirma otra vez, restaura stock. El plazo no se conserva entre reinicios.
--sysroot solo se usa con MM_TEST_MODE=1 para validar en un directorio temporal.
EOF
}

while (($#)); do
    case $1 in
        --backup)
            (($# >= 2)) || mm_die "--backup requiere una ruta."
            BACKUP=$2
            shift 2
            ;;
        --deadline)
            (($# >= 2)) || mm_die "--deadline requiere segundos."
            DEADLINE=$2
            shift 2
            ;;
        --persist-reboot)
            PERSIST_REBOOT=1
            shift
            ;;
        --restore-script)
            (($# >= 2)) || mm_die "--restore-script requiere una ruta."
            RESTORE_SCRIPT=$2
            shift 2
            ;;
        --yes)
            YES=1
            shift
            ;;
        --allow-no-eth0)
            ALLOW_NO_ETH0=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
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

[[ $DEADLINE =~ ^[0-9]+$ ]] || mm_die "El plazo debe ser un entero en segundos."
((DEADLINE >= 30)) || mm_die "Plazo demasiado corto; use al menos 30 segundos."
((DEADLINE <= 3600)) || mm_die "Plazo demasiado largo; use como máximo 3600 segundos."
[[ -n $BACKUP ]] || mm_die "Debe indicar explícitamente --backup."
mm_require_host
mm_require_root
mm_check_rescue_link "$ALLOW_NO_ETH0"
BACKUP=$(readlink -f "$BACKUP") || mm_die "No se puede resolver el backup."
RESTORE_SCRIPT=$(readlink -f "$RESTORE_SCRIPT") || mm_die "No se puede resolver restore-stock.sh."
[[ -x $RESTORE_SCRIPT ]] || mm_die "restore-stock.sh no es ejecutable: $RESTORE_SCRIPT"
if ((PERSIST_REBOOT == 1 && YES == 0 && DRY_RUN == 0)); then
    mm_die "--persist-reboot requiere --yes: crea unidades systemd temporales en /etc."
fi
if ((PERSIST_REBOOT)) && ! mm_is_test; then
    [[ $BACKUP != /tmp/* && $BACKUP != /run/* ]] \
        || mm_die "--persist-reboot exige un backup en disco persistente (no /tmp ni /run): $BACKUP"
    [[ $RESTORE_SCRIPT != /tmp/* && $RESTORE_SCRIPT != /run/* ]] \
        || mm_die "--persist-reboot exige restore-stock.sh en disco persistente: $RESTORE_SCRIPT"
fi

STATE_DIR=$(mm_syspath /var/lib/modo-monitor)
WRAPPER="$STATE_DIR/rollback-watchdog.sh"
STATE_FILE="$STATE_DIR/watchdog.env"
LOG=$(mm_syspath /home/christian/backup-modo-monitor/rollback.log)
SYSTEMD_DIR=$(mm_syspath /etc/systemd/system)
RUN_DIR=$(mm_syspath /run/modo-monitor)
OK_FILE="$RUN_DIR/ok"

# Restos de un watchdog anterior: si no está activo son basura (p. ej. tras un
# reinicio o un intento fallido) y bloqueaban cada reintento. Si está activo,
# no se toca: hay que confirmar o desarmar antes.
cleanup_stale_watchdog() {
    local path leftovers=0
    if ! mm_is_test && systemctl is-active --quiet "$UNIT.timer"; then
        mm_die "Ya hay un watchdog activo; confirme o desármelo antes con confirm-ok.sh."
    fi
    for path in "$WRAPPER" "$STATE_FILE" "$SYSTEMD_DIR/$UNIT.service" "$SYSTEMD_DIR/$UNIT.timer"; do
        if [[ -e $path || -L $path ]]; then leftovers=1; fi
    done
    ((leftovers)) || return 0
    [[ -f $STATE_FILE ]] \
        || mm_die "Hay restos de un watchdog anterior sin $STATE_FILE; revíselos a mano con confirm-ok.sh --disarm-only."
    grep -qx "unit=$UNIT" "$STATE_FILE" \
        || mm_die "$STATE_FILE no es de $UNIT; revíselo a mano."
    mm_warn "Se retiran restos inactivos de un watchdog anterior antes de armar el nuevo."
    mm_system_run systemctl stop "$UNIT.timer" || true
    mm_system_run systemctl stop "$UNIT.service" || true
    if [[ -f $SYSTEMD_DIR/$UNIT.timer ]]; then
        mm_system_run systemctl disable "$UNIT.timer" || true
    fi
    for path in "$SYSTEMD_DIR/$UNIT.timer" "$SYSTEMD_DIR/$UNIT.service"; do
        if [[ -e $path || -L $path ]]; then mm_run rm -f -- "$path"; fi
    done
    mm_run rm -f -- "$WRAPPER" "$STATE_FILE"
    mm_system_run systemctl daemon-reload
    mm_system_run systemctl reset-failed "$UNIT.service" "$UNIT.timer" || true
    return 0
}

if [[ $DRY_RUN == 1 ]]; then
    printf '[dry-run] verificar backup con: %q --backup %q --dry-run --yes\n' "$RESTORE_SCRIPT" "$BACKUP"
else
    # Esto valida hashes, kernel, alcance y comandos de restauración sin cambiar nada.
    restore_args=(--backup "$BACKUP" --dry-run --yes)
    if [[ -n $SYSROOT ]]; then restore_args+=(--sysroot "$SYSROOT"); fi
    "$RESTORE_SCRIPT" "${restore_args[@]}" >/dev/null
    if [[ -e $STATE_DIR/rollback-failed ]]; then
        mm_die "Hay un marcador de restauración fallida ($STATE_DIR/rollback-failed); revíselo y retírelo con confirm-ok.sh --disarm-only antes de armar otro watchdog."
    fi
    cleanup_stale_watchdog
fi

if [[ $DRY_RUN == 1 ]]; then
    printf '[dry-run] se crearía %q y se borraría %q\n' "$WRAPPER" "$OK_FILE"
    if ((PERSIST_REBOOT)); then
        printf '[dry-run] se instalarían y habilitarían %s.{service,timer}, OnActiveSec=%ss\n' "$SYSTEMD_DIR/$UNIT" "$DEADLINE"
    else
        printf '[dry-run]'
        mm_print_command systemd-run --unit="$UNIT" --on-active="${DEADLINE}s" --timer-property=AccuracySec=1s --property=Type=oneshot --property=TimeoutStartSec=600 "$WRAPPER"
    fi
    exit 0
fi

install -d -m 0700 "$STATE_DIR" "$RUN_DIR"
install -d -m 0700 "$(dirname "$LOG")"
touch "$LOG"
chmod 0600 "$LOG"
rm -f -- "$OK_FILE"

# Se escapan los valores con %q: systemd solo ejecuta este wrapper root-only.
{
    printf '#!/usr/bin/env bash\nset -euo pipefail\numask 077\n'
    printf 'RESTORE_SCRIPT=%q\n' "$RESTORE_SCRIPT"
    printf 'BACKUP=%q\n' "$BACKUP"
    printf 'LOG=%q\n' "$LOG"
    printf 'UNIT=%q\n' "$UNIT"
    printf 'STATE_DIR=%q\n' "$STATE_DIR"
    printf 'SYSTEMD_DIR=%q\n' "$SYSTEMD_DIR"
    printf 'OK_FILE=%q\n' "$OK_FILE"
    cat <<'WATCHDOG'
log() {
    printf '%s %s\n' "$(date --iso-8601=seconds)" "$*" >> "$LOG"
}
cleanup_persistent() {
    # Evita que un watchdog persistente vuelva a ejecutarse en cada arranque.
    if [[ -f "$SYSTEMD_DIR/$UNIT.timer" || -f "$SYSTEMD_DIR/$UNIT.service" ]]; then
        systemctl disable "$UNIT.timer" >/dev/null 2>&1 || true
        rm -f -- "$SYSTEMD_DIR/$UNIT.timer" "$SYSTEMD_DIR/$UNIT.service"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
}
exec 9>"$STATE_DIR/rollback.lock"
if ! flock -n 9; then
    log "Otra restauración en curso; este watchdog no hace nada."
    exit 0
fi
if [[ -e $OK_FILE ]]; then
    log "Confirmación presente; no se restaura."
    cleanup_persistent
    exit 0
fi
log "Sin $OK_FILE; comienza restauración stock."
# --allow-no-eth0: el watchdog restaura aunque eth0 no tenga la IP esperada;
# volver a stock importa más que conservar la sesión SSH.
if "$RESTORE_SCRIPT" --backup "$BACKUP" --from-watchdog --allow-no-eth0 >> "$LOG" 2>&1; then
    log "Restauración stock terminada correctamente."
    sync
else
    rc=$?
    log "FALLO la restauración stock (rc=$rc); se requiere rescate por Ethernet o SD. No se reinicia automáticamente."
    printf '%s\n' "$(date --iso-8601=seconds) rollback-failed rc=$rc" > "$STATE_DIR/rollback-failed"
fi
cleanup_persistent
WATCHDOG
} > "$WRAPPER"
if mm_is_test; then
    chmod 0700 "$WRAPPER"
else
    chown root:root "$WRAPPER"
    chmod 0700 "$WRAPPER"
fi
cat > "$STATE_FILE" <<EOF
unit=$UNIT
persist_reboot=$PERSIST_REBOOT
deadline_seconds=$DEADLINE
backup=$BACKUP
restore_script=$RESTORE_SCRIPT
log=$LOG
ok_file=$OK_FILE
EOF
chown root:root "$STATE_FILE" 2>/dev/null || true
chmod 0600 "$STATE_FILE"

if ((PERSIST_REBOOT)); then
    cat > "$SYSTEMD_DIR/$UNIT.service" <<EOF
# Generado por arm-rollback.sh; eliminar con confirm-ok.sh.
[Unit]
Description=Rollback temporal del experimento modo-monitor CYW43439

[Service]
Type=oneshot
ExecStart=$WRAPPER
TimeoutStartSec=600
UMask=0077
EOF
    cat > "$SYSTEMD_DIR/$UNIT.timer" <<EOF
# Generado por arm-rollback.sh; eliminar con confirm-ok.sh.
[Unit]
Description=Plazo de seguridad del experimento modo-monitor CYW43439

[Timer]
OnActiveSec=${DEADLINE}s
AccuracySec=1s
Unit=$UNIT.service

[Install]
WantedBy=timers.target
EOF
    chown root:root "$SYSTEMD_DIR/$UNIT.service" "$SYSTEMD_DIR/$UNIT.timer" 2>/dev/null || true
    chmod 0644 "$SYSTEMD_DIR/$UNIT.service" "$SYSTEMD_DIR/$UNIT.timer"
    mm_system_run systemctl daemon-reload
    mm_system_run systemctl enable --now "$UNIT.timer"
else
    mm_system_run systemd-run --unit="$UNIT" --description='Rollback temporal modo-monitor CYW43439' \
        --on-active="${DEADLINE}s" --timer-property=AccuracySec=1s \
        --property=Type=oneshot --property=TimeoutStartSec=600 "$WRAPPER"
fi

if mm_is_test; then
    printf '[test] no se arma ningún temporizador real; estado generado en %s\n' "$STATE_DIR"
    exit 0
fi
systemctl is-active --quiet "$UNIT.timer" || mm_die "El temporizador no quedó activo."
printf 'Watchdog armado: %s.timer, plazo %ss, backup %s\n' "$UNIT" "$DEADLINE" "$BACKUP"
printf 'Confirme solo tras validar: sudo %q\n' "$SCRIPT_DIR/confirm-ok.sh"
printf 'Log de restauración: %s\n' "$LOG"
