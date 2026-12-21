#!/usr/bin/env bash
# Instalador transaccional: exige backup verificado y watchdog armado.
# Los artefactos (firmware, brcmfmac.ko, nexctl) se pasan por argumento con su hash.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077

DRY_RUN=0
YES=0
ALLOW_NO_ETH0=0
BACKUP=""
FIRMWARE=""
FIRMWARE_SHA=""
NEXCTL=""
NEXCTL_SHA=""
HASH_FILE=""
MODULE_SPECS=()
RESTORE_SCRIPT="$SCRIPT_DIR/restore-stock.sh"
UNIT=modo-monitor-rollback

usage() {
    cat <<'EOF'
Uso: install-experimental.sh --backup DIRECTORIO
       [--firmware BIN [--firmware-sha256 SHA256]]
       [--module [SHA256:]RUTA/brcmfmac*.ko[.xz]]...
       [--nexctl BIN [--nexctl-sha256 SHA256]]
       [--hash-file SHA256SUMS] [--dry-run] [--yes]
       [--allow-no-eth0] [--sysroot RUTA]

Instala el firmware en /lib/firmware/cypress/cyfmac43439-sdio.bin y el módulo
brcmfmac* en la ruta efectiva del kernel ACTUAL. Exige backup verificado y
watchdog activo con ese mismo backup. El módulo puede entregarse .ko o .ko.xz:
se adapta a la extensión del destino stock. NVRAM/CLM no se modifican.
Enmascara gh0st-wifi-rebind.service con --runtime (reversible) durante la prueba.
No toca eth0, config.txt, sudoers ni servicios globales.
--hash-file permite no fijar hashes a mano: se busca la ruta y, si no, el nombre.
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
        --firmware)
            (($# >= 2)) || mm_die "--firmware requiere una ruta."
            FIRMWARE=$2
            shift 2
            ;;
        --firmware-sha256)
            (($# >= 2)) || mm_die "--firmware-sha256 requiere un hash."
            FIRMWARE_SHA=$2
            shift 2
            ;;
        --module)
            (($# >= 2)) || mm_die "--module requiere SHA256:RUTA o RUTA."
            MODULE_SPECS+=("$2")
            shift 2
            ;;
        --nexctl)
            (($# >= 2)) || mm_die "--nexctl requiere una ruta."
            NEXCTL=$2
            shift 2
            ;;
        --nexctl-sha256)
            (($# >= 2)) || mm_die "--nexctl-sha256 requiere un hash."
            NEXCTL_SHA=$2
            shift 2
            ;;
        --hash-file)
            (($# >= 2)) || mm_die "--hash-file requiere una ruta."
            HASH_FILE=$2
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

[[ -n $BACKUP ]] || mm_die "Debe indicar --backup."
[[ -n $FIRMWARE || ${#MODULE_SPECS[@]} -gt 0 || -n $NEXCTL ]] \
    || mm_die "Debe aportar al menos un artefacto (--firmware, --module o --nexctl)."
mm_require_host
mm_require_root
mm_check_rescue_link "$ALLOW_NO_ETH0"
if [[ $DRY_RUN == 0 && $YES == 0 ]]; then
    mm_die "La instalación real requiere --yes tras revisión y aprobación del usuario."
fi
KVER=$(uname -r)
BACKUP=$(readlink -f "$BACKUP") || mm_die "No se puede resolver el backup."
RESTORE_SCRIPT=$(readlink -f "$RESTORE_SCRIPT") || mm_die "No se puede resolver restore-stock.sh."
[[ -x $RESTORE_SCRIPT ]] || mm_die "restore-stock.sh no es ejecutable."
STATE_DIR=$(mm_syspath /var/lib/modo-monitor)
OK_FILE=$(mm_syspath /run/modo-monitor/ok)
ORIGINALS_DIR=$(mm_originals_dir)
ORIGINALS_MANIFEST=$(mm_originals_manifest)
MODROOT=$(mm_syspath "/lib/modules/$KVER")
BRCMROOT="$MODROOT/kernel/drivers/net/wireless/broadcom/brcm80211"
FW_TARGET=$(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.bin)
FW_REL=lib/firmware/cypress/cyfmac43439-sdio.bin
CLM_TARGET=$(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.clm_blob)
NVRAM_TARGET=$(mm_syspath /lib/firmware/cypress/cyfmac43439-sdio.txt)
NEXCTL_TARGET=$(mm_syspath /opt/modo-monitor/bin/nexctl)
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/modo-monitor-install.XXXXXX")
on_exit() {
    _exit_rc=$?
    rm -rf -- "$TMP_DIR" || true
    if ((_exit_rc != 0)) && [[ -e $STATE_DIR/rebind.env ]]; then
        mm_warn "La instalación no terminó bien: gh0st-wifi-rebind puede seguir enmascarado (runtime). Restaure stock o ejecute confirm-ok.sh --disarm-only."
    fi
}
trap on_exit EXIT

# Estado de originales de intentos anteriores. Si todos los originales ya
# coinciden con el sistema no hay instalación activa: era basura y se retira.
declare -A ORIGINAL_RELS=()
if mm_originals_are_stale; then
    mm_warn "Había originales de una instalación anterior que ya coinciden con el sistema; se retiran."
    mm_originals_cleanup
else
    mm_load_originals ORIGINAL_RELS
fi

# Verificación de solo lectura; no se confía en el estado actual ya modificado.
restore_args=(--backup "$BACKUP" --dry-run --yes)
if [[ -n $SYSROOT ]]; then restore_args+=(--sysroot "$SYSROOT"); fi
"$RESTORE_SCRIPT" "${restore_args[@]}" >/dev/null

# Los originales guardados deben ser el stock del backup; si no, vienen de otro
# experimento y reinstalar a ciegas podría perder el estado bueno.
for rel in "${!ORIGINAL_RELS[@]}"; do
    _stock=$(mm_hash_lookup "$BACKUP/restore-payload.sha256" "$rel")
    [[ -n $_stock ]] || continue
    [[ ${ORIGINAL_RELS[$rel]} == "$_stock" ]] \
        || mm_die "El original guardado de /$rel no coincide con el backup; restaure stock y limpie $ORIGINALS_DIR."
done

if mm_is_test; then
    if [[ -f $STATE_DIR/watchdog.env ]]; then
        grep -Fqx "backup=$BACKUP" "$STATE_DIR/watchdog.env" \
            || mm_die "El watchdog del fixture está armado con otro backup."
        [[ ! -e $OK_FILE ]] || mm_die "Ya existe confirmación en el fixture."
    else
        mm_warn "[test] no hay watchdog.env en el fixture; se omite la comprobación del watchdog."
    fi
elif [[ $DRY_RUN == 1 ]]; then
    printf '[dry-run] se exigiría %s.timer activo, watchdog.env con backup=%s y ausencia de %s\n' \
        "$UNIT" "$BACKUP" "$OK_FILE"
else
    systemctl is-active --quiet "$UNIT.timer" \
        || mm_die "El watchdog no está activo. Arme y verifique el rollback ANTES de instalar."
    [[ -f $STATE_DIR/watchdog.env ]] || mm_die "Falta el estado del watchdog; ármelo de nuevo."
    grep -Fqx "backup=$BACKUP" "$STATE_DIR/watchdog.env" \
        || mm_die "El watchdog está armado con otro backup; no se instala."
    [[ ! -e $OK_FILE ]] || mm_die "Ya existe confirmación; no se instala con el watchdog desarmado/confirmado."
fi

verify_artifact() {
    local path=$1 expected=$2 actual
    [[ -f $path && ! -L $path ]] || mm_die "El artefacto debe ser un archivo regular, no un symlink: $path"
    [[ -s $path ]] || mm_die "Artefacto vacío: $path"
    actual=$(sha256sum "$path" | awk '{print $1}')
    [[ ${actual,,} == "${expected,,}" ]] || mm_die "SHA-256 no coincide para $path"
}

resolve_hash() {
    local current=$1 path=$2
    if [[ -n $current ]]; then
        printf '%s\n' "$current"
    elif [[ -n $HASH_FILE ]]; then
        mm_hash_from_file "$HASH_FILE" "$path"
    else
        mm_die "Falta el SHA-256 de $path (use --hash-file o el --*-sha256 correspondiente)."
    fi
}

# Comprueba que todo el payload del backup sigue intacto salvo las rutas que
# este experimento va a sustituir. Incluye NVRAM/CLM y brcmfmac_cyw/brcmutil.
check_payload_intact() {
    local manifest=$1
    shift
    local -a skip=("$@")
    local expected rel actual path s resolved target_rel target_alt
    while read -r expected rel; do
        expected=${expected%$'\r'}
        rel=${rel%$'\r'}
        [[ -n $rel ]] || continue
        for s in "${skip[@]}"; do
            [[ $rel == "$s" ]] && continue 2
        done
        # Rutas con original guardado ya las sustituyó este experimento.
        [[ -z ${ORIGINAL_RELS[$rel]:-} ]] || continue
        path=$(mm_syspath "/$rel")
        if [[ -L $path ]]; then
            # Un alias (p. ej. /lib/firmware/brcm/*43439*) cambia de hash cuando
            # se sustituye su destino: forma parte del experimento, no es ajeno.
            resolved=$(readlink -f -- "$path" || true)
            target_rel=$(mm_logical_rel "$resolved")
            target_alt=${target_rel#usr/}
            for s in "${skip[@]}"; do
                [[ $target_rel == "$s" || $target_alt == "$s" ]] && continue 2
            done
            if [[ -n ${ORIGINAL_RELS[$target_rel]:-} || -n ${ORIGINAL_RELS[$target_alt]:-} ]]; then
                continue
            fi
        fi
        actual=$(mm_sha256_file "$path")
        [[ -n $actual ]] || mm_die "Falta un archivo del backup que debería seguir intacto: /$rel"
        [[ ${actual,,} == "${expected,,}" ]] \
            || mm_die "Archivo modificado fuera de este experimento: /$rel"
    done < "$manifest"
}

save_original() {
    local rel=$1 source dest saved current
    source=$(mm_syspath "/$rel")
    [[ -e $source || -L $source ]] || return 0
    dest="$ORIGINALS_DIR/$rel"
    current=$(mm_sha256_file "$source")
    if [[ -e $dest || -L $dest ]]; then
        saved=$(mm_sha256_file "$dest")
        if [[ $saved == "$current" ]]; then
            mm_log "El original de /$rel ya estaba guardado y coincide con el actual."
        elif [[ -n ${ORIGINAL_RELS[$rel]:-} ]]; then
            mm_warn "Reintento: se conserva el original ya guardado de /$rel (el actual es del experimento)."
        else
            mm_die "Hay un original guardado de /$rel que no coincide con el archivo actual ni consta en el manifiesto; revise $ORIGINALS_DIR."
        fi
        return 0
    fi
    if mm_is_dry; then
        printf '[dry-run] guardar original /%s -> %s\n' "$rel" "$dest"
        return 0
    fi
    install -d -m 0700 "$(dirname "$dest")"
    if [[ -L $source ]]; then
        cp -a -- "$source" "$dest"
    else
        install -m 0600 -- "$source" "$dest"
    fi
    mm_regenerate_originals_manifest
    ORIGINAL_RELS[$rel]=$(mm_sha256_file "$dest")
    mm_log "Original guardado: /$rel"
}

# --- firmware --------------------------------------------------------------
if [[ -n $FIRMWARE ]]; then
    FIRMWARE_SHA=$(resolve_hash "$FIRMWARE_SHA" "$FIRMWARE")
    [[ $FIRMWARE_SHA =~ ^[0-9a-fA-F]{64}$ ]] || mm_die "SHA-256 de firmware inválido: $FIRMWARE_SHA"
    verify_artifact "$FIRMWARE" "$FIRMWARE_SHA"
    [[ -f $FW_TARGET && ! -L $FW_TARGET ]] || mm_die "No existe el firmware stock esperado: $FW_TARGET"
    stock_hash=$(mm_hash_from_file "$BACKUP/restore-payload.sha256" "$FW_REL")
    actual=$(mm_sha256_file "$FW_TARGET")
    if [[ ${actual,,} != "${stock_hash,,}" ]]; then
        if [[ -n ${ORIGINAL_RELS[$FW_REL]:-} && ${ORIGINAL_RELS[$FW_REL]} == "$stock_hash" ]]; then
            mm_warn "El firmware actual es de un intento anterior de este experimento; se reinstala."
        else
            mm_die "El firmware actual ya no es el stock del backup; restaure stock antes de instalar."
        fi
    fi
    [[ $(stat -c %s -- "$FIRMWARE") -ge 1024 ]] || mm_die "Firmware sospechosamente pequeño: $FIRMWARE"
    if [[ -f $CLM_TARGET ]] && cmp -s -- "$FIRMWARE" "$CLM_TARGET"; then
        mm_die "El firmware entregado es idéntico al CLM; parece un error de artefacto."
    fi
    if ! strings -- "$FIRMWARE" | grep 'Version:' >/dev/null; then
        mm_warn "El firmware no contiene la cadena 'Version:'; verifíquelo antes de F2."
    fi
fi

# --- módulos ---------------------------------------------------------------
MODULE_INPUTS=()
MODULE_STAGED=()
MODULE_TARGETS=()
MODULE_TARGET_HASHES=()
MODULE_RELS=()
MODULE_NAMES=()

prepare_module() {
    local input=$1 target=$2 base staged check
    base=$(basename -- "$target")
    staged="$TMP_DIR/$base"
    case $target in
        *.xz)
            if [[ $input == *.xz ]]; then
                xz -t -- "$input" || mm_die "Módulo .xz corrupto: $input"
                cp -- "$input" "$staged"
            else
                xz -C crc32 -9 -c -- "$input" > "$staged"
                xz -t -- "$staged" || mm_die "El .xz generado no supera la prueba: $staged"
            fi
            xz -dc -- "$staged" > "$TMP_DIR/check-$base.ko"
            ;;
        *.ko)
            if [[ $input == *.xz ]]; then
                xz -t -- "$input" || mm_die "Módulo .xz corrupto: $input"
                xz -dc -- "$input" > "$staged"
            else
                cp -- "$input" "$staged"
            fi
            cp -- "$staged" "$TMP_DIR/check-$base.ko"
            ;;
        *)
            mm_die "Extensión de módulo destino no soportada: $target"
            ;;
    esac
    check="$TMP_DIR/check-$base.ko"
    [[ $(mm_module_payload_hash "$input") == $(sha256sum -- "$check" | awk '{print $1}') ]] \
        || mm_die "El módulo cambió al comprimir/descomprimir: $input"
    printf '%s\n' "$staged"
}

for spec in "${MODULE_SPECS[@]}"; do
    if [[ $spec == *:* && ${spec%%:*} =~ ^[0-9a-fA-F]{64}$ ]]; then
        hash=${spec%%:*}
        path=${spec#*:}
    else
        hash=""
        path=$spec
    fi
    hash=$(resolve_hash "$hash" "$path")
    [[ $hash =~ ^[0-9a-fA-F]{64}$ ]] || mm_die "Hash de módulo inválido: $hash"
    verify_artifact "$path" "$hash"
    base=$(basename -- "$path")
    stem=${base%.xz}
    stem=${stem%.ko}
    [[ $stem =~ ^brcmfmac([_-][A-Za-z0-9_-]+)?$ ]] \
        || mm_die "Nombre de módulo no permitido (debe ser brcmfmac*): $base"
    modname=${stem//-/_}
    mapfile -d '' -t matches < <(mm_find_module_candidates "$MODROOT" "$modname")
    ((${#matches[@]} == 1)) \
        || mm_die "Debe existir exactamente un destino stock para $modname (encontrados: ${#matches[@]})."
    target=${matches[0]}
    rel=${target#"$SYSROOT"}
    rel=${rel#/}
    stock_hash=$(mm_hash_from_file "$BACKUP/restore-payload.sha256" "$rel")
    actual=$(mm_sha256_file "$target")
    if [[ ${actual,,} != "${stock_hash,,}" ]]; then
        if [[ -n ${ORIGINAL_RELS[$rel]:-} && ${ORIGINAL_RELS[$rel]} == "$stock_hash" ]]; then
            mm_warn "El módulo /$rel es de un intento anterior de este experimento; se reinstala."
        else
            mm_die "El módulo actual ya no es el stock del backup; restaure stock antes de instalar: /$rel"
        fi
    fi
    staged=$(prepare_module "$path" "$target")
    check="$TMP_DIR/check-$(basename -- "$target").ko"
    vermagic=$(modinfo -F vermagic "$check" 2>/dev/null) \
        || mm_die "modinfo no pudo leer el módulo entregado; A2 debe validar el artefacto."
    [[ $vermagic == "$KVER" || $vermagic == "$KVER "* ]] \
        || mm_die "vermagic incompatible en $base: $vermagic (kernel $KVER)"
    got_name=$(modinfo -F name "$check" 2>/dev/null || true)
    if [[ -n $got_name && $got_name != "$modname" ]]; then
        if mm_is_test; then
            mm_warn "[test] el módulo de fixture se llama '$got_name', no '$modname'; se continúa."
        else
            mm_die "El módulo entregado declara name='$got_name', se esperaba '$modname'."
        fi
    fi
    MODULE_INPUTS+=("$path")
    MODULE_STAGED+=("$staged")
    MODULE_TARGETS+=("$target")
    MODULE_TARGET_HASHES+=("$(sha256sum -- "$staged" | awk '{print $1}')")
    MODULE_RELS+=("$rel")
    MODULE_NAMES+=("$modname")
done

# Todo el resto del payload (NVRAM/CLM, cyw, brcmutil, alias) debe seguir stock.
SKIP_RELS=("${MODULE_RELS[@]}")
if [[ -n $FIRMWARE ]]; then SKIP_RELS+=("$FW_REL"); fi
check_payload_intact "$BACKUP/restore-payload.sha256" "${SKIP_RELS[@]}"

# --- nexctl ----------------------------------------------------------------
if [[ -n $NEXCTL ]]; then
    NEXCTL_SHA=$(resolve_hash "$NEXCTL_SHA" "$NEXCTL")
    [[ $NEXCTL_SHA =~ ^[0-9a-fA-F]{64}$ ]] || mm_die "SHA-256 de nexctl inválido: $NEXCTL_SHA"
    verify_artifact "$NEXCTL" "$NEXCTL_SHA"
    if command -v readelf >/dev/null 2>&1; then
        machine=$(readelf -h "$NEXCTL" | sed -n 's/^ *Machine: *//p')
        [[ $machine == *AArch64* ]] || mm_die "nexctl no es un ELF AArch64: $machine"
    else
        mm_warn "readelf no está disponible; no se comprueba la arquitectura de nexctl."
    fi
fi

# --- instalación -----------------------------------------------------------
mm_rebind_neutralize

if [[ -n $FIRMWARE ]]; then
    save_original "$FW_REL"
    mm_install_artifact "$FIRMWARE" "$FW_TARGET" "$FIRMWARE_SHA"
fi
for i in "${!MODULE_STAGED[@]}"; do
    save_original "${MODULE_RELS[$i]}"
    mm_install_artifact "${MODULE_STAGED[$i]}" "${MODULE_TARGETS[$i]}" "${MODULE_TARGET_HASHES[$i]}"
done
if [[ -n $NEXCTL ]]; then
    save_original opt/modo-monitor/bin/nexctl
    if ! mm_is_dry; then
        install -d -m 0755 "$(dirname "$NEXCTL_TARGET")"
    fi
    mm_install_artifact "$NEXCTL" "$NEXCTL_TARGET" "$NEXCTL_SHA" 0755
fi

mm_depmod "$KVER"
mm_run sync

# Comprobaciones posteriores: nada fuera del experimento ha cambiado y el
# firmware/módulo instalado es exactamente el artefacto previsto.
check_payload_intact "$BACKUP/restore-payload.sha256" "${SKIP_RELS[@]}"
if [[ -n $FIRMWARE && $DRY_RUN == 0 ]]; then
    [[ $(mm_sha256_file "$FW_TARGET") == "${FIRMWARE_SHA,,}" ]] \
        || mm_die "El firmware instalado no coincide con el artefacto."
fi
for i in "${!MODULE_TARGETS[@]}"; do
    if [[ $DRY_RUN == 0 ]]; then
        [[ $(mm_sha256_file "${MODULE_TARGETS[$i]}") == "${MODULE_TARGET_HASHES[$i]}" ]] \
            || mm_die "El módulo instalado no coincide: ${MODULE_TARGETS[$i]}"
    fi
done
# Un candidato extra (otra extensión en otra ruta) podría ganar a la hora de cargar.
for i in "${!MODULE_TARGETS[@]}"; do
    mapfile -d '' -t matches < <(mm_find_module_candidates "$MODROOT" "${MODULE_NAMES[$i]}")
    ((${#matches[@]} == 1)) \
        || mm_die "Tras instalar hay ${#matches[@]} candidatos para ${MODULE_NAMES[$i]}; hay restos de otra instalación."
done

if ! mm_is_test && [[ $DRY_RUN == 0 ]]; then
    for name in "${MODULE_NAMES[@]}"; do
        resolved=$(modinfo -n "$name" 2>/dev/null || true)
        [[ -n $resolved ]] || mm_die "modinfo no resuelve $name tras depmod."
    done
    modprobe -n -v brcmfmac >/dev/null 2>&1 \
        || mm_die "modprobe no resuelve la pila brcmfmac tras depmod; no se recarga."
fi

# Si algo falla desde aquí, NO se crea /run/modo-monitor/ok: el watchdog restaura.
if ! mm_reload_brcmfmac; then
    mm_die "La carga experimental falló. No confirme; el watchdog debe restaurar stock."
fi
if mm_is_dry || mm_is_test; then
    mm_log "Simulación completada: artefactos verificados y plan de instalación mostrado; no se recargó el driver."
else
    mm_log "Artefactos instalados y driver recargado. Ejecute T1/T2 antes de confirm-ok.sh."
fi
mm_log "NVRAM/CLM no fueron modificados; gh0st-wifi-rebind sigue enmascarado hasta confirmar o restaurar."
if [[ ${#ORIGINAL_RELS[@]} -gt 0 && $DRY_RUN == 0 ]]; then
    mm_log "Originales guardados en $ORIGINALS_DIR (confirm-ok.sh o restore-stock.sh los retiran)."
fi
