#!/usr/bin/env bash
# Crea una copia root-only del estado stock. No modifica firmware, red ni arranque.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077
shopt -s nullglob

# Directorio temporal de la copia de rescate: se retira si el script falla a
# mitad de escritura (la FAT32 de arranque tiene poco espacio).
RESCUE_TMP=""
cleanup_rescue_tmp() {
    if [[ -n $RESCUE_TMP && -e $RESCUE_TMP ]]; then
        rm -rf -- "$RESCUE_TMP" 2>/dev/null || true
    fi
}
trap cleanup_rescue_tmp EXIT

DRY_RUN=0
RESCUE_COPY=1
RESCUE_ONLY=0
DEST=""
RESCUE_ROOT=/boot/firmware/modo-monitor-rescue
BOOT_MOUNT=/boot/firmware

usage() {
    cat <<'EOF'
Uso: backup-stock.sh [--dest RUTA_NUEVA] [--dry-run]
                     [--rescue-copy | --no-rescue-copy] [--rescue-dir RUTA]
                     [--rescue-only BACKUP_EXISTENTE]

Destino por defecto: /home/christian/backup-modo-monitor/stock-AAAAMMDD-HHMMSS
El backup real debe ejecutarlo el usuario con sudo. Incluye perfiles de
NetworkManager que pueden contener PSK: el destino queda root:root 0700.
Nunca copie ese backup al repositorio git.

La copia de rescate (por defecto sí) se escribe en la partición FAT32 de
/boot/firmware, dentro de modo-monitor-rescue/<nombre-del-backup>/, con
comprobación de espacio. No toca config.txt, cmdline.txt ni overlays.
--rescue-only repite solo esa copia desde un backup ya verificado.

Validación local (sin dispositivo):
  MM_TEST_MODE=1 ./backup-stock.sh --sysroot /tmp/fixture --dest /tmp/fixture/backup --dry-run
EOF
}

