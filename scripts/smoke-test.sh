#!/usr/bin/env bash
# Prueba local de los scripts en WSL/Linux con un fixture. NUNCA en terrycard.
# Uso: wsl -u root -e bash -lc 'cd /mnt/c/.../prawn && bash docs/.../scripts/smoke-test.sh'
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
[[ $(hostname) != terrycard ]] || { echo "no ejecutar en terrycard" >&2; exit 1; }
if ((EUID != 0)); then
    echo "ejecute como root dentro de WSL/Linux (los backups exigen root:root 0700)" >&2
    exit 1
fi

FIX=$(mktemp -d "${TMPDIR:-/tmp}/modo-monitor-smoke.XXXXXX")
KVER=$(uname -r)
BIN="$FIX/opt/modo-monitor/bin"
PASS=0
FAIL=0

ok() { printf 'PASS  %s\n' "$*"; PASS=$((PASS + 1)); }
bad() { printf 'FAIL  %s\n' "$*"; FAIL=$((FAIL + 1)); }
run() { printf '\n>>> %s\n' "$*"; "$@"; ok "$*"; }
expect_fail() {
    printf '\n>>> (debe fallar) %s\n' "$*"
    if "$@" >/dev/null 2>&1; then
        bad "no falló: $*"
    else
        ok "fallo esperado: $*"
    fi
}

printf 'Fixture: %s\nKernel host: %s\n' "$FIX" "$KVER"

