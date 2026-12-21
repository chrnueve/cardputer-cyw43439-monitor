#!/usr/bin/env bash
# Funciones comunes para los scripts de modo-monitor. No ejecutar directamente.
# Requiere Bash; los llamadores definen DRY_RUN antes de usar las funciones.
#
# Modo de validación local (NUNCA en terrycard):
#   MM_TEST_MODE=1 SYSROOT=/tmp/fixture ./script.sh ...
# En ese modo se omite la identidad del equipo y todas las rutas absolutas se
# prefijan con SYSROOT. Los comandos de sistema (systemctl, modprobe, nmcli)
# solo se imprimen. Sin SYSROOT no se acepta MM_TEST_MODE.
set -euo pipefail

# Esquema del backup: 2 = manifiestos con rutas relativas a la raíz del sistema.
MM_SCHEMA=2
MM_TEST_MODE=${MM_TEST_MODE:-0}
SYSROOT=${SYSROOT:-}
MM_STATE_DIR=/var/lib/modo-monitor
MM_REBIND_UNIT=gh0st-wifi-rebind.service

mm_log() {
    printf '[modo-monitor] %s\n' "$*" >&2
}

mm_warn() {
    printf '[modo-monitor] AVISO: %s\n' "$*" >&2
}

mm_die() {
    printf '[modo-monitor] ERROR: %s\n' "$*" >&2
    exit 1
}

mm_is_test() { [[ $MM_TEST_MODE == 1 ]]; }
mm_is_dry() { [[ ${DRY_RUN:-0} == 1 ]]; }

mm_print_command() {
    printf ' %q' "$@"
    printf '\n'
}

# Ejecuta un comando que cambia el sistema, o solo lo imprime en dry-run.
mm_run() {
    if mm_is_dry; then
        printf '[dry-run]'
        mm_print_command "$@"
        return 0
    fi
    "$@"
}

# Igual que mm_run, pero en modo test nunca toca el sistema real.
mm_system_run() {
    if mm_is_test; then
        printf '[test]'
        mm_print_command "$@"
        return 0
    fi
    mm_run "$@"
}

