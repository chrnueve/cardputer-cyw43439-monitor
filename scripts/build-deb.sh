#!/bin/sh
set -eu

REPO_ROOT="${REPO_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
OUTPUT="${OUTPUT:-/home/christian/cardputer-cyw43439-monitor_0.1.0_arm64.deb}"
MODULE_KO="${MODULE_KO:-/home/christian/prawn-iw-v2/out-v3/brcmfmac.ko}"
FIRMWARE_BIN="${FIRMWARE_BIN:-/home/christian/f1/czhax-firmware-bcm43439a0-7.95.75.bin}"
STOCK_FIRMWARE="${STOCK_FIRMWARE:-/home/christian/backup-modo-monitor/stock-20261220-170458/payload/firmware/lib/firmware/cypress/cyfmac43439-sdio.bin}"
STOCK_MODULE="${STOCK_MODULE:-/home/christian/backup-modo-monitor/stock-20261220-170458/payload/modules/lib/modules/6.18.60+rpt-rpi-v8/kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac/brcmfmac.ko.xz}"
NEXCTL_BIN="${NEXCTL_BIN:-/opt/modo-monitor/bin/nexctl}"

STAGING="$(mktemp -d /tmp/cardputer-cyw43439-monitor-deb.XXXXXX)"
trap 'rm -rf "$STAGING"' EXIT

mkdir -p "$STAGING/DEBIAN"
mkdir -p "$STAGING/opt/modo-monitor/bin"
mkdir -p "$STAGING/opt/modo-monitor/nexmon/firmware"
mkdir -p "$STAGING/opt/modo-monitor/nexmon/modules"
mkdir -p "$STAGING/opt/modo-monitor/stock/firmware"
mkdir -p "$STAGING/opt/modo-monitor/stock/modules"
mkdir -p "$STAGING/usr/share/cardputer-cyw43439-monitor"
mkdir -p "$STAGING/usr/share/doc/cardputer-cyw43439-monitor"

cp "$REPO_ROOT/packaging/debian/control" "$STAGING/DEBIAN/control"
cp "$REPO_ROOT/packaging/debian/postinst" "$STAGING/DEBIAN/postinst"
cp "$REPO_ROOT/packaging/debian/prerm" "$STAGING/DEBIAN/prerm"
cp "$REPO_ROOT/packaging/debian/postrm" "$STAGING/DEBIAN/postrm"
cp "$REPO_ROOT/packaging/debian/maintainer.sh" "$STAGING/usr/share/cardputer-cyw43439-monitor/maintainer.sh"
chmod 0755 "$STAGING/DEBIAN/postinst" "$STAGING/DEBIAN/prerm" "$STAGING/DEBIAN/postrm" "$STAGING/usr/share/cardputer-cyw43439-monitor/maintainer.sh"

# Monitor scripts and helpers from the repository.
for f in "$REPO_ROOT"/scripts/*; do
    [ -f "$f" ] || continue
    case "$(basename "$f")" in
        build-deb.sh) continue ;;
    esac
    install -m 0755 "$f" "$STAGING/opt/modo-monitor/bin/$(basename "$f")"
done

# Patched firmware and module.
install -m 0644 "$FIRMWARE_BIN" "$STAGING/opt/modo-monitor/nexmon/firmware/cyfmac43439-sdio.bin"
xz -c "$MODULE_KO" > "$STAGING/opt/modo-monitor/nexmon/modules/brcmfmac.ko.xz"

# Stock artifacts for clean removal.
install -m 0644 "$STOCK_FIRMWARE" "$STAGING/opt/modo-monitor/stock/firmware/cyfmac43439-sdio.bin"
install -m 0644 "$STOCK_MODULE" "$STAGING/opt/modo-monitor/stock/modules/brcmfmac.ko.xz"

# Optional nexctl binary, if available.
if [ -f "$NEXCTL_BIN" ]; then
    install -m 0755 "$NEXCTL_BIN" "$STAGING/opt/modo-monitor/bin/nexctl"
fi

# Documentation.
install -m 0644 "$REPO_ROOT/README.md" "$STAGING/usr/share/doc/cardputer-cyw43439-monitor/README.md"

dpkg-deb --build --root-owner-group "$STAGING" "$OUTPUT"
echo "Built: $OUTPUT"