# --- copia de los scripts como se desplegarían -----------------------------
mkdir -p "$BIN" "$FIX/artifacts"
cp "$SCRIPT_DIR"/*.sh "$BIN/"
chmod 0755 "$BIN"/*.sh

# --- fixture del sistema ---------------------------------------------------
MODREL="lib/modules/$KVER/kernel/drivers/net/wireless/broadcom/brcm80211"
mkdir -p \
    "$FIX/lib/firmware/cypress" "$FIX/lib/firmware/brcm" \
    "$FIX/$MODREL/brcmfmac" "$FIX/$MODREL/brcmutil" \
    "$FIX/boot/firmware/overlays" "$FIX/boot" \
    "$FIX/etc/NetworkManager/system-connections" \
    "$FIX/etc/systemd/system" "$FIX/home/christian" "$FIX/var/lib" "$FIX/run" "$FIX/opt"

{
    printf 'Version: 7.95.75 (fixture)\n'
    head -c 4096 /dev/zero
} > "$FIX/lib/firmware/cypress/cyfmac43439-sdio.bin"
printf 'NVRAM fixture\n' > "$FIX/lib/firmware/cypress/cyfmac43439-sdio.txt"
printf 'CLM fixture\n' > "$FIX/lib/firmware/cypress/cyfmac43439-sdio.clm_blob"
ln -s ../cypress/cyfmac43439-sdio.bin "$FIX/lib/firmware/brcm/brcmfmac43439-sdio.bin"
ln -s ../cypress/cyfmac43439-sdio.txt "$FIX/lib/firmware/brcm/brcmfmac43439-sdio.txt"
ln -s ../cypress/cyfmac43439-sdio.clm_blob "$FIX/lib/firmware/brcm/brcmfmac43439-sdio.clm_blob"

HOST_MOD=$(find "/lib/modules/$KVER" -name '*.ko' -print -quit)
[[ -n $HOST_MOD ]] || { echo "no hay módulos del host para el fixture" >&2; exit 1; }
cp "$HOST_MOD" "$FIX/artifacts/brcmfmac.ko"
cp "$HOST_MOD" "$FIX/$MODREL/brcmfmac/brcmfmac-cyw.ko"
cp "$HOST_MOD" "$FIX/$MODREL/brcmutil/brcmutil.ko"
xz -C crc32 -9 -c "$HOST_MOD" > "$FIX/$MODREL/brcmfmac/brcmfmac.ko.xz"
for f in modules.dep modules.alias modules.order modules.builtin modules.symbols; do
    : > "$FIX/lib/modules/$KVER/$f"
done

printf '# fixture\n' > "$FIX/boot/firmware/config.txt"
printf 'console=fixture\n' > "$FIX/boot/firmware/cmdline.txt"
printf 'overlay fixture\n' > "$FIX/boot/firmware/overlays/README"
printf '# kernel config fixture\n' > "$FIX/boot/config-$KVER"
printf '[connection]\nid=fixture\n' > "$FIX/etc/NetworkManager/system-connections/fixture.nmconnection"

# Artefactos "experimentales" distintos del stock: si fueran idénticos,
# reinstalar sería un no-op y no se probaría el estado de reintento.
mkdir -p "$FIX/artifacts/exp"
cp "$FIX/lib/firmware/cypress/cyfmac43439-sdio.bin" "$FIX/artifacts/exp/cyfmac43439-sdio-exp.bin"
printf 'EXPERIMENTAL F2\n' >> "$FIX/artifacts/exp/cyfmac43439-sdio-exp.bin"
cp "$HOST_MOD" "$FIX/artifacts/exp/brcmfmac.ko"
printf '\0MODULO EXPERIMENTAL F2\n' >> "$FIX/artifacts/exp/brcmfmac.ko"
sha256sum \
    "$FIX/artifacts/exp/brcmfmac.ko" \
    "$FIX/artifacts/exp/cyfmac43439-sdio-exp.bin" > "$FIX/artifacts/SHA256SUMS"
# La misma lista con CRLF, como suele llegar desde Windows.
sed 's/$/\r/' "$FIX/artifacts/SHA256SUMS" > "$FIX/artifacts/SHA256SUMS.crlf"

export MM_TEST_MODE=1

# --- sintaxis --------------------------------------------------------------
for f in "$BIN"/*.sh; do bash -n "$f"; done
sh -n "$BIN/rescue-from-boot.sh"
ok "bash -n / sh -n de todos los scripts"

# --- unitarias de common.sh -----------------------------------------------
U="$FIX/unit"
mkdir -p "$U/bin"
unit_ok() { printf 'PASS  unitaria: %s\n' "$*"; PASS=$((PASS + 1)); }
unit_bad() { printf 'FAIL  unitaria: %s\n' "$*"; FAIL=$((FAIL + 1)); }
unit() {
    local name=$1
    shift
    printf '\n>>> unitaria: %s\n' "$name"
    if ("$@"); then unit_ok "$name"; else unit_bad "$name"; fi
}
unit "mm_is_fat acepta FAT y rechaza ext4" bash -c '
    export MM_TEST_MODE=1 SYSROOT=""
    source "'"$BIN"'/common.sh"
    for t in vfat msdos fat; do mm_is_fat "$t"; done
    ! mm_is_fat ext4'
unit "mm_hash_from_file tolera CRLF, ./ y mayúsculas" bash -c '
    export MM_TEST_MODE=1 SYSROOT=""
    source "'"$BIN"'/common.sh"
    h=$(sha256sum "'"$FIX"'/artifacts/brcmfmac.ko" | awk "{print \$1}")
    printf "%s  %s\r\n" "${h^^}" "'"$FIX"'/artifacts/brcmfmac.ko" > "'"$U"'/SUMS.crlf"
    [[ $(mm_hash_from_file "'"$U"'/SUMS.crlf" "'"$FIX"'/artifacts/brcmfmac.ko") == "$h" ]]
    # Prefijo ./ con ruta relativa.
    printf "%s  ./artifacts/brcmfmac.ko\r\n" "$h" > "'"$U"'/SUMS.dot"
    ( cd "'"$FIX"'" && [[ $(mm_hash_from_file "'"$U"'/SUMS.dot" artifacts/brcmfmac.ko) == "$h" ]] )
    # Dos homónimos con hashes distintos no se eligen al azar.
    { printf "%064d  a/dup.ko\r\n" 1; printf "%064d  b/dup.ko\r\n" 2; } > "'"$U"'/SUMS.dup"
    ! ( mm_hash_from_file "'"$U"'/SUMS.dup" /x/dup.ko >/dev/null 2>&1 )'
unit "mm_fs_type reintenta cuando stat responde autofs" bash -c '
    export MM_TEST_MODE=1 SYSROOT=""
    source "'"$BIN"'/common.sh"
    rm -f "'"$U"'/stat-second"
    cat > "'"$U"'/bin/stat" <<FAKESTAT
#!/bin/sh
if [ -e "'"$U"'/stat-second" ]; then echo vfat; else : > "'"$U"'/stat-second"; echo autofs; fi
FAKESTAT
    chmod +x "'"$U"'/bin/stat"
    [[ $(PATH="'"$U"'/bin:$PATH" mm_fs_type /cualquier/ruta) == vfat ]]'
unit "mm_fs_type usa findmnt si stat sigue en autofs" bash -c '
    export MM_TEST_MODE=1 SYSROOT=""
    source "'"$BIN"'/common.sh"
    printf "#!/bin/sh\necho autofs\n" > "'"$U"'/bin/stat"
    printf "#!/bin/sh\necho vfat\n" > "'"$U"'/bin/findmnt"
    chmod +x "'"$U"'/bin/stat" "'"$U"'/bin/findmnt"
    [[ $(PATH="'"$U"'/bin:$PATH" mm_fs_type /cualquier/ruta) == vfat ]]'
unit "mm_check_manifest tolera CRLF y detecta manipulación" bash -c '
    export MM_TEST_MODE=1 SYSROOT=""
    source "'"$BIN"'/common.sh"
    mkdir -p "'"$U"'/m"; echo hola > "'"$U"'/m/f.bin"
    ( cd "'"$U"'/m" && sha256sum f.bin | sed "s/\$/\r/" > sums.crlf )
    mm_check_manifest "'"$U"'/m/sums.crlf" "'"$U"'/m"
    printf "%064d  f.bin\r\n" 0 > "'"$U"'/m/bad.crlf"
    ! mm_check_manifest "'"$U"'/m/bad.crlf" "'"$U"'/m" 2>/dev/null'

# --- backup ----------------------------------------------------------------
run bash "$BIN/backup-stock.sh" --sysroot "$FIX" --dest "$FIX/backup" --dry-run
run bash "$BIN/backup-stock.sh" --sysroot "$FIX" --dest "$FIX/backup"
[[ -f "$FIX/backup/metadata/backup-complete" ]] && ok "backup-complete generado"
[[ -f "$FIX/boot/firmware/modo-monitor-rescue/backup/SHA256SUMS" ]] && ok "copia de rescate en FAT32 simulado"

# La copia de rescate no se sobrescribe: repetirla debe fallar, no pisar la buena.
run bash "$BIN/backup-stock.sh" --sysroot "$FIX" --rescue-only "$FIX/backup" --dry-run
expect_fail bash "$BIN/backup-stock.sh" --sysroot "$FIX" --rescue-only "$FIX/backup"

# --- restore ---------------------------------------------------------------
run bash "$BIN/restore-stock.sh" --sysroot "$FIX" --backup "$FIX/backup" --dry-run --yes --no-reload
run bash "$BIN/restore-stock.sh" --sysroot "$FIX" --backup "$FIX/backup" --yes --no-reload

# --- rescate por SD (dry-run) ----------------------------------------------
mkdir -p "$FIX/root2/etc" "$FIX/root2/lib/modules/$KVER"
printf 'ID=fixture\n' > "$FIX/root2/etc/os-release"
run bash "$BIN/rescue-from-sd.sh" --backup "$FIX/backup" --root-mnt "$FIX/root2" --force-dir --dry-run --yes

# --- rescate desde /boot (dry-run, sin escribir en /) ----------------------
run sh "$FIX/boot/firmware/modo-monitor-rescue/backup/restore.sh" --dry-run

# --- watchdog persistente (solo escribe en el fixture) ---------------------
run bash "$BIN/arm-rollback.sh" --sysroot "$FIX" --backup "$FIX/backup" --deadline 60 --persist-reboot --yes
if command -v systemd-analyze >/dev/null 2>&1; then
    if systemd-analyze verify \
        "$FIX/etc/systemd/system/modo-monitor-rollback.service" \
        "$FIX/etc/systemd/system/modo-monitor-rollback.timer" >/dev/null; then
        ok "systemd-analyze verify de las unidades"
    else
        bad "systemd-analyze verify de las unidades"
    fi
else
    printf 'AVISO: systemd-analyze no disponible; se omite verify\n'
fi

# --- watchdog: re-armado y marcador de restauración fallida ----------------
run bash "$BIN/arm-rollback.sh" --sysroot "$FIX" --backup "$FIX/backup" --deadline 60 --persist-reboot --yes
printf 'rollback-failed rc=1\n' > "$FIX/var/lib/modo-monitor/rollback-failed"
expect_fail bash "$BIN/arm-rollback.sh" --sysroot "$FIX" --backup "$FIX/backup" --deadline 60 --persist-reboot --yes
run bash "$BIN/confirm-ok.sh" --sysroot "$FIX" --disarm-only
[[ ! -e "$FIX/var/lib/modo-monitor/rollback-failed" ]] && ok "marcador de fallo retirado del camino"

# --- instalación (dry-run y real en el fixture) ----------------------------
INSTALL_ARGS=(
    --sysroot "$FIX" --backup "$FIX/backup" --yes
    --firmware "$FIX/artifacts/exp/cyfmac43439-sdio-exp.bin"
    --module "$FIX/artifacts/exp/brcmfmac.ko"
    --hash-file "$FIX/artifacts/SHA256SUMS"
)
run bash "$BIN/install-experimental.sh" "${INSTALL_ARGS[@]}" --dry-run
run bash "$BIN/install-experimental.sh" "${INSTALL_ARGS[@]}"
# Reintento con el experimento ya instalado: el estado es esperado, no ajeno.
run bash "$BIN/install-experimental.sh" "${INSTALL_ARGS[@]}"
# Reintento solo del módulo (el firmware ya instalado no debe bloquear) y con
# la lista de hashes en CRLF como la que llega desde Windows.
run bash "$BIN/install-experimental.sh" --sysroot "$FIX" --backup "$FIX/backup" --yes \
    --module "$FIX/artifacts/exp/brcmfmac.ko" --hash-file "$FIX/artifacts/SHA256SUMS.crlf"

# --- restaurar y desarmar --------------------------------------------------
run bash "$BIN/restore-stock.sh" --sysroot "$FIX" --backup "$FIX/backup" --yes --no-reload
if (cd "$FIX" && sha256sum --quiet -c "$FIX/backup/restore-payload.sha256"); then
    ok "payload en disco idéntico al backup tras restaurar"
else
    bad "payload en disco idéntico al backup tras restaurar"
fi
[[ ! -e "$FIX/var/lib/modo-monitor/originals" ]] && ok "originales retirados tras restaurar"

# --- restos de módulos: cuarentena, no dejarlos cargar ---------------------
run bash "$BIN/install-experimental.sh" "${INSTALL_ARGS[@]}"
# Un brcmfmac.ko suelto haría sombra al brcmfmac.ko.xz stock.
STRAY="$FIX/$MODREL/brcmfmac/brcmfmac.ko"
TMPMOD="$FIX/$MODREL/brcmfmac/.brcmfmac.ko.modo-monitor-install.999"
printf 'resto\n' > "$STRAY"
printf 'temporal\n' > "$TMPMOD"
run bash "$BIN/restore-stock.sh" --sysroot "$FIX" --backup "$FIX/backup" --yes --no-reload
[[ ! -e "$STRAY" && ! -e "$TMPMOD" ]] && ok "restos retirados del árbol de módulos"
if ls "$FIX"/var/lib/modo-monitor/quarantine/*/"$MODREL"/brcmfmac/brcmfmac.ko >/dev/null 2>&1; then
    ok "módulo que hacía sombra conservado en cuarentena"
