# CardputerZero CYW43439 monitor mode

Monitor mode for the internal **CYW43439** WiFi chip on the M5Stack CardputerZero (Linux ARM64, kernel `6.18.60+rpt-rpi-v8`), based on [Nexmon](https://github.com/seemoo-lab/nexmon) and the [Epickitrolaz/czhax](https://github.com/Epickitrolaz/czhax) port (firmware 7.95.75).

> **Status:** MVP working. Native `iw` monitor mode, radiotap capture, and rollback/rescue validated.

## What's included

- `patches/` — monitor-mode patches, including the len-guard fix and the minimal `chanspec failed (-52)` teardown fix.
- `scripts/` — monitor on/off, stability test, backup/restore/rollback, install, rescue and build helpers.
- `docs/BUILD.md` — how to rebuild the firmware/module reproducibly.
- `docs/proyecto/modo-monitor-cyw43439/` — project plan, security/rollback notes, reports F1–F10 and evidence.

## Target hardware/firmware

- M5Stack CardputerZero, Debian 13, kernel `6.18.60+rpt-rpi-v8` aarch64.
- Chip: BCM43439 / CYW43439, SDIO `04B4:BD3D`, stock firmware `7.95.75 (0a0104c CY)`.
- **Not** for ESP32-S3.

## Quick usage (on the target)

1. Back up the stock firmware/modules (see `scripts/backup-stock.sh`).
2. Build or verify the patched firmware/module (see `docs/BUILD.md`).
3. Install with watchdog/rollback (`scripts/arm-rollback.sh`, `scripts/install-experimental.sh`).
4. Enable monitor mode:

```bash
sudo /opt/modo-monitor/bin/monitor-on.sh wlan0 6
sudo tcpdump -i wlan0 -c 20 -w /tmp/cap.pcap
sudo /opt/modo-monitor/bin/monitor-off.sh wlan0 "YOUR_SSID"
```

> Note: tcpdump may report `EN10MB` link type, but the payload is valid radiotap+802.11.

## Stability test

```bash
sudo bash scripts/monitor-stability-test.sh --cycles 10 --channel 6 --capture-secs 10 --yes
```

## Credits

- [Nexmon](https://github.com/seemoo-lab/nexmon) (GPL-3.0) — firmware patching framework.
- [Epickitrolaz/czhax](https://github.com/Epickitrolaz/czhax) — Nexmon 7.95.75 port for CYW43439 on Cardputer/SDIO (base of this work).

## License

- Scripts and documentation in this repo: MIT (`LICENSE`), unless noted otherwise.
- Patches derived from Nexmon/czhax code are compatible with GPL-3.0; check upstream licensing before redistributing binaries.
- No proprietary firmware blobs are distributed in this repository.