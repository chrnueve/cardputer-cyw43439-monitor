#!/usr/bin/env bash
# Crea la confirmación y desarma el watchdog del experimento actual.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077

DRY_RUN=0
DISARM_ONLY=0
UNIT=modo-monitor-rollback

usage() {
    cat <<'EOF'
Uso: confirm-ok.sh [--dry-run] [--disarm-only] [--sysroot RUTA]

Crea /run/modo-monitor/ok y desarma modo-monitor-rollback.{timer,service}.
También retira las unidades persistentes generadas por arm-rollback.sh,
los originales guardados por install-experimental.sh y restaura la máscara
runtime de gh0st-wifi-rebind si la puso el instalador.
--disarm-only hace la limpieza SIN crear el archivo de confirmación; use esta
opción para retirar un watchdog viejo, nunca para marcar un experimento exitoso.
--sysroot solo se usa con MM_TEST_MODE=1 para validar en un directorio temporal.
EOF
}

while (($#)); do
    case $1 in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --disarm-only)
            DISARM_ONLY=1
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

mm_require_host
mm_require_root

STATE_DIR=$(mm_syspath /var/lib/modo-monitor)
SYSTEMD_DIR=$(mm_syspath /etc/systemd/system)
RUN_DIR=$(mm_syspath /run/modo-monitor)
OK_FILE="$RUN_DIR/ok"

if ((DISARM_ONLY == 0)); then
    if [[ $DRY_RUN == 1 ]]; then
        printf '[dry-run] crear %q con permisos 0600\n' "$OK_FILE"
    else
        install -d -m 0700 "$RUN_DIR"
        tmp="$OK_FILE.tmp.$$"
        printf 'confirmed=%s\nhost=%s\n' "$(date --iso-8601=seconds)" "$(hostname)" > "$tmp"
        chmod 0600 "$tmp"
        mv -T -- "$tmp" "$OK_FILE"
    fi
fi

# stop devuelve error si la unidad transitoria ya terminó; no impide la limpieza.
mm_system_run systemctl stop "$UNIT.timer" || true
mm_system_run systemctl stop "$UNIT.service" || true

for unit_file in "$SYSTEMD_DIR/$UNIT.timer" "$SYSTEMD_DIR/$UNIT.service"; do
    if [[ -f $unit_file ]]; then
        # No borrar una unidad ajena que casualmente reutilice el nombre.
        grep -q '^# Generado por arm-rollback.sh' "$unit_file" \
            || mm_die "La unidad no tiene la marca generada por este proyecto: $unit_file"
    fi
done

if [[ -f $SYSTEMD_DIR/$UNIT.timer ]]; then
    mm_system_run systemctl disable "$UNIT.timer" || true
fi
for path in "$SYSTEMD_DIR/$UNIT.timer" "$SYSTEMD_DIR/$UNIT.service"; do
    if [[ -f $path ]]; then
        mm_run rm -f -- "$path"
    fi
done
# Es inocuo también si solo existían unidades transitorias.
mm_system_run systemctl daemon-reload

mm_rebind_restore

# Marcador de restauración fallida: se conserva como evidencia con otro nombre
# para que no bloquee el siguiente armado del watchdog.
FAIL_MARK="$STATE_DIR/rollback-failed"
if [[ -e $FAIL_MARK ]]; then
    mm_run mv -T -- "$FAIL_MARK" "$FAIL_MARK.$(date +%Y%m%d-%H%M%S)"
    mm_warn "Marcador de fallo conservado como $FAIL_MARK.<fecha>."
fi

# Originales guardados por install-experimental.sh.
if ((DISARM_ONLY)); then
    if mm_originals_are_stale; then
        mm_originals_cleanup
    else
        mm_warn "Se conservan los originales en $(mm_originals_dir) para un futuro restore; elimínelos cuando el sistema vuelva a stock."
    fi
else
    # Experimento confirmado: los originales ya no hacen falta (el backup sigue).
    mm_originals_cleanup
fi

for path in "$STATE_DIR/rollback-watchdog.sh" "$STATE_DIR/watchdog.env"; do
    if [[ -e $path || -L $path || $DRY_RUN == 1 ]]; then
        mm_run rm -f -- "$path"
    fi
done
mm_system_run systemctl reset-failed "$UNIT.service" "$UNIT.timer" || true

if ((DISARM_ONLY)); then
    mm_log "Watchdog desarmado; NO se creó confirmación."
else
    mm_log "Confirmación creada y watchdog desarmado: $OK_FILE"
fi
