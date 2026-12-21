#!/bin/sh
set -e

PACKAGE=cardputer-cyw43439-monitor
PAYLOAD=/opt/modo-monitor
NEXMON_FW="$PAYLOAD/nexmon/firmware/cyfmac43439-sdio.bin"
NEXMON_MOD="$PAYLOAD/nexmon/modules/brcmfmac.ko.xz"
STOCK_FW="$PAYLOAD/stock/firmware/cyfmac43439-sdio.bin"
STOCK_MOD="$PAYLOAD/stock/modules/brcmfmac.ko.xz"
KVER="$(uname -r)"
MODULE_DIR="/lib/modules/$KVER/kernel/drivers/net/wireless/broadcom/brcm80211/brcmfmac"
MODULE_TARGET="$MODULE_DIR/brcmfmac.ko.xz"
FIRMWARE_TARGET="/lib/firmware/cypress/cyfmac43439-sdio.bin"
STATE_DIR="/var/lib/$PACKAGE"

log() { printf '%s\n' "$*" >&2; }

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
    install -d -m 0755 "$(dirname "$MODULE_TARGET")"
    install -m 0644 "$NEXMON_FW" "$FIRMWARE_TARGET"
    install -m 0644 "$NEXMON_MOD" "$MODULE_TARGET"
    if [ -x "$PAYLOAD/bin/mode-switch.sh" ]; then
        ln -sfn /opt/modo-monitor/bin/mode-switch.sh /usr/local/bin/mode-switch
    fi
    depmod "$KVER"
    reload_brcmfmac
}

restore_stock() {
    install -d -m 0755 "$(dirname "$MODULE_TARGET")"
    install -m 0644 "$STOCK_FW" "$FIRMWARE_TARGET"
    install -m 0644 "$STOCK_MOD" "$MODULE_TARGET"
    rm -f /usr/local/bin/mode-switch
    depmod "$KVER"
    reload_brcmfmac
}

case "${1:-}" in
    install)
        install_system
        ;;
    remove)
        restore_stock
        ;;
    purge)
        rm -rf "$STATE_DIR" /opt/modo-monitor
        rm -f /usr/local/bin/mode-switch
        ;;
    *)
        log "Usage: $0 {install|remove|purge}"
        exit 1
        ;;
esac