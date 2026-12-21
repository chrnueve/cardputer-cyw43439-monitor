#!/usr/bin/env bash
# Restaura firmware/módulos stock en una raíz montada (rescate offline por SD).
# Se ejecuta en el PC/WSL, NO en terrycard. Plantilla revisable: no formatea nada.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077

DRY_RUN=0
YES=0
DO_DEPMOD=0
FORCE_DIR=0
ROOT_MNT=""
BOOT_MNT=""
BACKUP=""
KVER=""

usage() {
    cat <<'EOF'
Uso: rescue-from-sd.sh --backup DIRECTORIO --root-mnt PUNTO_MONTAJE
                      [--boot-mnt PUNTO_MONTAJE] [--kernel VERSION]
                      [--depmod] [--dry-run] [--yes] [--force-dir]

Restaura en la raíz montada (por ejemplo /mnt/cardputer-root) el firmware,
los módulos brcm80211 y los modules.* de un backup verificado. Pensado para
cuando el CardputerZero no arranca o no tiene red: se apaga, se extrae la
microSD, se monta en Linux/WSL2 y se ejecuta esto desde el PC.

- Comprueba SHA256SUMS y la identidad terrycard del backup.
- Nunca toca config.txt, cmdline.txt, overlays, eth0 ni NetworkManager.
- --depmod regenera los módulos con depmod -b (opcional).
- --boot-mnt es opcional: verifica que la partición FAT32 de arranque está
  montada y muestra las copias de rescate disponibles.
- Sin --yes pide escribir RESCUE. --dry-run no escribe nada.
- Requiere privilegios para escribir en la raíz montada (sudo en el PC).
EOF
}

while (($#)); do
    case $1 in
        --backup)
            (($# >= 2)) || mm_die "--backup requiere una ruta."
            BACKUP=$2
            shift 2
            ;;
        --root-mnt)
            (($# >= 2)) || mm_die "--root-mnt requiere una ruta."
            ROOT_MNT=$2
            shift 2
            ;;
        --boot-mnt)
            (($# >= 2)) || mm_die "--boot-mnt requiere una ruta."
            BOOT_MNT=$2
            shift 2
            ;;
        --kernel)
            (($# >= 2)) || mm_die "--kernel requiere una versión."
            KVER=$2
            shift 2
            ;;
        --depmod)
            DO_DEPMOD=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --yes)
            YES=1
            shift
            ;;
        --force-dir)
            FORCE_DIR=1
            shift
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

[[ -n $BACKUP ]] || mm_die "Debe indicar --backup."
[[ -n $ROOT_MNT ]] || mm_die "Debe indicar --root-mnt (raíz de la tarjeta montada)."
ROOT_MNT=$(readlink -f "$ROOT_MNT") || mm_die "No se puede resolver --root-mnt."
[[ $ROOT_MNT != / ]] || mm_die "No se restaura sobre / del PC."
[[ -d $ROOT_MNT ]] || mm_die "No existe el punto de montaje: $ROOT_MNT"
if ((FORCE_DIR == 0)) && ! mountpoint -q "$ROOT_MNT"; then
    mm_die "$ROOT_MNT no es un punto de montaje; use --force-dir solo si es la raíz de la tarjeta."
fi
[[ -f $ROOT_MNT/etc/os-release || -d $ROOT_MNT/lib/modules ]] \
    || mm_die "$ROOT_MNT no parece una raíz Linux del CardputerZero."

SYSROOT=$ROOT_MNT
BACKUP=$(readlink -f "$BACKUP") || mm_die "No se puede resolver el backup."
# Copia del PC: puede no pertenecer a root; se exige igualmente el manifiesto.
mm_verify_backup "$BACKUP" 0

BACKUP_HOST=$(cat "$BACKUP/metadata/hostname")
if [[ ${MM_TEST_MODE:-0} == 1 ]]; then
    mm_warn "MM_TEST_MODE=1: se acepta el host del backup '$BACKUP_HOST' para la prueba local."
else
    [[ $BACKUP_HOST == terrycard ]] || mm_die "El backup pertenece a otro host: $BACKUP_HOST"
fi
KVER=${KVER:-$(mm_read_meta "$BACKUP/metadata/kernel-release")}
[[ -n $KVER ]] || mm_die "No se pudo determinar el kernel; use --kernel."
if [[ ! -d $ROOT_MNT/lib/modules/$KVER ]]; then
    mm_die "La raíz montada no tiene /lib/modules/$KVER; revise --kernel o el montaje."
fi

if [[ -n $BOOT_MNT ]]; then
    BOOT_MNT=$(readlink -f "$BOOT_MNT")
    [[ -d $BOOT_MNT ]] || mm_die "No existe --boot-mnt: $BOOT_MNT"
    printf 'Partición de arranque: %s (%s)\n' "$BOOT_MNT" "$(mm_fs_type "$BOOT_MNT")"
    if [[ -d $BOOT_MNT/modo-monitor-rescue ]]; then
        printf 'Copias de rescate disponibles en %s/modo-monitor-rescue:\n' "$BOOT_MNT"
        ls -1 "$BOOT_MNT/modo-monitor-rescue" || true
    else
        printf 'No hay copias de rescate en %s/modo-monitor-rescue.\n' "$BOOT_MNT"
    fi
fi

printf 'Backup:  %s\n' "$BACKUP"
printf 'Raíz:    %s\n' "$ROOT_MNT"
printf 'Kernel:  %s\n' "$KVER"
printf 'Se restaurarán firmware, módulos brcm80211 y modules.*; no se toca el arranque ni la red.\n'

if [[ $DRY_RUN == 0 && $YES == 0 ]]; then
    [[ -t 0 ]] || mm_die "Sin terminal interactiva; use --yes tras revisar."
    read -r -p "Escriba RESCUE para continuar: " answer
    [[ $answer == RESCUE ]] || mm_die "Rescate cancelado."
fi

mm_log "Restaurando en la raíz montada (los archivos actuales se sustituyen de forma atómica)."
mm_restore_tree "$BACKUP" firmware "$KVER"
mm_restore_tree "$BACKUP" modules "$KVER"
mm_restore_tree "$BACKUP" module-metadata "$KVER"

if [[ $DRY_RUN == 0 ]]; then
    mm_check_manifest "$BACKUP/restore-payload.sha256" "$ROOT_MNT" \
        || mm_die "El firmware/módulos restaurados no coinciden con el backup."
    mm_check_manifest "$BACKUP/restore-module-metadata.sha256" "$ROOT_MNT" \
        || mm_die "Los modules.* restaurados no coinciden con el backup."
fi
if ((DO_DEPMOD)); then
    mm_depmod "$KVER"
fi
mm_run sync

mm_log "Rescate completado. Expulse la tarjeta, vuelva a montarla en el equipo y arranque."
mm_log "Después compruebe: iw dev; ip -br addr; nmcli dev status"
