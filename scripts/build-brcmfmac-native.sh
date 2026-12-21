#!/usr/bin/env bash
# build-brcmfmac-native.sh
# Build reproducible de brcmfmac.ko (Nexmon/czhax) para RPi 6.18.60+rpt-rpi-v8.
# Diseñado para ejecutarse en terrycard (aarch64 nativo, Debian 13, gcc 14.2)
# SIN sudo. No instala nada en el sistema; produce el .ko en un dir de salida.
#
# Resuelve el problema observado en F1/F2:
# - El build cross (gcc-13 + stub genksyms) segfaultó al cargar en terrycard.
# - El build nativo con el genksyms del paquete de headers produjo CRCs 0x00000000
#   en __kcrctab_gpl (exports de brcmfmac), lo que obliga a parcheo binario manual.
# Este script usa un wrapper de genksyms que emite CRCs desde el Module.symvers
# de referencia del kernel objetivo (determinista, auditable, sin parcheo binario).
#
# Uso:
#   ./build-brcmfmac-native.sh \
#     --src <dir-brcm80211-o-linux-source-root> \
#     --patch <nexmon-brcmfmac-6.18.patch> \
#     --nexmon <dir-czhax/firmware/nexmon/driver> \
#     --out <dir-salida> \
#     [--kdir <kernel-build-dir>] \
#     [--ref-symvers <Module.symvers>]
#
# Ejemplo en terrycard (ajustar rutas):
#   ./build-brcmfmac-native.sh \
#     --src  /tmp/linux-6.18.60 \
#     --patch /tmp/czhax/firmware/nexmon/driver/nexmon-brcmfmac-6.18.patch \
#     --nexmon /tmp/czhax/firmware/nexmon/driver \
#     --out /tmp/brcmfmac-build/out
#
# Requisitos (sin sudo): gcc, make, patch, python3, kernel headers del kernel
# en ejecución (paquete linux-headers-6.18.60+rpt-rpi-v8 + common-rpi + kbuild).
# Para una build 100% nativa se recomienda gcc 14.x (el que compiló el kernel).
set -euo pipefail

usage() {
  grep '^#' "$0" | sed 's/^# \{0,1\}//'
  exit 2
}

SRC=""
PATCH=""
NEXMON=""
OUT=""
KDIR=""
REF_SYMVERS=""

while [ $# -gt 0 ]; do
  case "$1" in
    --src) SRC="$2"; shift 2;;
    --patch) PATCH="$2"; shift 2;;
    --nexmon) NEXMON="$2"; shift 2;;
    --out) OUT="$2"; shift 2;;
    --kdir) KDIR="$2"; shift 2;;
    --ref-symvers) REF_SYMVERS="$2"; shift 2;;
    -h|--help) usage;;
    *) echo "arg desconocido: $1" >&2; usage;;
  esac
done

[ -n "$SRC" ] && [ -n "$PATCH" ] && [ -n "$NEXMON" ] && [ -n "$OUT" ] || usage

# Defaults para terrycard
if [ -z "$KDIR" ]; then
  KDIR="/lib/modules/$(uname -r)/build"
fi
if [ -z "$REF_SYMVERS" ]; then
  if [ -f "$KDIR/Module.symvers" ]; then
    REF_SYMVERS="$KDIR/Module.symvers"
  elif [ -f "/usr/src/linux-headers-$(uname -r)/Module.symvers" ]; then
    REF_SYMVERS="/usr/src/linux-headers-$(uname -r)/Module.symvers"
  else
    echo "ERROR: no encuentro Module.symvers de referencia; pasa --ref-symvers" >&2
    exit 1
  fi
fi

for p in "$PATCH" "$REF_SYMVERS"; do
  [ -f "$p" ] || { echo "ERROR: no existe: $p" >&2; exit 1; }
