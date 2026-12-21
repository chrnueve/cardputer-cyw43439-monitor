#!/bin/sh
set -e

PACKAGE=cardputer-cyw43439-monitor
PAYLOAD=/opt/modo-monitor
PATCH="$PAYLOAD/patches/nexmon-brcmfmac-6.18-monitor-iw-v3.patch"
BUILD_DIR=/tmp/cardputer-cyw43439-monitor-build
FIRMWARE_SRC=/home/christian/f1/czhax-firmware-bcm43439a0-7.95.75.bin
MODULE_SRC_DIR=/home/christian/prawn-iw-v2/src/brcm80211
KERNEL_HEADERS=/home/christian/f1-build/sysroot/usr/src/linux-headers-6.18.60+rpt-rpi-v8
REF_SYMVERS=/home/christian/f1-build/sysroot/usr/src/linux-headers-6.18.60+rpt-rpi-v8/Module.symvers
NEXMON_DRIVER=/home/christian/f1/nexmon/driver
BACKUP=/home/christian/backup-modo-monitor/stock-20261220-170458
KVER="$(uname -r)"
MODULE_DIR="/lib/modules/$KVER/kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac"
MODULE_TARGET="$MODULE_DIR/brcmfmac.ko.xz"
FIRMWARE_TARGET="/lib/firmware/cypress/cyfmac43439-sdio.bin"
STATE_DIR="/var/lib/$PACKAGE"

log() { printf '%s\n' "$*" >&2; }

build_module() {
    rm -rf "$BUILD_DIR"
    mkdir -p "$BUILD_DIR"
    "$PAYLOAD/bin/build-brcmfmac-native.sh" \
        --src "$MODULE_SRC_DIR" \
        --patch "$PATCH" \
        --nexmon "$NEXMON_DRIVER" \
        --out "$BUILD_DIR" \
        --kdir "$KERNEL_HEADERS" \
        --ref-symvers "$REF_SYMVERS"
    [ -f "$BUILD_DIR/brcmfmac.ko" ] || { log "Module build did not produce brcmfmac.ko"; exit 1; }
}

reload_brcmfmac() {
    if command -v nmcli >/dev/null 2>&1; then
        nmcli device set wlan0 managed no >/dev/null 2>&1 || true
    fi
    ip link set dev wlan0 down >/dev/null 2>&1 || true
    for module in brcmfmac_cyw brcmfmac_wcc brcmfmac_bca brcmfmac; do
        if [ -d "/sys/module/$module" ]; then
            modprobe -r "$module" >/dev/null 2>&1 || true
        fi
    done
    modprobe brcmfmac >/dev/null 2>&1 || true
    modprobe brcmfmac_cyw >/dev/null 2>&1 || true
    udevadm settle --timeout=15 >/dev/null 2>&1 || true

    i=0
    while [ "$i" -lt 20 ]; do
        [ -e /sys/class/net/wlan0 ] && break
        sleep 1
        i=$((i + 1))
    done
    if [ -e /sys/class/net/wlan0 ]; then
        iw dev wlan0 set type managed >/dev/null 2>&1 || true
        ip link set dev wlan0 up >/dev/null 2>&1 || true
        if command -v nmcli >/dev/null 2>&1; then
            nmcli device set wlan0 managed yes >/dev/null 2>&1 || true
            nmcli device connect wlan0 >/dev/null 2>&1 || true
        fi
    else
        log "wlan0 did not reappear after reloading brcmfmac"
    fi
}

install_system() {
    [ -f "$FIRMWARE_SRC" ] || { log "Missing firmware source: $FIRMWARE_SRC"; exit 1; }
    [ -f "$MODULE_SRC_DIR/brcmfmac/cfg80211.c" ] || { log "Missing module source tree"; exit 1; }
    [ -f "$KERNEL_HEADERS/Makefile" ] || { log "Missing kernel headers"; exit 1; }
    [ -f "$REF_SYMVERS" ] || { log "Missing Module.symvers"; exit 1; }

    # Arm rollback before changing the running system.
    "$PAYLOAD/bin/arm-rollback.sh" --backup "$BACKUP" --deadline 600 --yes

    build_module

    MODULE_KO="$BUILD_DIR/brcmfmac.ko"
    FIRMWARE_SHA="$(sha256sum "$FIRMWARE_SRC" | awk '{print $1}')"
    MODULE_SHA="$(sha256sum "$MODULE_KO" | awk '{print $1}')"

    "$PAYLOAD/bin/install-experimental.sh" \
        --backup "$BACKUP" \
        --firmware "$FIRMWARE_SRC" \
        --firmware-sha256 "$FIRMWARE_SHA" \
        --module "$MODULE_SHA:$MODULE_KO" \
        --yes

    "$PAYLOAD/bin/confirm-ok.sh"
}

restore_stock() {
    if [ -x "$PAYLOAD/bin/restore-stock.sh" ]; then
        "$PAYLOAD/bin/restore-stock.sh" --backup "$BACKUP" --yes
    else
        log "restore-stock.sh not found; cannot restore stock automatically"
        exit 1
    fi
}

case "${1:-}" in
    install)
        install_system
        ;;
    remove)
        restore_stock
        ;;
    purge)
        rm -rf "$STATE_DIR" "$PAYLOAD"
        rm -f /usr/local/bin/mode-switch
        ;;
    *)
        log "Usage: $0 {install|remove|purge}"
        exit 1
        ;;
esac
