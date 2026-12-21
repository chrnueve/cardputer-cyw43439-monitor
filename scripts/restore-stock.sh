#!/usr/bin/env bash
# Restaura firmware/módulos stock desde un backup verificado y recarga wlan0.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077

DRY_RUN=0
YES=0
FROM_WATCHDOG=0
NO_RELOAD=0
ALLOW_NO_ETH0=0
BACKUP=""

usage() {
    cat <<'EOF'
Uso: restore-stock.sh --backup DIRECTORIO [--dry-run] [--yes] [--from-watchdog]
                      [--no-reload] [--allow-no-eth0] [--sysroot RUTA]

Restaura únicamente firmware, módulos brcm80211 (brcmfmac*/brcmutil) y
modules.*; ejecuta depmod, recarga brcmfmac y devuelve wlan0 a managed.
Los módulos brcm que no estén en el backup se apartan a
/var/lib/modo-monitor/quarantine (no se borran) y se verifica que el módulo
efectivo sea el stock.
También retira la máscara runtime de gh0st-wifi-rebind si este proyecto la puso.
No restaura config.txt, perfiles NetworkManager ni unidades gh0st-wifi; no toca
eth0 ni NetworkManager global.
--from-watchdog equivale a --yes y está reservado para el servicio transitorio.
--no-reload omite la recarga (útil para un rescate offline con --sysroot).
--allow-no-eth0 continúa aunque eth0 no tenga 192.168.222.10/16.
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
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --yes)
            YES=1
            shift
            ;;
        --from-watchdog)
            FROM_WATCHDOG=1
            YES=1
            shift
            ;;
        --no-reload)
            NO_RELOAD=1
            shift
            ;;
        --allow-no-eth0)
            ALLOW_NO_ETH0=1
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

[[ -n $BACKUP ]] || mm_die "Debe indicar --backup; no se elige un backup implícito."
mm_require_host
mm_require_root
mm_check_rescue_link "$ALLOW_NO_ETH0"
BACKUP=$(readlink -f "$BACKUP") || mm_die "No se puede resolver el backup: $BACKUP"
KVER=$(uname -r)
mm_verify_backup "$BACKUP"

BACKUP_HOST=$(mm_read_meta "$BACKUP/metadata/hostname")
BACKUP_KVER=$(mm_read_meta "$BACKUP/metadata/kernel-release")
mm_check_backup_identity "$BACKUP_HOST" "$BACKUP_KVER" "$KVER"

if [[ $DRY_RUN == 0 && $YES == 0 ]]; then
    [[ -t 0 ]] || mm_die "Ejecución no interactiva sin --yes; revise y confirme explícitamente."
    printf 'Se restaurarán firmware/módulos desde %s y se recargará wlan0.\n' "$BACKUP" >&2
    printf 'eth0, config.txt, perfiles NM y unidades gh0st-wifi NO se restaurarán.\n' >&2
    read -r -p "Escriba RESTORE para continuar: " answer
    [[ $answer == RESTORE ]] || mm_die "Restauración cancelada."
fi

mm_log "Verificación del backup correcta; restaurando firmware y módulos."
mm_restore_tree "$BACKUP" firmware "$KVER"
mm_restore_tree "$BACKUP" modules "$KVER"
mm_restore_tree "$BACKUP" module-metadata "$KVER"

# Un .ko extra con el mismo nombre de módulo puede cargarse en vez del stock
# restaurado: se aparta a cuarentena antes de recalcular dependencias.
mm_quarantine_module_leftovers "$BACKUP" "$KVER"

if [[ $DRY_RUN == 0 ]]; then
    # Verificar antes de depmod: éste regenera varios modules.* y cambia sus hashes.
    mm_check_manifest "$BACKUP/restore-payload.sha256" "${SYSROOT:-/}" \
        || mm_die "El firmware/módulos restaurados no coinciden con el backup."
    mm_check_manifest "$BACKUP/restore-module-metadata.sha256" "${SYSROOT:-/}" \
        || mm_die "Los modules.* restaurados no coinciden con el backup."
else
    printf '[dry-run] se verificarían los hashes de los destinos antes de depmod\n'
fi
mm_depmod "$KVER"
# Detecta que el módulo efectivo sea un resto no stock (p. ej. en updates/).
if [[ $DRY_RUN == 0 ]]; then
    mm_verify_effective_modules "$BACKUP"
fi
mm_run sync

if ((NO_RELOAD == 0)); then
    if ! mm_reload_brcmfmac; then
        mm_warn "Los archivos se restauraron, pero la recarga de brcmfmac/wlan0 necesita intervención."
        mm_warn "Se deja gh0st-wifi-rebind enmascarado (runtime) hasta reiniciar o resolverlo a mano."
        exit 1
    fi
    mm_rebind_restore
else
    printf '[info] --no-reload: no se recarga el driver ni se restaura gh0st-wifi-rebind.\n'
    printf '[info] el módulo cargado en memoria sigue siendo el anterior hasta recargar o reiniciar.\n'
fi
if [[ $DRY_RUN == 0 ]]; then
    # Después de depmod solo se exige que firmware/módulos conserven el hash stock.
    mm_check_manifest "$BACKUP/restore-payload.sha256" "${SYSROOT:-/}" \
        || mm_die "El firmware/módulo en disco no es stock tras depmod; no se da la restauración por buena."
    if mm_originals_are_stale; then
        mm_log "Los originales guardados por una instalación anterior coinciden con el sistema; se retiran."
        mm_originals_cleanup
    fi
    if ((NO_RELOAD)); then
        mm_log "Restauración stock completada en disco (driver sin recargar por --no-reload)."
    else
        mm_log "Restauración stock completada; wlan0 quedó solicitada en modo managed."
    fi
else
    printf '[dry-run] restauración no ejecutada; wlan0 no se ha tocado.\n'
fi