done
[ -d "$KDIR" ] || { echo "ERROR: no existe KDIR=$KDIR" >&2; exit 1; }
[ -d "$SRC" ] || { echo "ERROR: no existe SRC=$SRC" >&2; exit 1; }
[ -f "$NEXMON/Makefile.brcmfmac" ] || { echo "ERROR: falta $NEXMON/Makefile.brcmfmac" >&2; exit 1; }
[ -f "$NEXMON/nexmon_ioctls.h" ] || { echo "ERROR: falta $NEXMON/nexmon_ioctls.h" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/brcmfmac-build.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
# No borrar automáticamente: dejar evidencia si falla. Comentar la siguiente
# línea si se quiere limpiar siempre.
# trap cleanup EXIT

mkdir -p "$OUT"

echo "== entorno =="
echo "host: $(uname -a)"
echo "gcc:  $(gcc --version | head -1)"
echo "kdir: $KDIR"
echo "ref:  $REF_SYMVERS"
echo "src:  $SRC"
echo "patch:$PATCH"
echo "work: $WORK"
echo "out:  $OUT"

# 1) Preparar árbol de fuente brcmfmac aislado
# Acepta SRC como raíz del kernel (contiene drivers/net/wireless/broadcom/brcm80211)
# o como el propio dir brcm80211.
if [ -d "$SRC/drivers/net/wireless/broadcom/brcm80211" ]; then
  BRCM="$SRC/drivers/net/wireless/broadcom/brcm80211"
elif [ -d "$SRC/brcmfmac" ] && [ -d "$SRC/brcmutil" ]; then
  BRCM="$SRC"
else
  echo "ERROR: SRC no parece árbol linux ni brcm80211" >&2
  exit 1
fi

cp -a "$BRCM" "$WORK/brcm80211"
BUILD="$WORK/brcm80211/brcmfmac"
cd "$WORK/brcm80211"

# 2) Aplicar parche Nexmon
echo "== aplicar parche =="
patch -p1 --forward --batch < "$PATCH" | tee "$OUT/patch-apply.log"

# 3) Instalar Makefile/nexmon_ioctls.h de czhax
cp -v "$NEXMON/Makefile.brcmfmac" "$BUILD/Makefile" | tee -a "$OUT/patch-apply.log"
cp -v "$NEXMON/nexmon_ioctls.h"   "$BUILD/nexmon_ioctls.h" | tee -a "$OUT/patch-apply.log"

# 4) Wrapper de genksyms
# Motivo: en F1 el genksyms del paquete de headers (aarch64) produjo CRCs 0x00000000
# para los exports de brcmfmac en build nativo CM0, rompiendo modversions. Este
# wrapper emite #SYMVER con CRCs tomados del Module.symvers de referencia del
# kernel objetivo (misma fuente que usa modpost para imports). Es determinista:
# si el símbolo no está en la referencia, falla en vez de inventar CRC.
cat > "$WORK/genksyms-wrapper.py" <<'PY'
#!/usr/bin/env python3
import os, sys
ref = os.environ.get('REF_MODULE_SYMVERS')
modname = os.environ.get('REF_MODULE_NAME', 'brcmfmac')
if not ref or not os.path.isfile(ref):
    print(f'genksyms-wrapper: falta REF_MODULE_SYMVERS={ref}', file=sys.stderr)
    sys.exit(2)
# consumir stdin (fuente preprocesada)
sys.stdin.read()
syms = {}
with open(ref) as f:
    for line in f:
        parts = line.rstrip().split('\t')
        if len(parts) < 3:
            continue
        crc, name, mod = parts[0], parts[1], parts[2]
        modbase = mod.rsplit('/', 1)[-1]
        if modbase == modname or mod == modname:
            # normalizar a 0xXXXXXXXX
            c = crc.lower()
            if not c.startswith('0x'):
                c = '0x' + c
            syms[name] = c
if not syms:
    print(f'genksyms-wrapper: no encontré símbolos para {modname} en {ref}', file=sys.stderr)
    sys.exit(3)
# Emitir en formato genksyms (kernel 6.18): "#SYMVER <name> 0x<crc>"
for name, crc in sorted(syms.items()):
    print(f'#SYMVER {name} {crc}')
PY
chmod +x "$WORK/genksyms-wrapper.py"

# Wrapper ejecutable que fija env (make invoca genksyms como comando)
cat > "$WORK/genksyms" <<SH
#!/usr/bin/env bash
exec env REF_MODULE_SYMVERS="$REF_SYMVERS" REF_MODULE_NAME="brcmfmac" python3 "$WORK/genksyms-wrapper.py"
SH
chmod +x "$WORK/genksyms"

echo "== build =="
# -C KDIR M=BUILD: build out-of-tree estándar.
# genksyms=... overridea la variable de Makefile.build (no requiere sudo).
# V=1 opcional para depurar; por defecto dejamos log limpio.
make -C "$KDIR" M="$BUILD" modules \
  genksyms="$WORK/genksyms" \
  -j"${JOBS:-$(nproc 2>/dev/null || echo 1)}" 2>&1 | tee "$OUT/build.log"

KO="$BUILD/brcmfmac.ko"
[ -f "$KO" ] || { echo "ERROR: no se generó $KO" >&2; exit 1; }

cp -v "$KO" "$OUT/brcmfmac.ko"
cp -v "$BUILD/Module.symvers" "$OUT/Module.symvers.generated" 2>/dev/null || true

echo "== verificación =="
sha256sum "$OUT/brcmfmac.ko" | tee "$OUT/sha256sum.txt"
modinfo "$OUT/brcmfmac.ko" | tee "$OUT/modinfo.txt"
file "$OUT/brcmfmac.ko" | tee "$OUT/file.txt"

echo "== CRC exportadas (kcrctab) =="
# Extrae __kcrctab_gpl y compara con Module.symvers de referencia.
python3 - "$OUT/brcmfmac.ko" "$REF_SYMVERS" > "$OUT/crc-verify.txt" <<'PY'
import struct, re, subprocess, sys
ko, ref = sys.argv[1], sys.argv[2]
out = subprocess.check_output(['readelf','-W','-S', ko], text=True)
off=size=None
# localizar kcrctab_gpl
for line in out.splitlines():
    if '__kcrctab_gpl' in line and 'PROGBITS' in line:
        m = re.findall(r'\[[\s]*\d+\]\s+\S+\s+\S+\s+[0-9a-f]+\s+([0-9a-f]+)\s+([0-9a-f]+)', line)
        if m:
            off,size = (int(x,16) for x in m[0])
            break
# localizar ksymtab_gpl names para mapear orden
# alternativa: leer __kcrctab_gpl + __ksymtab_gpl symbols por nm
nm = subprocess.check_output(['nm','-n', ko], text=True)
crc_syms = []
for line in nm.splitlines():
    # formato: ADDR r __crc_<name>
    parts = line.strip().split()
    if len(parts) == 3 and parts[-1].startswith('__crc_'):
        crc_syms.append(parts[-1][len('__crc_'):])
with open(ko,'rb') as f:
    data = f.read()[off:off+size]
ko_crcs = {}
for i, name in enumerate(crc_syms):
    if i*4+4 <= len(data):
        ko_crcs[name] = struct.unpack('<I', data[i*4:i*4+4])[0]

ref_crcs = {}
with open(ref) as f:
    for line in f:
        p=line.rstrip().split('\t')
        if len(p) < 3: continue
        crc,name,mod = p[0],p[1],p[2]
        modbase = mod.rsplit('/',1)[-1]
        if modbase == 'brcmfmac' or mod == 'brcmfmac':
            ref_crcs[name] = int(crc,16)

ok=mismatch=missing=extra=0
for name, crc in sorted(ko_crcs.items()):
    r = ref_crcs.get(name)
    if r is None:
        print(f'MISSING_IN_REF\t{name}\t0x{crc:08x}')
        missing += 1
    elif r != crc:
        print(f'MISMATCH\t{name}\tko=0x{crc:08x}\tref=0x{r:08x}')
        mismatch += 1
    else:
        print(f'OK\t{name}\t0x{crc:08x}')
        ok += 1
for name in sorted(ref_crcs):
    if name not in ko_crcs:
        print(f'MISSING_IN_KO\t{name}\tref=0x{ref_crcs[name]:08x}')
        extra += 1
print(f'--- SUMMARY ok={ok} mismatch={mismatch} missing_in_ref={missing} missing_in_ko={extra} total_ko={len(ko_crcs)} total_ref={len(ref_crcs)}')
sys.exit(1 if (mismatch or missing) else 0)
PY
cat "$OUT/crc-verify.txt"

echo "== vermagic / depends / alias BD3D =="
modinfo -F vermagic "$OUT/brcmfmac.ko" | tee "$OUT/vermagic.txt"
modinfo -F depends  "$OUT/brcmfmac.ko" | tee "$OUT/depends.txt"
modinfo -F alias "$OUT/brcmfmac.ko" | grep -i bd3d | tee "$OUT/alias-bd3d.txt" || true

echo "== listo =="
echo "Artefacto: $OUT/brcmfmac.ko"
echo "Verificación CRC: $OUT/crc-verify.txt (debe ser ok=15 mismatch=0 missing_in_ref=0)"
echo "NOTA: no instala nada. No usar 'insmod' en terrycard sin G1/backup/rollback."
