# nuwa-headless

KernelSU Next module (**v2.0.0**) for running **Xiaomi 13 Pro (`nuwa`, SM8550)** as a 24/7 **Android Headless Linux server** alongside [Droidspaces](https://github.com/ravindu644/Droidspaces-OSS) and [nuwa-crdroid12-droidspaces-kernel](https://github.com/thoitiettxl-cyber/nuwa-crdroid12-droidspaces-kernel).

Instead of flashing experimental mainline Linux (which sacrifices Qualcomm hardware charging bypass, vendor thermals, GPU/Turnip stability, and safe recovery on broken-screen devices), `nuwa-headless` keeps the Android 5.15 kernel + essential PID-1 vendor daemons intact while stopping the Android UI/Java/media stack (`zygote`, `surfaceflinger`, `audioserver`, `cameraserver`, `media*`, `vendor.sensor-notifier`) after boot and handing Wi-Fi 6 over to standalone `/vendor/bin/hw/wpa_supplicant`.

---

## Measured Impact

### Full Android vs Headless (`nuwa` 8 GB RAM, crDroid 12.12 + Droidspaces Ubuntu)

| Metric | Full Android | Headless (`nuwa-headless`) | Delta |
| --- | --- | --- | --- |
| `MemAvailable` | 3,989 MB | **4,929 MB** (~4.93 / 7.0 GiB) | **+940 MB** |
| `AnonPages` (private process RAM) | 1,170 MB | **614 MB** | **-556 MB (-47.5%)** |
| Android Java / UI / media processes | ~40+ (`system_server`, `systemui`, `launcher3`, `surfaceflinger`, …) | **0** | Stopped cleanly |
| Wi-Fi 6 (`802.11ax`, 5 GHz) | Android `WifiService` (AIDL) | Standalone `wpa_supplicant` (`nl80211`) | Disconnect → reconnect in **3s** |

### v1 → v2 Supervisor A/B Verification (same host, same kernel, same Droidspaces stack)

| Metric | v1.0.0 | v2.0.0 | Improvement |
| --- | --- | --- | --- |
| Watchdog total CPU (shell + children) | 0.419% of 1 core (8,622s sample) | **0.0655% of 1 core** (137s / 4 cycles) | **-84.4% (~6.4× lower)** |
| Watchdog child CPU | 0.381% of 1 core | **0.0364% of 1 core** | **-90.4% (>10× lower)** |
| Permanent `sleep` child process | 1 (`sleep 30`) | **0** (`mksh` FIFO `read -t`) | **-100%** |
| `status` file rewrites during steady state | Every 30s (`cat` + `mv`) | **0** (in-place builtin `heartbeat` only) | **-100% inode churn** |
| `ISensorManager` retry storm (`vendor.sensor-notifier`) | 714 / 2,000 logcat lines (~35.7%) | **0 / 1,492 logcat lines** | **-100% (≥100×)** |
| `wifi-keepalive.service` failures in headless | 100% failing every 1m (`exit=20`) | **0** (`Result=exec-condition`, auto-resumes in Android) | **-100% wasted calls** |
| Routing rule detection (`lookup wlan0` vs `1026`) | String mismatch (`exit=1`) | **Dynamic `/data/misc/net/rt_tables` + dual match (`yes`)** | Fixed |

---

## Architecture (v2.0.0)

`nuwa-headless v2` runs a **single-owner supervisor state machine** modeled on proven `mksh` FIFO + `flock` idioms (no extra runtime dependencies, no Python/database/HTTP daemon):

```text
ANDROID ──► PREFLIGHT ──► ENTERING ──(fail)──► RESTORING ──► ANDROID
                              │
                              ▼
                          HEADLESS ◄─────────┐
                              │              │ (local repair ok)
                              ▼              │
                          DEGRADED ──► RECOVERING ──(5x fail)──► RESTORING ──► ANDROID
```

### Key Safeguards & Design Principles
- **Single-owner state machine & FIFO IPC:** `ctl.sh` sends `on | off | disable | refresh | handoff-upgrade` over `/dev/nuwa-headless/{commands,reply}` FIFOs; only the lock-owning daemon (`flock -n 0 <&9` on `/dev/nuwa-headless/owner`) performs transitions. Zero-downtime daemon upgrades use `nuwa-headless handoff-upgrade`.
- **Owned-PID tracking:** Standalone `wpa_supplicant` is tracked via PID + `/proc/<pid>/comm` + `/proc/<pid>/stat` start time (PID-reuse safe, zero forks). Broad `pkill -f wpa_supplicant` is never used.
- **Dynamic routing & layered healthchecks:** Resolves the active Wi-Fi routing table from `/data/misc/net/rt_tables` (matching both `wlan0` and numeric ID), checks `wake_lock`, `ds-br0` bridge, `ip_forward`, owned `wpa_supplicant`, and gateway reachability separately, and repairs local layers before ever touching Android.
- **Boot grace period & circuit breaker:** Boots full Android first (`BOOT_DELAY_SEC=90`, interruptible via FIFO), verifies Droidspaces + Wi-Fi + `wake_lock` in `PREFLIGHT`, and caps automatic Android fallbacks to `MAX_FALLBACKS_PER_HOUR=3` using monotonic `/proc/uptime`.
- **Preserved hardware & GPU boundaries:** Never stops `netd` (`onrestart restart zygote`), `vendor.qti.hardware.display.composer-service` (`onrestart restart surfaceflinger`), `android.hardware.sensors-service.xiaomi-multihal`, Qualcomm thermal (`mi_thermald`), `adbd`, `droidspaces`, hardware bypass charging, or KGSL/Adreno 740 (`/dev/kgsl-3d0`, `/dev/dri/renderD128`, Turnip/Vulkan, `Xvfb`).
- **Hardware display panel power-off (`PANEL_POWER_OFF=1`):** When `surfaceflinger` stops, `vendor.qti.hardware.display.composer-service` performs a final `presentDisplay` during client teardown that wakes the AMOLED panel back to `dpms=On`. After headless entry or adoption (and on watchdog drift), `daemon.sh` runs the static HWC2 helper `panel-power off` (`IComposerClient::setPowerMode(0, OFF)` without registering callbacks) to send `DSI_CMD_SET_OFF`, switch `card0-DSI-1/dpms` to `Off`, and disable `display_panel_{vci,vddio,vddd}`. Panel control is non-fatal to Wi-Fi/headless stability, incurs 0 forks in the watchdog when `dpms=Off`, and resets `bl_power=0` before Android restore.
- **Zero-fork healthy loop:** Uses `mksh` builtins for `read -t` wait, monotonic `/proc/uptime`, `/sys/power/wake_lock`, `/sys/class/drm/card0-DSI-1/dpms`, `/sys/class/net/*/operstate`, `/proc/sys/net/ipv4/ip_forward`, and owned-PID liveness — leaving only a single `ping` fork per 30s tick.

---

## Repository Layout

```text
.
├── module/
│   ├── module.prop      # KernelSU Next / Magisk module metadata (v2.0.0)
│   ├── config.conf      # Validated configuration (timers, thresholds, subnet, wakelock, panel-off)
│   ├── service.sh       # Late-start boot hook (waits for sys.boot_completed=1)
│   ├── daemon.sh        # Single-owner FIFO supervisor, standalone Wi-Fi, panel power-off & watchdog
│   └── ctl.sh           # Controller (status | on | off | enable | disable | refresh | handoff-upgrade | panel-off | panel-on)
├── src/
│   └── panel-power.c    # Static ARM64 HWC2 `/dev/hwbinder` helper (`off | on | dump`)
├── cli/
│   └── nuwa-headless    # Thin Linux wrapper calling ctl.sh via android-bridge
├── systemd/
│   └── wifi-keepalive-override.conf  # Optional drop-in skipping Android `cmd wifi` while headless
└── scripts/
    ├── install.sh       # Direct installer (from Droidspaces container or Android root)
    ├── rollback.sh      # One-command full uninstall & Android restore
    └── build-zip.sh     # Packs module/ into a flashable KernelSU Next ZIP
```

---

## Installation

### Option A — From inside a Droidspaces Linux container (with `android-bridge`) or Android root shell

```sh
git clone https://github.com/thoitiettxl-cyber/nuwa-headless.git
cd nuwa-headless
./scripts/install.sh
```

If `/etc/systemd/system/wifi-keepalive.service` exists in the Linux container, `install.sh` also installs `/etc/systemd/system/wifi-keepalive.service.d/10-nuwa-headless.conf` so systemd cleanly skips Android `cmd wifi` calls while headless (`ExecCondition` on `/sys/power/wake_lock`) and automatically resumes them when full Android is restored.

### Option B — Flashable KernelSU Next ZIP

```sh
./scripts/build-zip.sh
# Flash dist/nuwa-headless-v2.0.0.zip in KernelSU Next Manager and reboot
```

---

## Usage

From the Linux container (`/usr/local/bin/nuwa-headless`) or directly on Android (`/data/adb/modules/nuwa-headless/ctl.sh`):

```sh
nuwa-headless status           # Show supervisor state, liveness age, layers, Wi-Fi, memory, recent logs
nuwa-headless on               # Enter headless mode now (sets ENABLED=1)
nuwa-headless off              # Restore full Android services & Wi-Fi (~15-25s)
nuwa-headless enable           # Enable automatic headless mode on boot
nuwa-headless disable          # Disable boot auto-headless and restore Android if headless
nuwa-headless refresh          # Force immediate healthcheck & status refresh via FIFO
nuwa-headless handoff-upgrade  # Zero-downtime supervisor restart preserving live headless Wi-Fi
nuwa-headless panel-off        # Power off primary display via HWC2 (headless only)
nuwa-headless panel-on         # Power on primary display via HWC2 and reset bl_power=0 (headless only)
```

### One-Command Rollback

```sh
./scripts/rollback.sh
```

---

## Configuration (`module/config.conf`)

| Key | Default | Description |
| --- | --- | --- |
| `ENABLED` | `1` | `1` to enable auto-headless on boot, `0` to stay in Android mode |
| `BOOT_DELAY_SEC` | `90` | Seconds after `sys.boot_completed=1` before entering headless (interruptible via FIFO) |
| `POLL_SEC` | `30` | Watchdog health-check interval (seconds) |
| `GW_FAIL_RECONNECT` | `2` | Consecutive gateway failures before local route check + `wpa_cli reconnect` |
| `GW_FAIL_FALLBACK` | `5` | Consecutive gateway failures before restoring full Android for Wi-Fi/DHCP recovery |
| `MAX_FALLBACKS_PER_HOUR` | `3` | Monotonic 1-hour circuit breaker before staying safely in full Android mode |
| `REQUIRE_DROIDSPACES` | `1` | `1` to verify `ds-br0` is `up` in `PREFLIGHT` before stopping Android |
| `CONTAINER_SUBNET` | `172.28.0.0/16` | Droidspaces NAT subnet verified in `ip rule` |
| `WAKELOCK_NAME` | `nuwa_headless` | Kernel wakelock written to `/sys/power/wake_lock` |
| `PANEL_POWER_OFF` | `1` | `1` to power off the physical panel (`dpms=Off`, panel rails disabled) via HWC2 while headless, `0` to leave display power untouched |

---

## Notes & Caveats

- Verified on **Xiaomi 13 Pro (`nuwa`)** running **crDroid 12.12 (Android 16)**, **KernelSU Next v3.4.0**, **Droidspaces v7.6.0**, and **`android-bridge` v1.2.0**.
- Reads the first WPA-PSK / WPA3-SAE entry from `WifiConfigStore.xml` on-device at runtime; credentials are never committed or logged (`/data/vendor/wifi/wpa/nuwa_headless.conf` is written with mode `0600` and SELinux context `u:object_r:wpa_data_file:s0`).
- **24/7 DHCP tip:** Android enables per-connection MAC randomization by default. If you configure a router DHCP reservation for long-term stability, switch the Wi-Fi network in Android to **Use device MAC** first.
- Android's `mksh` marks extra descriptors `FD_CLOEXEC` and returns exit code `1` on `read` when `/proc` sysctls lack a trailing newline; `daemon.sh` handles both explicitly (`flock -n 0 <&9`, value-checked `read`).