else
    bad "módulo que hacía sombra conservado en cuarentena"
fi

# --- confirmar el experimento retira su estado -----------------------------
run bash "$BIN/install-experimental.sh" "${INSTALL_ARGS[@]}"
run bash "$BIN/confirm-ok.sh" --sysroot "$FIX"
[[ -f "$FIX/run/modo-monitor/ok" ]] && ok "confirmación creada"
[[ ! -e "$FIX/var/lib/modo-monitor/originals" ]] && ok "confirm-ok retira los originales"
[[ ! -e "$FIX/var/lib/modo-monitor/rebind.env" ]] && ok "estado de rebind restaurado"
[[ ! -e "$FIX/etc/systemd/system/modo-monitor-rollback.timer" ]] && ok "unidades del watchdog retiradas"
run bash "$BIN/restore-stock.sh" --sysroot "$FIX" --backup "$FIX/backup" --yes --no-reload
rm -f "$FIX/run/modo-monitor/ok"

# --- originales obsoletos: se limpian en el siguiente intento --------------
run bash "$BIN/install-experimental.sh" "${INSTALL_ARGS[@]}"
# Alguien devuelve el sistema a stock a mano sin retirar el estado guardado.
cp -a "$FIX/backup/payload/firmware/lib/firmware/cypress/cyfmac43439-sdio.bin" \
    "$FIX/lib/firmware/cypress/cyfmac43439-sdio.bin"