while (($#)); do
    case $1 in
        --dest)
            (($# >= 2)) || mm_die "--dest requiere una ruta."
            DEST=$2
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --rescue-copy)
            RESCUE_COPY=1
            shift
            ;;
        --no-rescue-copy)
            RESCUE_COPY=0
            shift
            ;;
        --rescue-dir)
            (($# >= 2)) || mm_die "--rescue-dir requiere una ruta."
            RESCUE_ROOT=$2
            shift 2
            ;;
        --rescue-only)
            (($# >= 2)) || mm_die "--rescue-only requiere un backup existente."
            DEST=$2
            RESCUE_ONLY=1
            RESCUE_COPY=1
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
mm_require_root
KVER=$(uname -r)
# Rutas del sistema: en modo test quedan confinadas al fixture.
BOOT_MOUNT=$(mm_syspath "$BOOT_MOUNT")
RESCUE_ROOT=$(mm_syspath "$RESCUE_ROOT")

if [[ -z $DEST ]]; then
    DEST=$(mm_syspath "/home/christian/backup-modo-monitor/stock-$(date +%Y%m%d-%H%M%S)")
fi
[[ $DEST == /* ]] || mm_die "El destino debe ser una ruta absoluta."
[[ $DEST != / && $DEST != /home && $DEST != /home/christian ]] || mm_die "Destino demasiado amplio: $DEST"

# Los arrays guardan rutas físicas y su ruta lógica (relativa a la raíz del
# sistema). Los manifiestos usan solo la lógica: así se pueden verificar en el
# equipo, en un fixture local o en una tarjeta montada para rescate.
PAYLOAD_SOURCES=()
PAYLOAD_LOGICAL=()
MODULE_METADATA_SOURCES=()
MODULE_METADATA_LOGICAL=()
declare -A SEEN=()

copy_item() {
    local category=$1 source=$2 rel dest key logical
    [[ $source == /* ]] || mm_die "La fuente debe ser absoluta: $source"
    [[ -f $source || -L $source ]] || mm_die "Falta un archivo requerido: $source"
    key="$category|$source"
    [[ -z ${SEEN[$key]+x} ]] || return 0
    SEEN[$key]=1
    rel=${source#"$SYSROOT"}
    rel=${rel#/}
    [[ -n $rel && $rel != /* ]] || mm_die "Ruta interna no válida para $source"
    logical=$rel
    dest="$DEST/payload/$category/$rel"
    case $category in
        firmware|modules)
            PAYLOAD_SOURCES+=("$source")
            PAYLOAD_LOGICAL+=("$logical")
            ;;
        module-metadata)
            MODULE_METADATA_SOURCES+=("$source")
            MODULE_METADATA_LOGICAL+=("$logical")
            ;;
    esac
    if [[ $DRY_RUN == 1 ]]; then
        printf '[dry-run] copiar %q -> %q\n' "$source" "$dest"
        return 0
    fi
    install -d -m 0700 "$(dirname "$dest")"
    cp -a -- "$source" "$dest"
}

copy_tree() {
    local category=$1 root=$2 source
    [[ -d $root ]] || mm_die "Falta el directorio requerido: $root"
    while IFS= read -r -d '' source; do
        copy_item "$category" "$source"
    done < <(find "$root" \( -type f -o -type l \) -print0 | sort -z)
}

record_metadata() {
    local name=$1
    shift
    if [[ $DRY_RUN == 1 ]]; then
        printf '[dry-run] guardar salida de'
        mm_print_command "$@"
        return 0
    fi
    # Los metadatos son auxiliares: un comando ausente no invalida el backup.
    if ! "$@" > "$DEST/metadata/$name" 2> "$DEST/metadata/$name.err"; then
        mm_warn "No se pudo registrar $name; se guarda el error en metadata/$name.err."
        printf 'command failed: %s\n' "$*" > "$DEST/metadata/$name"
    else
        rm -f -- "$DEST/metadata/$name.err"
    fi
}

# --- copia de rescate en la partición FAT32 ---------------------------------
rescue_copy() {
    local backup=$1 tmp total=0 need source logical hash fs stale
    local -a files=() logicals=()
    local rescue_dir

    [[ -d $backup/payload ]] || mm_die "El backup no tiene payload: $backup"
    rescue_dir="$RESCUE_ROOT/$(basename "$backup")"

    if [[ $DRY_RUN == 0 && -e $rescue_dir ]]; then
        mm_die "Ya existe la copia de rescate: $rescue_dir (no se sobrescribe)."
    fi
    if [[ $DRY_RUN == 0 && $SYSROOT == "" ]]; then
        # stat -f resuelve automontajes; findmnt puede devolver autofs en
        # /boot/firmware aunque el FS real sea vfat.
        fs=$(mm_fs_type "$BOOT_MOUNT")
        mm_is_fat "$fs" \
            || mm_die "$BOOT_MOUNT no es FAT32 (tipo detectado: $fs); no se escribe la copia de rescate."
    fi

    while IFS= read -r -d '' source; do
        logical=${source#"$backup/payload/"}
        case $logical in
            firmware/*|modules/*|module-metadata/*) ;;
            *) continue ;;
        esac
        logical=${logical#*/}
        [[ -f $source || -L $source ]] || continue
        [[ ! -L $source || -e $source ]] || mm_die "Enlace roto en el payload: $source"
        files+=("$source")
        logicals+=("$logical")
        total=$((total + $(stat -Lc %s -- "$source")))
    done < <(find "$backup/payload" \( -type f -o -type l \) -print0 | sort -z)
    ((${#files[@]} > 0)) || mm_die "No hay archivos para la copia de rescate."
    need=$((total + 4 * 1024 * 1024))

    if [[ $DRY_RUN == 1 ]]; then
        printf '[dry-run] copia de rescate en %q (%s bytes de payload, %s con margen)\n' "$rescue_dir" "$total" "$need"
        printf '[dry-run] se comprobaría espacio libre y tipo FAT32 de %q\n' "$BOOT_MOUNT"
        printf '[dry-run] se escribirían files/, SHA256SUMS, SYMLINKS.tsv, restore.sh y RESTORE.txt\n'
        return 0
    fi

    mm_require_space "$BOOT_MOUNT" "$need"
    # Restos temporales de una ejecución interrumpida (solo los de este backup).
    for stale in "$RESCUE_ROOT/.$(basename "$backup").tmp."*; do
        [[ -d $stale ]] || continue
        mm_warn "Se retira un temporal incompleto de otra ejecución: $stale"
        rm -rf -- "$stale"
    done
    tmp="$RESCUE_ROOT/.$(basename "$backup").tmp.$$"
    RESCUE_TMP=$tmp
    install -d -m 0755 "$tmp/files"
    : > "$tmp/SHA256SUMS"
    : > "$tmp/SYMLINKS.tsv"
    local i
    for i in "${!files[@]}"; do
        source=${files[$i]}
        logical=${logicals[$i]}
        install -d -m 0755 "$tmp/files/$(dirname "$logical")"
        if [[ -L $source ]]; then
            printf '%s\t%s\n' "$logical" "$(readlink "$source")" >> "$tmp/SYMLINKS.tsv"
            cp -L -- "$source" "$tmp/files/$logical"
        else
            cp -a -- "$source" "$tmp/files/$logical"
        fi
        hash=$(sha256sum -- "$tmp/files/$logical" | awk '{print $1}')
        printf '%s  %s\n' "$hash" "$logical" >> "$tmp/SHA256SUMS"
    done
    (cd "$tmp/files" && sha256sum --quiet -c ../SHA256SUMS) \
        || mm_die "La copia de rescate no supera su propia verificación."
    install -m 0755 "$SCRIPT_DIR/rescue-from-boot.sh" "$tmp/restore.sh"
    cat > "$tmp/RESTORE.txt" <<'EOF'
Rescate modo-monitor CYW43439
=============================

Caso A: el sistema arranca (consola local o SSH por Ethernet) pero wlan0 no.
  1. Abra una consola como christian y entre en la partición de arranque:
       cd /boot/firmware/modo-monitor-rescue/<este-directorio>
  2. Revise el contenido y ejecute:
       sudo sh restore.sh --dry-run
       sudo sh restore.sh
  3. restore.sh verifica SHA256SUMS, copia firmware/módulos stock, ejecuta
     depmod y recarga brcmfmac. No toca config.txt, cmdline.txt ni eth0.
  4. Si wlan0 no vuelve, reinicie y compruebe de nuevo; si sigue igual, use
     el Caso B con la copia del PC.

Caso B: el sistema no arranca (kernel panic, boot loop) o no hay consola.
  1. Apague, extraiga la microSD del CardputerZero y póngala en un lector del PC.
  2. En Linux o WSL2 con acceso a la partición ext4, monte la raíz y ejecute
     rescue-from-sd.sh del repositorio (o copie a mano los archivos de
     files/ respetando las rutas).
  3. La partición FAT32 /boot/firmware es legible desde Windows; los archivos
     de files/ están ahí para inspección, pero la raíz ext4 necesita Linux.

Notas:
- files/<ruta> contiene el archivo stock que debe volver a /<ruta>.
- SYMLINKS.tsv lista los enlaces originales dereferenciados en la copia.
- Esta copia puede contener firmware propietario stock: no la publique.
EOF
    sync
    mv -T -- "$tmp" "$rescue_dir"
    RESCUE_TMP=""
    sync
    printf 'Copia de rescate verificada: %s\n' "$rescue_dir"
}

if ((RESCUE_ONLY)); then
    [[ $DRY_RUN == 0 ]] || mm_warn "--rescue-only con --dry-run: solo se muestra el plan."
    mm_verify_backup "$DEST" "$([[ $DRY_RUN == 1 ]] && echo 0 || echo 1)"
    rescue_copy "$DEST"
    exit 0
fi

if [[ $DRY_RUN == 0 ]]; then
    [[ ! -e $DEST && ! -L $DEST ]] || mm_die "El destino ya existe; no se sobrescribe: $DEST"
    parent=$(dirname "$DEST")
    while [[ ! -e $parent ]]; do parent=$(dirname "$parent"); done
    mm_require_space "$parent" $((64 * 1024 * 1024))
    install -d -m 0700 "$DEST"
    install -d -m 0700 "$DEST/metadata" "$DEST/payload"
else
    printf '[dry-run] se crearía %q con permisos 0700; no se escribe nada\n' "$DEST"
fi

# Firmware principal y todos sus alias 43439. cp -a conserva los symlinks.
for source in \
    "$(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.bin)" \
    "$(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.txt)" \
    "$(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.clm_blob)"; do
    [[ -f $source || -L $source ]] || continue
    copy_item firmware "$source"
done
for source in "$(mm_syspath /lib/firmware/brcm)"/*43439*; do
    [[ -f $source || -L $source ]] || continue
    copy_item firmware "$source"
done
((${#PAYLOAD_SOURCES[@]} > 0)) || mm_die "No se encontró firmware 43439 en el sistema."

MODROOT=$(mm_syspath "/lib/modules/$KVER")
BRCMROOT="$MODROOT/kernel/drivers/net/wireless/broadcom/brcm80211"
[[ -d $BRCMROOT ]] || mm_die "No existe el directorio de módulos brcm80211: $BRCMROOT"
# Directorios completos: cubre brcmfmac (cyw/wcc/bca) y brcmutil.
for dir in "$BRCMROOT/brcmfmac" "$BRCMROOT/brcmutil"; do
    [[ -d $dir ]] || continue
    while IFS= read -r -d '' source; do
        copy_item modules "$source"
    done < <(find "$dir" \( -type f -o -type l \) -name '*.ko*' -print0 | sort -z)
done
# Además, la ruta efectiva que el kernel carga ahora (puede ser updates/).
for name in brcmfmac brcmfmac_cyw brcmfmac_wcc brcmfmac_bca brcmutil; do
    source=$(modinfo -n "$name" 2>/dev/null || true)
    [[ -n $source && -f $source ]] || continue
    [[ $source == "$MODROOT"/* ]] || { mm_warn "$name carga desde fuera de $MODROOT: $source"; continue; }
    copy_item modules "$source"
done

for source in "$MODROOT"/modules.*; do
    [[ -f $source || -L $source ]] || continue
    copy_item module-metadata "$source"
done

# Solo se copian: restore-stock.sh nunca restaura automáticamente esta categoría.
for source in \
    "$(mm_syspath /boot/firmware/config.txt)" \
    "$(mm_syspath /boot/firmware/cmdline.txt)" \
    "$(mm_syspath "/boot/config-$KVER")"; do
    [[ -f $source || -L $source ]] || continue
    copy_item boot "$source"
done
if [[ -d $(mm_syspath /boot/firmware/overlays) ]]; then
    copy_tree boot "$(mm_syspath /boot/firmware/overlays)"
fi

# Unidad, regla udev y helper de gh0st-wifi; no se copia todo el firmware USB.
while IFS= read -r source; do
    case $source in
        /etc/systemd/system/*gh0st-wifi*|/usr/lib/systemd/system/*gh0st-wifi*|/lib/systemd/system/*gh0st-wifi*|\
        /etc/udev/rules.d/*gh0st-wifi*|/usr/lib/udev/rules.d/*gh0st-wifi*|\
        /usr/libexec/*gh0st-wifi*|/usr/sbin/*gh0st-wifi*|/usr/bin/*gh0st-wifi*)
            source=$(mm_syspath "$source")
            if [[ -f $source || -L $source ]]; then
                copy_item gh0st-wifi "$source"
            fi
            ;;
    esac
done < <(dpkg-query -L gh0st-wifi 2>/dev/null || true)

# Se copian todos los perfiles para no perder una conexión por un filtro
# incompleto. Pueden contener PSK: no se imprimen ni se restauran por defecto.
for source in "$(mm_syspath /etc/NetworkManager/system-connections)"/*; do
    [[ -f $source || -L $source ]] || continue
    copy_item networkmanager "$source"
done

record_metadata hostname hostname
record_metadata kernel-release uname -r
record_metadata architecture uname -m
record_metadata packages.tsv dpkg-query -W '-f=${binary:Package}\t${Version}\n'
record_metadata gh0st-wifi-files.txt dpkg-query -L gh0st-wifi
record_metadata network-ip-addr.txt ip -br addr
record_metadata network-routes.txt ip route
record_metadata network-nm-devices.txt nmcli dev status
# Sin --show-secrets: solo nombre, UUID, tipo y dispositivo.
record_metadata network-nm-connections.txt nmcli -f NAME,UUID,TYPE,DEVICE con show
record_metadata filesystems.txt findmnt -no TARGET,FSTYPE,SIZE,AVAIL
record_metadata modules-loaded.txt lsmod

((${#PAYLOAD_SOURCES[@]} > 0)) || mm_die "No se seleccionó firmware/módulos para restaurar."
((${#MODULE_METADATA_SOURCES[@]} > 0)) || mm_die "No se seleccionaron metadatos modules.*."

if [[ $DRY_RUN == 1 ]]; then
    printf '[dry-run] se generarían SYMLINKS.tsv, restore-*.sha256, SHA256SUMS y la copia de rescate\n'
    printf '[dry-run] backup no creado. Los perfiles NetworkManager pueden contener PSK.\n'
    exit 0
fi
cat > "$DEST/metadata/backup-complete" <<EOF
schema=$MM_SCHEMA
created=$(date --iso-8601=seconds)
hostname=$(hostname)
kernel=$KVER
payload_count=${#PAYLOAD_SOURCES[@]}
module_metadata_count=${#MODULE_METADATA_SOURCES[@]}
networkmanager_profiles_included=yes
EOF

: > "$DEST/SYMLINKS.tsv"
while IFS= read -r -d '' source; do
    printf '%s\t%s\n' "${source#"$DEST"/}" "$(readlink "$source")" >> "$DEST/SYMLINKS.tsv"
done < <(find "$DEST/payload" -type l -print0 | sort -z)

: > "$DEST/restore-payload.sha256"
for i in "${!PAYLOAD_SOURCES[@]}"; do
    hash=$(sha256sum -- "${PAYLOAD_SOURCES[$i]}" | awk '{print $1}')
    printf '%s  %s\n' "$hash" "${PAYLOAD_LOGICAL[$i]}" >> "$DEST/restore-payload.sha256"
done
: > "$DEST/restore-module-metadata.sha256"
for i in "${!MODULE_METADATA_SOURCES[@]}"; do
    hash=$(sha256sum -- "${MODULE_METADATA_SOURCES[$i]}" | awk '{print $1}')
    printf '%s  %s\n' "$hash" "${MODULE_METADATA_LOGICAL[$i]}" >> "$DEST/restore-module-metadata.sha256"
done

(
    cd "$DEST"
    find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
    sha256sum --quiet -c SHA256SUMS
)

printf 'Backup verificado: %s\n' "$DEST"
printf 'AVISO: contiene perfiles NetworkManager con posibles PSK; root:root 0700. No copiar al repo.\n'
printf 'Las categorías boot, gh0st-wifi y networkmanager son copias de referencia y no se restauran automáticamente.\n'

if ((RESCUE_COPY)); then
    rescue_copy "$DEST"
    if [[ $DRY_RUN == 0 ]]; then
        # La copia de rescate se hace después de verificar el backup; se anota
        # y se regenera el manifiesto para que el backup siga siendo verificable.
        printf 'rescue_dir=%s\ncreated=%s\n' \
            "$RESCUE_ROOT/$(basename "$DEST")" "$(date --iso-8601=seconds)" \
            > "$DEST/metadata/rescue-copy.txt"
        (
            cd "$DEST"
            find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
            sha256sum --quiet -c SHA256SUMS
        )
    fi
fi
