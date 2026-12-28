# nuwa-headless

KernelSU Next module for running **Xiaomi 13 Pro (`nuwa`, SM8550)** as a 24/7 **Android Headless Linux server** (e.g., alongside [Droidspaces](https://github.com/ravindu644/Droidspaces-OSS) and [nuwa-crdroid12-droidspaces-kernel](https://github.com/thoitiettxl-cyber/nuwa-crdroid12-droidspaces-kernel)).

Instead of flashing experimental mainline Linux (which sacrifices Qualcomm hardware charging bypass, vendor thermals, and safe recovery on broken-screen devices), `nuwa-headless` keeps the Android 5.15 kernel + PID-1 vendor daemons intact while stopping the entire Android UI/Java/media stack (`zygote`, `surfaceflinger`, `audioserver`, `cameraserver`, `media*`) after boot and handing Wi-Fi 6 over to standalone `/vendor/bin/hw/wpa_supplicant`.

---

## Measured Impact (Xiaomi 13 Pro 8 GB RAM, crDroid 12.12 + Droidspaces Ubuntu)

| Metric | Full Android | Headless (`nuwa-headless`) | Delta |
| --- | --- | --- | --- |
| `MemAvailable` | 3,989 MB | **4,929 MB** (~4.93 / 7.0 GiB) | **+940 MB** |
| `AnonPages` (private process RAM) | 1,170 MB | **614 MB** | **-556 MB (-47.5%)** |
| Android Java / UI / media processes | ~40+ (`system_server`, `systemui`, `launcher3`, `surfaceflinger`, …) | **0** | Stopped cleanly |
| Wi-Fi 6 (`802.11ax`, 5 GHz) | Android `WifiService` (AIDL) | Standalone `wpa_supplicant` (`nl80211`) | Disconnect → reconnect in **3s** |
| Core daemons kept alive | All | `droidspaces`, `netd`, `cnss-daemon`, `adbd`, `mi_thermald`, `android-bridge`, bypass-charge | Unchanged |

---

## How It Works

1. **Boot grace period (`BOOT_DELAY_SEC=90`):** After reboot, Android boots normally first so Wi-Fi associates, obtains DHCP, and Droidspaces / Tailscale / SSH come online.
2. **Pre-flight checks:** Reads the active Wi-Fi credentials dynamically from `/data/misc/apexdata/com.android.wifi/WifiConfigStore.xml` on device (written to `/data/vendor/wifi/wpa/nuwa_headless.conf` with `0600 wifi:wifi` and SELinux context `u:object_r:wpa_data_file:s0`), snapshots `wlan0` IPv4 CIDR + gateway + routing table `1026`, verifies gateway ping, and acquires a kernel wakelock (`/sys/power/wake_lock` → `nuwa_headless`) so the SoC never suspends to RAM after `PowerManagerService` stops.
3. **Ordered service stop:** Stops `zygote` first, then Android's AIDL `wpa_supplicant`, `surfaceflinger`, `audioserver`, `cameraserver`, `media`, `mediaextractor`, `mediametrics`, `media.swcodec`, and `wifidisplayhalservice`. `netd` is never restarted (restarting `netd` triggers `zygote` restart and disrupts Droidspaces `table 1026` routing).
4. **Standalone Wi-Fi 6 handoff:** Launches `/vendor/bin/hw/wpa_supplicant -B -i wlan0 -D nl80211 -c /data/vendor/wifi/wpa/nuwa_headless.conf`, triggers association via `/vendor/bin/wpa_cli`, re-applies `wlan0` IPv4 address + `table 1026` / `main` routes + `from 172.28.0.0/16 lookup 1026` rule, and verifies gateway ping. If entry fails, it **immediately rolls back** to full Android.
5. **Continuous self-healing watchdog (`POLL_SEC=30`):**
   - Keeps `/sys/power/wake_lock` held.
   - Pings gateway every 30s.
   - After `GW_FAIL_RECONNECT=2` consecutive failures (60s): re-applies routes and triggers `wpa_cli reconnect` (or restarts standalone `wpa_supplicant`).
   - After `GW_FAIL_FALLBACK=5` consecutive failures (~150s, e.g., expired DHCP lease or router change): automatically restores full Android (`surfaceflinger` + media + `zygote`) to recover Wi-Fi/DHCP, then re-enters headless mode once healthy.
   - **Circuit breaker (`MAX_FALLBACKS_PER_HOUR=3`):** If fallback triggers 3 times within an hour (or the router remains unreachable), stays safely in full Android mode to avoid flapping.

---

## Repository Layout

```text
.
├── module/
│   ├── module.prop      # KernelSU Next / Magisk module metadata
│   ├── config.conf      # Tunable timers, thresholds, wakelock name
│   ├── service.sh       # Late-start boot hook (waits for sys.boot_completed=1)
│   ├── daemon.sh        # Headless transition, standalone Wi-Fi & watchdog daemon
│   └── ctl.sh           # Controller (status | on | off | enable | disable)
├── cli/
│   └── nuwa-headless    # Thin Linux wrapper calling ctl.sh via android-bridge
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

### Option B — Flashable KernelSU Next ZIP

```sh
./scripts/build-zip.sh
# Flash dist/nuwa-headless-v1.0.0.zip in KernelSU Next Manager and reboot
```

---

## Usage

From the Linux container (via `/usr/local/bin/nuwa-headless`) or directly on Android (`/data/adb/modules/nuwa-headless/ctl.sh`):

```sh
nuwa-headless status    # Show daemon state, services, Wi-Fi link, wakelock, memory, recent logs
nuwa-headless on        # Enter headless mode now (and set ENABLED=1)
nuwa-headless off       # Restore full Android services & Wi-Fi (~15-25s)
nuwa-headless enable    # Enable automatic headless mode on boot
nuwa-headless disable   # Disable boot auto-headless and restore Android if currently headless
```

### One-Command Rollback

```sh
./scripts/rollback.sh
```

Removes `/data/adb/modules/nuwa-headless`, cleans up `/data/vendor/wifi/wpa/nuwa_headless.conf`, releases `wake_lock`, and restarts all Android services.

---

## Configuration (`module/config.conf`)

| Key | Default | Description |
| --- | --- | --- |
| `ENABLED` | `1` | `1` to enable auto-headless on boot, `0` to stay in Android mode |
| `BOOT_DELAY_SEC` | `90` | Seconds after `sys.boot_completed=1` before switching to headless |
| `POLL_SEC` | `30` | Watchdog gateway health-check interval (seconds) |
| `GW_FAIL_RECONNECT` | `2` | Consecutive failed checks before triggering `wpa_cli reconnect` |
| `GW_FAIL_FALLBACK` | `5` | Consecutive failed checks before falling back to full Android |
| `MAX_FALLBACKS_PER_HOUR` | `3` | Circuit-breaker limit before staying in full Android mode |
| `WAKELOCK_NAME` | `nuwa_headless` | Name written to `/sys/power/wake_lock` |

---

## Notes & Caveats

- Built and verified on **Xiaomi 13 Pro (`nuwa`)** running **crDroid 12.12 (Android 16)**, **KernelSU Next v3.4.0**, **Droidspaces v7.6.0**, and **`android-bridge` v1.2.0**.
- Currently reads the first WPA-PSK / WPA3-SAE entry from `WifiConfigStore.xml`. Enterprise (802.1X) networks are not handled.
- Android's `mksh` sets `FD_CLOEXEC` on descriptors > 2, so `daemon.sh` and `ctl.sh` intentionally invoke Toybox `flock` via `flock -n 0 <&9`.
- Credentials are never committed or logged; `/data/vendor/wifi/wpa/nuwa_headless.conf` is generated on-device at runtime with mode `0600`.