cp -a "$FIX/backup/payload/modules/$MODREL/brcmfmac/brcmfmac.ko.xz" \
    "$FIX/$MODREL/brcmfmac/brcmfmac.ko.xz"
OUT=$(bash "$BIN/install-experimental.sh" "${INSTALL_ARGS[@]}" 2>&1 || true)
if [[ $OUT == *"se retiran"* ]]; then
    ok "originales obsoletos detectados y retirados"
else
    bad "originales obsoletos detectados y retirados"
    printf '%s\n' "$OUT" | tail -n 10
fi
run bash "$BIN/restore-stock.sh" --sysroot "$FIX" --backup "$FIX/backup" --yes --no-reload

# --- /lib como enlace a usr/lib (Debian) -----------------------------------
FIX2=$(mktemp -d "${TMPDIR:-/tmp}/modo-monitor-usrlib.XXXXXX")
mkdir -p "$FIX2/usr/lib/firmware/cypress" "$FIX2/usr/lib/firmware/brcm" \
    "$FIX2/usr/lib/modules/$KVER/kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac" \
    "$FIX2/usr/lib/modules/$KVER/kernel/drivers/net/wireless/broadcom/brcm80211/brcmutil"
ln -s usr/lib "$FIX2/lib"
printf 'Version: 7.95.75 (fixture2)\n' > "$FIX2/usr/lib/firmware/cypress/cyfmac43439-sdio.bin"
printf 'NVRAM fixture2\n' > "$FIX2/usr/lib/firmware/cypress/cyfmac43439-sdio.txt"
printf 'CLM fixture2\n' > "$FIX2/usr/lib/firmware/cypress/cyfmac43439-sdio.clm_blob"
ln -s ../cypress/cyfmac43439-sdio.bin "$FIX2/usr/lib/firmware/brcm/brcmfmac43439-sdio.bin"
xz -C crc32 -9 -c "$HOST_MOD" > "$FIX2/usr/lib/modules/$KVER/kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac/brcmfmac.ko.xz"
cp "$HOST_MOD" "$FIX2/usr/lib/modules/$KVER/kernel/drivers/net/wireless/broadcom/brcm80211/brcmutil/brcmutil.ko"
for f in modules.dep modules.alias modules.order modules.builtin modules.symbols; do
    : > "$FIX2/usr/lib/modules/$KVER/$f"