# Prefija una ruta absoluta del sistema con SYSROOT (vacío en el equipo real).
mm_syspath() {
    local path=$1
    [[ $path == /* ]] || mm_die "Se esperaba una ruta absoluta: $path"
    printf '%s%s' "$SYSROOT" "$path"
}

mm_state_dir() { mm_syspath "$MM_STATE_DIR"; }

mm_sha256_file() {
    # Nunca falla: una ruta ausente devuelve cadena vacía.
    sha256sum -- "$1" 2>/dev/null | awk '{print $1}' || true
}

# Lee un archivo de metadatos de una línea sin el CR final (un backup que pasó
# por Windows puede tener CRLF).
mm_read_meta() {
    local file=$1 value
    value=$(cat -- "$file" 2>/dev/null || true)
    printf '%s' "${value%$'\r'}"
}

# Convierte una ruta absoluta del sistema en su ruta lógica (sin SYSROOT ni /).
mm_logical_rel() {
    local path=$1
    path=${path#"$SYSROOT"}
    path=${path#/}
    printf '%s' "$path"
}

# Verifica un manifiesto sha256sum dentro de ROOT (por defecto /). Tolera CRLF:
# los manifiestos generados en el equipo llevan LF, pero una copia que pasó por
# Windows puede llevar CR y entonces sha256sum no encuentra los archivos.
mm_check_manifest() {
    local manifest=$1 root=${2:-/}
    [[ -f $manifest ]] || mm_die "No existe el manifiesto: $manifest"
    (
        cd "$root" || exit 1
        if grep -q $'\r' "$manifest"; then
            tr -d '\r' < "$manifest" | sha256sum --quiet -c -
        else
            sha256sum --quiet -c "$manifest"
        fi
    )
}

mm_require_host() {
    local host arch
    if mm_is_test; then
        [[ -n $SYSROOT ]] || mm_die "MM_TEST_MODE=1 exige SYSROOT (--sysroot) para no tocar el sistema real."
        mm_warn "MM_TEST_MODE=1: se omite la identidad del equipo (validación local, nunca en terrycard)."
        return 0
    fi
    host=$(hostname)
    arch=$(uname -m)
    [[ $host == terrycard ]] || mm_die "Host inesperado: '$host' (se esperaba terrycard)."
    [[ $arch == aarch64 ]] || mm_die "Arquitectura inesperada: '$arch' (se esperaba aarch64)."
}

mm_require_root() {
    if mm_is_dry; then
        return 0
    fi
    if mm_is_test; then
        # Las escrituras quedan confinadas a SYSROOT.
        return 0
    fi
    (( EUID == 0 )) || mm_die "Debe ejecutarlo el usuario con sudo; no se solicita contraseña dentro del script."
}

# Comprueba que la vía de rescate Ethernet siga siendo utilizable. Si wlan0 es
# la única conexión, descargar su driver cortaría la sesión SSH.
mm_check_rescue_link() {
    local allow=${1:-0} state addr
    if mm_is_test; then
        printf '[test] se omite la comprobación de eth0\n'
        return 0
    fi
    state=$(cat /sys/class/net/eth0/operstate 2>/dev/null || echo ausente)
    addr=$(ip -4 -o addr show dev eth0 2>/dev/null || true)
    if [[ $state == up && $addr == *192.168.222.10/16* ]]; then
        return 0
    fi
    if mm_is_dry; then
        mm_warn "eth0 no muestra 192.168.222.10/16 (dry-run: solo aviso)."
        return 0
    fi
    if (( allow )); then
        mm_warn "eth0 no parece la vía de rescate esperada; se continúa por --allow-no-eth0."
        return 0
    fi
    mm_die "eth0 no tiene 192.168.222.10/16. Si wlan0 es la única vía, se perderá la sesión; use --allow-no-eth0 solo con acceso físico."
}

# Espacio libre mínimo (en bytes) en el sistema de archivos que contiene RUTA.
mm_require_space() {
    local path=$1 need=$2 avail
    [[ -e $path ]] || mm_die "No existe la ruta para comprobar espacio: $path"
    if mm_is_dry; then
        printf '[dry-run] se exigirían %s bytes libres en %q\n' "$need" "$path"
        return 0
    fi
    avail=$(df -Pk -- "$path" | awk 'NR==2 {print $4 * 1024}')
    [[ $avail =~ ^[0-9]+$ ]] || mm_die "No se pudo leer el espacio libre de $path"
    (( avail >= need )) || mm_die "Espacio insuficiente en $path: ${avail} bytes libres, hacen falta ${need}."
}

mm_is_fat() {
    case $1 in
        vfat|msdos|fat|fat32) return 0 ;;
        *) return 1 ;;
    esac
}

# Tipo de sistema de archivos de RUTA. Se pregunta primero a stat -f, que
# informa del FS realmente montado; findmnt puede responder 'autofs' en un
# punto automontado (systemd) aunque el FS real sea vfat, así que solo es el
# respaldo. Si la respuesta es autofs se fuerza un acceso al directorio
# (ls) para que el automontaje se resuelva y se vuelve a preguntar.
mm_fs_type() {
    local path=$1 fstype
    fstype=$(stat -f -c %T -- "$path" 2>/dev/null || true)
    if [[ -z $fstype || $fstype == autofs ]]; then
        ls -A -- "$path" >/dev/null 2>&1 || true
        fstype=$(stat -f -c %T -- "$path" 2>/dev/null || true)
    fi
    if [[ -z $fstype || $fstype == autofs ]]; then
        fstype=$(findmnt -no FSTYPE --target "$path" 2>/dev/null || true)
    fi
    printf '%s\n' "${fstype:-desconocido}"
}

# --- estado de originales guardados por install-experimental --------------
mm_originals_dir() { printf '%s/originals\n' "$(mm_state_dir)"; }
mm_originals_manifest() { printf '%s/originals.sha256\n' "$(mm_state_dir)"; }

# Carga originals.sha256 en el array asociativo cuyo nombre se pasa.
mm_load_originals() {
    local -n map=$1
    local manifest hash rel
    map=()
    manifest=$(mm_originals_manifest)
    [[ -f $manifest ]] || return 0
    while read -r hash rel; do
        rel=${rel%$'\r'}
        [[ -n $rel ]] || continue
        map[$rel]=$hash
    done < "$manifest"
}

# Un estado de originales es basura cuando todos los originales guardados
# coinciden con los archivos actuales: no hay ninguna instalación activa.
mm_originals_are_stale() {
    local dir manifest hash rel any=0 files
    dir=$(mm_originals_dir)
    manifest=$(mm_originals_manifest)
    [[ -d $dir && -f $manifest ]] || return 1
    while read -r hash rel; do
        rel=${rel%$'\r'}
        [[ -n $rel ]] || continue
        any=$((any + 1))
        [[ -e "$dir/$rel" || -L "$dir/$rel" ]] || return 1
        [[ $(mm_sha256_file "$(mm_syspath "/$rel")") == "$hash" ]] || return 1
    done < "$manifest"
    (( any )) || return 1
    files=$(find "$dir" \( -type f -o -type l \) | wc -l)
    (( files == any ))
}

mm_originals_cleanup() {
    local dir manifest
    dir=$(mm_originals_dir)
    manifest=$(mm_originals_manifest)
    if [[ -e $dir || -L $dir ]]; then mm_run rm -rf -- "$dir"; fi
    if [[ -e $manifest || -L $manifest ]]; then mm_run rm -f -- "$manifest"; fi
    return 0
}

# Reescribe el manifiesto desde el contenido real del directorio (idempotente;
# evita entradas duplicadas tras varios intentos).
mm_regenerate_originals_manifest() {
    local dir manifest
    dir=$(mm_originals_dir)
    manifest=$(mm_originals_manifest)
    install -d -m 0700 "$(dirname "$manifest")"
    if [[ -d $dir ]]; then
        ( cd "$dir" && find . \( -type f -o -type l \) -print0 | sort -z \
            | xargs -0 -r sha256sum | sed 's|^\([0-9a-f]*\)  \./|\1  |' ) > "$manifest"
    else
        : > "$manifest"
    fi
    chmod 0600 "$manifest"
}

mm_check_backup_identity() {
    local backup_host=$1 backup_kver=$2 current_kver=$3
    backup_host=${backup_host%$'\r'}
    backup_kver=${backup_kver%$'\r'}
    current_kver=${current_kver%$'\r'}
    [[ $backup_kver == "$current_kver" ]] \
        || mm_die "Kernel distinto: backup=$backup_kver actual=$current_kver"
    if mm_is_test; then
        [[ $backup_host == "$(hostname)" || $backup_host == terrycard ]] \
            || mm_die "El backup pertenece a otro host: $backup_host"
        mm_warn "MM_TEST_MODE=1: no se exige que el host local sea terrycard."
        return 0
    fi
    [[ $backup_host == terrycard ]] || mm_die "El backup pertenece a otro host: $backup_host"
}

mm_check_backup_dir() {
    local backup=$1 strict=${2:-1} owner mode
    [[ -d $backup ]] || mm_die "No existe el backup: $backup"
    owner=$(stat -c '%u' "$backup")
    mode=$(stat -c '%a' "$backup")
    if (( strict )); then
        [[ $owner == 0 ]] || mm_die "El backup debe pertenecer a root para usarlo en una restauración privilegiada."
        (( (8#$mode & 8#022) == 0 )) || mm_die "El directorio del backup no debe tener permisos de escritura para grupo/otros."
    else
        [[ $owner == 0 ]] || mm_warn "Backup de $owner, no root: se acepta solo para rescate offline (strict=0)."
        (( (8#$mode & 8#022) == 0 )) || mm_warn "El directorio del backup permite escritura a grupo/otros; revíselo."
    fi
}

mm_verify_backup() {
    local backup=$1 strict=${2:-1} rel expected actual
    mm_check_backup_dir "$backup" "$strict"
    local required=(
        SHA256SUMS SYMLINKS.tsv
        restore-payload.sha256 restore-module-metadata.sha256
        metadata/backup-complete metadata/hostname metadata/kernel-release
    )
    for rel in "${required[@]}"; do
        [[ -f "$backup/$rel" ]] || mm_die "Backup incompleto: falta $rel"
    done
    tr -d '\r' < "$backup/metadata/backup-complete" | grep -qx "schema=$MM_SCHEMA" \
        || mm_die "Esquema de backup no soportado (se esperaba schema=$MM_SCHEMA)."

    # --quiet evita volcar nombres de perfiles que puedan estar en el manifiesto.
    mm_check_manifest "$backup/SHA256SUMS" "$backup" \
        || mm_die "La verificación SHA-256 del backup ha fallado."

    # sha256sum no cubre el texto de los enlaces: se verifica por separado.
    while IFS=$'\t' read -r rel expected; do
        rel=${rel%$'\r'}
        expected=${expected%$'\r'}
        [[ -n $rel ]] || continue
        [[ $rel != /* ]] || mm_die "Ruta absoluta no válida en SYMLINKS.tsv: $rel"
        [[ "/$rel/" != *'/../'* ]] || mm_die "Ruta con '..' no válida en SYMLINKS.tsv: $rel"
        [[ -L "$backup/$rel" ]] || mm_die "Falta el enlace del backup: $rel"
        actual=$(readlink "$backup/$rel")
        [[ $actual == "$expected" ]] || mm_die "El enlace del backup no coincide con su manifiesto: $rel"
    done < "$backup/SYMLINKS.tsv"
}

# Busca el hash de PATH en un archivo sha256sum sin morir si no está. Tolera
# CRLF (archivo generado o copiado desde Windows), el prefijo './' y el modo
# binario '*'. Prefiere la ruta exacta y, si no aparece, acepta el nombre base
# solo cuando hay una única coincidencia (dos firmwares homónimos con hashes
# distintos no se eligen al azar).
mm_hash_lookup() {
    local file=$1 path=$2 base
    [[ -f $file ]] || return 0
    base=$(basename -- "$path")
    awk -v p="$path" -v b="$base" '
        {
            sub(/\r$/, "")
            if ($0 ~ /^[[:space:]]*$/ || $0 ~ /^#/) next
            h=tolower($1)
            $1=""
            sub(/^ +/, ""); sub(/^\*/, ""); sub(/^\.\//, "")
            if ($0 == p) { exact=h; exit }
            if ($0 == b) { if (fb == "") fb=h; else if (fb != h) dup=1 }
        }
        END {
            if (exact != "") print exact
            else if (fb != "" && !dup) print fb
        }
    ' "$file" | head -n1
}

mm_hash_from_file() {
    local file=$1 path=$2 hash
    [[ -f $file ]] || mm_die "No existe el archivo de hashes: $file"
    hash=$(mm_hash_lookup "$file" "$path")
    [[ -n $hash ]] || mm_die "No hay un hash único para $path en $file"
    printf '%s\n' "$hash"
}

mm_atomic_restore() {
    local source=$1 target=$2 target_dir base tmp
    target_dir=$(dirname "$target")
    base=$(basename "$target")
    if mm_is_dry; then
        printf '[dry-run] restaurar %q -> %q\n' "$source" "$target"
        return 0
    fi
    [[ ! -d $target || -L $target ]] || mm_die "El destino es un directorio; no se restaura sobre él: $target"
    [[ -d $target_dir ]] || install -d -m 0755 "$target_dir"
    tmp="$target_dir/.${base}.modo-monitor-restore.$$"
    [[ ! -e $tmp && ! -L $tmp ]] || mm_die "Ya existe la ruta temporal: $tmp"
    cp -a -- "$source" "$tmp"
    mv -T -- "$tmp" "$target"
    # Invariante: lo restaurado es exactamente lo guardado, no solo "mv sin error".
    if [[ -L $source ]]; then
        [[ $(readlink -- "$target") == "$(readlink -- "$source")" ]] \
            || mm_die "El enlace restaurado no coincide con el backup: $target"
    else
        [[ $(mm_sha256_file "$target") == "$(mm_sha256_file "$source")" ]] \
            || mm_die "El archivo restaurado no coincide con el backup: $target"
    fi
}

mm_restore_tree() {
    local backup=$1 category=$2 kver=$3
    local root="$backup/payload/$category" stored rel target norm
    [[ -d $root ]] || mm_die "Falta la categoría '$category' en el backup."
    while IFS= read -r -d '' stored; do
        rel=${stored#"$root"/}
        [[ $rel != "$stored" && -n $rel ]] || mm_die "Ruta interna no válida: $stored"
        [[ "/$rel/" != *'/../'* ]] || mm_die "Ruta con '..' no válida: $rel"
        # En Debian /lib es un enlace a usr/lib: se aceptan ambas formas.
        norm=${rel#usr/}
        case $category in
            firmware)
                [[ $norm == lib/firmware/* ]] || mm_die "Ruta de firmware fuera de alcance: $rel"
                ;;
            modules)
                [[ $norm == "lib/modules/$kver/kernel/drivers/net/wireless/broadcom/brcm80211/"* ]] \
                    || mm_die "Ruta de módulo fuera de alcance: $rel"
                ;;
            module-metadata)
                [[ $norm == "lib/modules/$kver/modules."* ]] || mm_die "Ruta de metadatos fuera de alcance: $rel"
                ;;
            *)
                mm_die "Categoría de restauración no permitida: $category"
                ;;
        esac
        target=$(mm_syspath "/$rel")
        mm_atomic_restore "$stored" "$target"
    done < <(find "$root" \( -type f -o -type l \) -print0 | sort -z)
}

# Candidatos de módulo cuyo nombre base (sin extensión ni compresión) es
# MODNAME, aceptando '-' o '_' (el kernel usa ambas formas). Salida NUL.
mm_find_module_candidates() {
    local modroot=$1 modname=$2 file base stem
    [[ -d $modroot ]] || return 0
    while IFS= read -r -d '' file; do
        base=$(basename -- "$file")
        case $base in
            *.ko) stem=${base%.ko} ;;
            *.ko.*) stem=${base%.ko.*} ;;
            *) continue ;;
        esac
        [[ ${stem//-/_} == "$modname" ]] && printf '%s\0' "$file"
    done < <(find "$modroot" -type f \
        \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.gz' -o -name '*.ko.zst' \) -print0 | sort -z)
}

# Mueve a cuarentena (no borra) los archivos de la pila brcm que no estén en el
# backup y que puedan hacer sombra a un módulo suyo (mismo nombre de módulo con
# otra extensión o en otra ruta). Los archivos con nombre ajeno solo se avisan:
# no se mueven cosas que no puedan cargarse en lugar del stock.
# Retira además temporales de instalaciones interrumpidas.
mm_quarantine_module_leftovers() {
    local backup=$1 kver=$2
    local modroot qdir file rel base stem
    local -A known=() stems=()
    modroot=$(mm_syspath "/lib/modules/$kver")
    [[ -d $modroot ]] || return 0
    if [[ -d "$backup/payload/modules" ]]; then
        while IFS= read -r rel; do
            known[$rel]=1
            base=$(basename -- "$rel")
            case $base in
                *.ko) stem=${base%.ko} ;;
                *.ko.*) stem=${base%.ko.*} ;;
                *) continue ;;
            esac
            stems[${stem//-/_}]=1
        done < <(cd "$backup/payload/modules" && find . \( -type f -o -type l \) -printf '%P\n')
    fi
    qdir="$(mm_state_dir)/quarantine/$(date +%Y%m%d-%H%M%S)"
    while IFS= read -r -d '' file; do
        rel="lib/modules/$kver/${file#"$modroot"/}"
        base=$(basename -- "$file")
        if [[ $base == .*modo-monitor* ]]; then
            if mm_is_dry; then
                printf '[dry-run] retirar temporal %s\n' "$file"
            else
                rm -f -- "$file"
                mm_warn "Temporal de una instalación interrumpida retirado: /$rel"
            fi
            continue
        fi
        [[ -z ${known[$rel]:-} ]] || continue
        case $base in
            *.ko) stem=${base%.ko} ;;
            *.ko.*) stem=${base%.ko.*} ;;
            *) stem=$base ;;
        esac
        if [[ -z ${stems[${stem//-/_}]:-} ]]; then
            mm_warn "Archivo brcm fuera del backup (no se mueve): /$rel"
            continue
        fi
        if mm_is_dry; then
            printf '[dry-run] cuarentena: /%s -> %s/%s\n' "$rel" "$qdir" "$rel"
            continue
        fi
        install -d -m 0700 "$(dirname "$qdir/$rel")"
        mv -T -- "$file" "$qdir/$rel"
        mm_warn "Módulo que hacía sombra al stock movido a cuarentena: /$rel"
    done < <(find "$modroot" \( -type f -o -type l \) \
        \( -name 'brcmfmac*' -o -name 'brcmutil*' -o -name '.*modo-monitor*' \) -print0 | sort -z)
}

# Tras depmod, cada módulo brcm debe resolverse a un archivo del backup con su
# hash stock: detecta restos en updates/ u otra copia con más prioridad.
mm_verify_effective_modules() {
    local backup=$1 name resolved rel expected actual sysroot_real
    [[ -f "$backup/restore-payload.sha256" ]] || return 0
    for name in brcmfmac brcmfmac_cyw brcmfmac_wcc brcmfmac_bca brcmutil; do
        resolved=$(modinfo -b "${SYSROOT:-/}" -n "$name" 2>/dev/null || true)
        [[ -n $resolved ]] || continue
        resolved=$(readlink -f -- "$resolved")
        if [[ -n $SYSROOT ]]; then
            sysroot_real=$(readlink -f -- "$SYSROOT")
            [[ $resolved == "$sysroot_real"/* ]] || mm_die "El módulo $name se resuelve fuera del SYSROOT: $resolved"
            rel=${resolved#"$sysroot_real"}
        else
            rel=$resolved
        fi
        rel=${rel#/}
        rel=${rel#usr/} # /lib -> /usr/lib en Debian
        expected=$(mm_hash_lookup "$backup/restore-payload.sha256" "$rel")
        [[ -n $expected ]] \
            || mm_die "El módulo efectivo $name ($rel) no está en el backup; hay un resto no stock."
        actual=$(mm_sha256_file "$resolved")
        [[ $actual == "$expected" ]] \
            || mm_die "El módulo efectivo $name no es stock tras restaurar: $resolved"
        printf '[modo-monitor] módulo efectivo %s: %s (stock)\n' "$name" "$rel"
    done
}

mm_install_artifact() {
    local source=$1 target=$2 expected=$3 mode=${4:-0644} target_dir base tmp actual
    target_dir=$(dirname "$target")
    base=$(basename "$target")
    if mm_is_dry; then
        printf '[dry-run] instalar artefacto %q -> %q (sha256 %s, modo %s)\n' "$source" "$target" "$expected" "$mode"
        return 0
    fi
    [[ -d $target_dir ]] || mm_die "No existe el directorio de destino: $target_dir"
    tmp="$target_dir/.${base}.modo-monitor-install.$$"
    [[ ! -e $tmp && ! -L $tmp ]] || mm_die "Ya existe la ruta temporal: $tmp"
    install -o root -g root -m "$mode" -- "$source" "$tmp"
    actual=$(sha256sum "$tmp" | awk '{print $1}')
    [[ ${actual,,} == "${expected,,}" ]] || mm_die "El hash del artefacto copiado no coincide: $target"
    mv -T -- "$tmp" "$target"
    [[ $(mm_sha256_file "$target") == "${expected,,}" ]] \
        || mm_die "El artefacto instalado no coincide con el hash esperado: $target"
}

# Hash del contenido útil de un módulo, descomprimiendo .xz si hace falta.
mm_module_payload_hash() {
    local path=$1
    case $path in
        *.xz) xz -dc -- "$path" | sha256sum | awk '{print $1}' ;;
        *.ko) sha256sum -- "$path" | awk '{print $1}' ;;
        *) mm_die "Formato de módulo no soportado (use .ko o .ko.xz): $path" ;;
    esac
}

mm_depmod() {
    local kver=$1
    mm_run depmod -b "${SYSROOT:-/}" -a "$kver"
}

# --- gh0st-wifi-rebind: máscara runtime reversible -------------------------
mm_rebind_state_file() { printf '%s/rebind.env\n' "$(mm_state_dir)"; }

mm_rebind_neutralize() {
    local state unit load masked
    state=$(mm_rebind_state_file)
    unit=$MM_REBIND_UNIT
    if [[ -e $state ]]; then
        masked=$(sed -n 's/^masked=//p' "$state")
        masked=${masked:-yes}
        if mm_is_dry; then
            printf '[dry-run] ya hay estado de rebind (%s); se reutilizaría y se comprobaría la máscara de %s\n' \
                "$state" "$unit"
            return 0
        fi
        if mm_is_test; then
            printf '[test] ya hay estado de rebind (%s); se reutiliza\n' "$state"
            return 0
        fi
        if [[ $masked == yes ]] && systemctl cat "$unit" >/dev/null 2>&1; then
            load=$(systemctl show -p LoadState --value "$unit" 2>/dev/null || true)
            if [[ $load != masked ]]; then
                # Tras un reinicio la máscara runtime se pierde, pero el estado
                # guardado sigue siendo válido: se vuelve a aplicar.
                systemctl stop "$unit" >/dev/null 2>&1 || true
                systemctl mask --runtime "$unit" >/dev/null
                mm_warn "La máscara runtime de $unit se había perdido; se vuelve a aplicar."
            else
                mm_log "Se reutiliza la máscara runtime de $unit ya registrada."
            fi
        else
            mm_log "Se reutiliza el estado de rebind de $state."
        fi
        return 0
    fi
    if mm_is_dry; then
        printf '[dry-run] se ejecutaría: systemctl stop %s; systemctl mask --runtime %s (estado en %s)\n' \
            "$unit" "$unit" "$state"
        return 0
    fi
    if mm_is_test; then
        install -d -m 0700 "$(dirname "$state")"
        printf 'unit=%s\nwas_active=inactive\nmasked=yes\ncreated=%s\n' "$unit" "$(date --iso-8601=seconds)" > "$state"
        printf '[test] se guardaría %q y se ejecutaría: systemctl stop %s; systemctl mask --runtime %s\n' "$state" "$unit" "$unit"
        return 0
    fi
    if ! systemctl cat "$unit" >/dev/null 2>&1; then
        mm_warn "No existe $unit; no hay nada que enmascarar."
        return 0
    fi
    load=$(systemctl show -p LoadState --value "$unit" 2>/dev/null || true)
    [[ $load == masked ]] && { mm_warn "$unit ya está enmascarado; no se adopta una máscara ajena."; return 0; }
    install -d -m 0700 "$(dirname "$state")"
    {
        printf 'unit=%s\n' "$unit"
        printf 'was_active=%s\n' "$(systemctl is-active "$unit" 2>/dev/null || true)"
        printf 'masked=yes\ncreated=%s\n' "$(date --iso-8601=seconds)"
    } > "$state"
    chmod 0600 "$state"
    systemctl stop "$unit" >/dev/null 2>&1 || true
    systemctl mask --runtime "$unit" >/dev/null
    [[ $(systemctl show -p LoadState --value "$unit") == masked ]] \
        || mm_die "No se pudo enmascarar $unit (runtime)."
    mm_log "Neutralizado $unit con máscara runtime (reversible; caduca al reiniciar)."
}

mm_rebind_restore() {
    local state unit was_active masked
    state=$(mm_rebind_state_file)
    if [[ ! -e $state ]]; then
        mm_warn "No hay estado de rebind que restaurar; no se toca ninguna máscara."
        return 0
    fi
    unit=$(sed -n 's/^unit=//p' "$state")
    was_active=$(sed -n 's/^was_active=//p' "$state")
    masked=$(sed -n 's/^masked=//p' "$state")
    unit=${unit:-$MM_REBIND_UNIT}
    if [[ $masked == yes ]]; then
        mm_system_run systemctl unmask --runtime "$unit" || mm_warn "No se pudo retirar la máscara de $unit."
    fi
    if [[ $was_active == active ]]; then
        mm_system_run systemctl start "$unit" || mm_warn "No se pudo reiniciar $unit."
    fi
    mm_run rm -f -- "$state"
    if mm_is_dry; then
        mm_log "[dry-run] no se ha modificado $unit."
    else
        mm_log "Estado de $unit restaurado (máscara runtime retirada)."
    fi
}

# --- recarga de brcmfmac / wlan0 -------------------------------------------
mm_reload_brcmfmac() {
    local module rc=0
    if mm_is_test; then
        printf '[test] se omitiría la recarga real de brcmfmac/wlan0 (sin dispositivo)\n'
        return 0
    fi
    if mm_is_dry; then
        printf '[dry-run] desconectar solo wlan0, descargar brcmfmac*, cargar módulos stock y devolver wlan0 a managed\n'
        printf '[dry-run] no se detiene NetworkManager global ni se modifica eth0\n'
        return 0
    fi

    # NetworkManager sigue activo para eth0; solo se desconecta la variable del experimento.
    nmcli device set wlan0 managed no >/dev/null 2>&1 || true
    ip link set dev wlan0 down >/dev/null 2>&1 || true
    # No usar `lsmod | grep -q`: con pipefail, grep -q cierra la tubería y
    # lsmod puede terminar con SIGPIPE aunque el módulo esté cargado.
    for module in brcmfmac_cyw brcmfmac_wcc brcmfmac_bca brcmfmac; do
        if [[ -d /sys/module/$module ]]; then
            modprobe -r "$module" || {
                mm_warn "No se pudo descargar $module"
                rc=1
            }
        fi
    done

    modprobe brcmfmac || rc=1
    modprobe brcmfmac_cyw || rc=1
    udevadm settle --timeout=15 >/dev/null 2>&1 || true

    for _ in {1..20}; do
        [[ -e /sys/class/net/wlan0 ]] && break
        sleep 1
    done
    if [[ -e /sys/class/net/wlan0 ]]; then
        iw dev wlan0 set type managed || rc=1
        ip link set dev wlan0 up || rc=1
        nmcli device set wlan0 managed yes >/dev/null 2>&1 || rc=1
        nmcli device connect wlan0 >/dev/null 2>&1 \
            || mm_warn "wlan0 quedó managed, pero NetworkManager no confirmó la reconexión inmediata."
    else
        mm_warn "wlan0 no reapareció tras recargar brcmfmac."
        rc=1
    fi
    return "$rc"
}