done
run bash "$BIN/backup-stock.sh" --sysroot "$FIX2" --dest "$FIX2/backup" --no-rescue-copy
printf 'CORRUPTO\n' > "$FIX2/usr/lib/firmware/cypress/cyfmac43439-sdio.bin"
printf 'CORRUPTO\n' > "$FIX2/usr/lib/modules/$KVER/kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac/brcmfmac.ko.xz"
run bash "$BIN/restore-stock.sh" --sysroot "$FIX2" --backup "$FIX2/backup" --yes --no-reload
if cmp -s "$FIX2/usr/lib/firmware/cypress/cyfmac43439-sdio.bin" \
        "$FIX2/backup/payload/firmware/lib/firmware/cypress/cyfmac43439-sdio.bin" \
    && cmp -s "$FIX2/usr/lib/modules/$KVER/kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac/brcmfmac.ko.xz" \
        "$FIX2/backup/payload/modules/lib/modules/$KVER/kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac/brcmfmac.ko.xz"; then
    ok "restaura a través de /lib -> usr/lib"
else
    bad "restaura a través de /lib -> usr/lib"
fi

# --- negativos -------------------------------------------------------------
expect_fail bash "$BIN/backup-stock.sh" --dry-run --dest /tmp/mm-no-test-mode
expect_fail bash "$BIN/arm-rollback.sh" --sysroot "$FIX" --backup "$FIX/backup" --persist-reboot
expect_fail bash "$BIN/arm-rollback.sh" --sysroot "$FIX" --backup "$FIX/backup" --deadline 5 --dry-run

# Con dos candidatos del mismo módulo no se adivina cuál sustituir.
printf 'resto\n' > "$FIX/$MODREL/brcmfmac/brcmfmac.ko"
expect_fail bash "$BIN/install-experimental.sh" "${INSTALL_ARGS[@]}"
rm -f "$FIX/$MODREL/brcmfmac/brcmfmac.ko"

CP_BAD="$FIX/backup-tampered"
cp -a "$FIX/backup" "$CP_BAD"
printf 'x' >> "$CP_BAD/payload/firmware/lib/firmware/cypress/cyfmac43439-sdio.bin"
expect_fail bash "$BIN/restore-stock.sh" --sysroot "$FIX" --backup "$CP_BAD" --dry-run --yes --no-reload

mkdir -p "$FIX/artifacts/corrupt"
head -c 200 /dev/urandom > "$FIX/artifacts/corrupt/brcmfmac.ko.xz"
CORRUPT_HASH=$(sha256sum "$FIX/artifacts/corrupt/brcmfmac.ko.xz" | awk '{print $1}')
expect_fail bash "$BIN/install-experimental.sh" --sysroot "$FIX" --backup "$FIX/backup" --yes \
    --module "$CORRUPT_HASH:$FIX/artifacts/corrupt/brcmfmac.ko.xz"
expect_fail bash "$BIN/install-experimental.sh" --sysroot "$FIX" --backup "$FIX/backup" --yes \
    --module "0000000000000000000000000000000000000000000000000000000000000000:$FIX/artifacts/brcmfmac.ko"

# --- diagnóstico -----------------------------------------------------------
run bash "$BIN/diagnose.sh" --sysroot "$FIX" --backup "$FIX/backup"

printf '\nResultado: %s PASS, %s FAIL\nFixture conservado en %s\n' "$PASS" "$FAIL" "$FIX"
((FAIL == 0))
