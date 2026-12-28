# Youdao SpaceOne (`Y03` / `YDPX7-5`) Hardware, Stock IME Failure & Adaptation RE

This document archives verified hardware discovery, firmware `5.4.1` reverse-engineering findings, a live stock IME (`IM_PANEL`) failure post-mortem, and an OpenFalcon adaptation checklist for the **Youdao SpaceOne 全面屏答疑词典笔 (`RK3562 Y03 LP4 V10 Board`)**.

> **Privacy note**: All per-device identifiers (SN, IMEI, ICCID, MAC, Wi-Fi config, account/user files) are redacted or excluded. Raw binaries, `.i64` caches, and recon dumps remain strictly under git-ignored `build/`.

---

## 1. Device Identity & Firmware Baseline

| Field | Value |
| :--- | :--- |
| Marketing Name | 有道 SpaceOne 全面屏答疑词典笔 |
| Model / Client | `YDPX7-5` / `y03` |
| Platform ID / Theme | `y03_platform` / `theme-y03` |
| SKU | `OVERHEAD_Y03WG_SKU_CHN_PLUS` |
| Device Tree Model | `Rockchip RK3562 Y03 LP4 V10 Board` (`rockchip,rk3562-y03-v10`) |
| SoC / CPU | Rockchip RK3562, 4× Cortex-A53 (`0xd03`) |
| Stock Firmware | `5.4.1` (Buildroot `2021.11`, `rockchip_rk3562_y03_defconfig`, `Mon Aug 18 12:08:05 CST 2025`) |
| Kernel | Linux `5.10.160 #18` (`rk3562_linux_y03_defconfig`), `aarch64` |
| Userspace ABI | `glibc 2.36`, `GLIBCXX_3.4.29`, `CXXABI_1.3.13` |
| RAM / Swap | `1015172 kB` RAM + `1048572 kB` swap |
| Storage | 64 GB eMMC (`/` `erofs` `mmcblk0p9` / `system_a`, `system_b` `mmcblk0p10`, `/userdata` `mmcblk0p11` 256M, `/systemdata` `mmcblk0p12` 512M with `/userdata/miniapp -> /systemdata/miniapp`, `/userdisk` `mmcblk0p13` ~51G) |
| Key Partitions | `uboot_{a,b}` (`p1,p2`), `trust_{a,b}` (`p3,p4`), `misc` (`p5`), `boot_{a,b}` (`p6,p7` 32M each), `recovery` (`p8` 64M) |

*(Note: `BUILD_INFO` confirms internal build paths under `/build/hardware/workspace/Y03_Package/`.)*

---

## 2. Hardware & BSP Matrix

### 2.1 Display, GPU & Media

| Subsystem | Observed State / Path | Adaptation Notes |
| :--- | :--- | :--- |
| DRM Connector | `card0-DSI-1`: `connected`, `enabled`, `dpms=On`, `modes=568x1210` | **Full-screen portrait (`568x1210`, `stripMode: false`)**. `card0-Writeback-1` disabled. |
| Stock `cfg.json` | `width=568, height=1210, xoffset=0, yoffset=0, bpp=32, direction=0, video_direction=270, tp_direction=0, tp_xoffset=0, tp_yoffset=0, fps_max=60` | Note: `recon`'s auto-generated `draft_profile.json` wrongly guessed `stripMode: true` and `surfaceWidth: 800`. |
| Framebuffer / Weston | **No `/dev/fb*` devices.** `/etc/xdg/weston/weston.ini` sets `name=DSI-1`, `transform=rotate-90`, but **no Weston runs at boot** (`weston_running: false`). | Stock `miniapp` uses `DRMNativeWindow` direct DRM scanout. OpenFalcon uses self-managed Weston (same pattern as `y02_1_platform`). |
| GPU DT & Device | `/sys/bus/platform/devices/ff320000.gpu` (`arm,mali-bifrost`, `status=okay`), `/dev/mali0` present at boot (built-in driver, no `.ko` needed). | `devfreq/ff320000.gpu`: `simple_ondemand`, `300..700 MHz`. `npu` (`ff300000.npu`): `300..800 MHz`. `dmc`: `performance`, `324..1272 MHz`. |
| Userspace Mali | `/usr/lib/libmali-bifrost-g52-g13p0-wayland-gbm.so` (`42M`, symlinked from `libmali.so.1`) + `libwayland-*.so.0.21.0`. | Reuses firmware `g13p0` Mali library (same userspace path as `y02_1_platform`). |
| VPU / RGA / DMA-Heap | `/dev/mpp_service` and `/dev/rga` present. **`/dev/dma_heap` does not exist at boot.** | Verify on real hardware whether `pen_system_heap.ko` is needed or conflicts with `rkmpp` (see `x7-drm-zpos-mpp-dmaheap-and-video-routing-re.md`). |
| Backlight | `/sys/class/backlight/dcs-backlight/{brightness,actual_brightness,max_brightness,bl_power}` (`type=raw`, `max_brightness=255`, sampled `85`). | **Differs from X7P/P6's `/sys/class/backlight/backlight`!** Must configure `dcs-backlight` explicitly. |

### 2.2 Input Devices (`hal_key_config.json`: `RK3562_Y03_V0`)

| Device | Event Node / Path | Capabilities & Keycodes |
| :--- | :--- | :--- |
| `hyn_ts` | `/dev/input/by-path/hyn_ts -> /dev/input/event4` | `hynitron_touch.ko` (`i2c-1/1-001a`), `PROP=2`, `EV=b`, `KEY=420`, `ABS=665800000000000`, `tp_direction=0`, `tp_xoffset=0`, `tp_yoffset=0` |
| `rk805 pwrkey` | `event0` | `KEY_POWER` (`116`) |
| `gpio-keys` | `event3` | Home (`102`), `SW=420` (sliding camera Hall switches: `hall_key_top_code=10`, `hall_key_bottom_code=5`) |
| `led_control` | `event2` | Pen tip switch (`134`) |
| `Typec_Headphone` | `event5` | `SW=4` (headset detect) |
| `gsensor_{wakeup,xyz,orient}` | `event6`, `event7`, `event8` | `gs_da267` on `i2c-2/2-0026` |
| `lcd_gamma` / `fake-keys` | `event1` / `event9` | Misc platform input |

### 2.3 Audio (`youdao_hal_audio_config.json`: `RK3562_Y03_V0`)

- **Card 0 (`rockchip-aw883xx`)**: speaker playback (`hw:0,0`); `Master Playback Volume` (`numid=55`, `0..255`, `-46.08..-0.18 dB`, `resolution=256`). Note `youdao_hal_audio_config.json` lists `mic_card_id="0"`, `speaker_card_id="0"`, `speaker_vol_ctl_numid="55"`, `analog_*_vol_ctl_numid="51"`.
- **Card 1 (`rockchip,pdm-rk817codec-adc`)**: PDM capture (`Capture MIC Path`: `MIC OFF` / `Main Mic` / `Hands Free Mic` / `BT Sco Mic`; `Playback Path`). `/etc/asound.conf` routes `hook_capture_ctrl` → `hw:1,0` and `speaker` → `spk_softvol` → `hw:0,0` (48 kHz `speexrate`).
- **Card 2 (USB Audio)**: digital headset (`tc_digital` → `plughw:2,0`, `digital_headset_verify_path: /sys/class/sound/card2`).

### 2.4 Power, Thermal, Fonts & Extra Peripherals

- **Power Supply / Thermal**: `power_supply/{ac,battery,usb}` (`rk817-bat`, `fcc=1700`), `thermal_zone0` (`soc-thermal`), `thermal_zone1` (`battery`).
- **Extra Peripherals**:
  - 4G LTE modem (`LteMgr -s 9600 -w 15 -d /dev/ttyACM0`, exposed via `JSLteProxy` & `JSGlobalProxy`).
  - Dual cameras (`gc08a8` + `dw9714` + `rkaiq_3A_server`, exposed via `JSHeadCameraProxy` & `JSCameraProxy`).
  - CUPS printing (`cupsd`, `cups-browsed`), Wi-Fi/BT (`bes2600`, `hciattach /dev/ttyS1 bes`).
  - `pm-guard` not present/running.
- **Fonts**:
  - `/etc/miniapp/resources/fonts/fonts.xml`: default `PuHuiTi` (`Alibaba-PuHuiTi-Regular.otf`); maps `Nunito Sans` / `Poppins` / `OPPOSans` → `HarmonyOS Sans SC`.
  - `/oem/secondary/etc/miniapp/resources/fonts/` (`~86M`): adds `HarmonyOS Sans SC`, `Noto Sans SC`, `STXihei_CP`, `NotoSans-Regular`, `Castoro`, `falcon-icons.ttf`, etc.
- **Registry Roots**: `/etc/miniapp/resources/local_packages.json`, `/oem/secondary/etc/miniapp/resources/local_packages.json`, `/etc/miniapp/resources/local_packages_thirdparty.json`, `/systemdata/miniapp/data/mini_app/pkg/packages.json` (symlinked from `/userdata/miniapp/...`).
- **Stock `defconfig.conf` defaults**: `bt=0`, `wifi=1`, `gs_en=0`, `bright_time=60`, `brightness=30`, `spk_volume=80`, `raise_pen_scan_en=1`.

---

## 3. Stock IME (`8001666679481944`) Failure Post-Mortem

### 3.1 Root Cause

1. **One-shot lookup in `libfalcon.so`**: `greenui::InputMethodImpl::ensurePanel()` runs **once per `miniapp` process** (guarded by a static byte flag) and queries `PackageManager::getPackageByCategory("IM_PANEL", &pkgInfo)` against `/systemdata/miniapp/data/mini_app/pkg/packages.json` (skipping entries with flag bit `0x1000`). If no package matches `"IM_PANEL"`, it logs:
   ```text
   No IM panel app in local_packages.json, im not support.
   ```
   and permanently leaves `greenui::_im_panel = nullptr` for the lifetime of the process.
2. **Third-party installer mutated category**: A third-party Rime package (`8001687764241402`, `"万象词库(Rime)"`) had changed `8001666679481944` (`"有道输入法"`)'s `"category"` from `"IM_PANEL"` to `"IM_PANEL_DICT"`.
3. **Why factory reset did not fix it**: `factory_and_clear` clears `/userdisk/*` but preserves `/systemdata/miniapp/data/mini_app/pkg/packages.json`, leaving zero `"IM_PANEL"` packages.
4. **Why Wi-Fi setup still popped up a keyboard**: Legacy `Global.startTextEdit` → `requestIMAppShow` (used by Home `8080222437664451` during OOB Wi-Fi setup) hardcodes appid `8001666679481944`, bypassing the `"IM_PANEL"` category lookup.
5. **Why reinstalling the `.amr` failed to self-heal**: The user reinstalled a cross-firmware `v3.14.1` (`otaVersion: "5.14.1"`) `.amr` via `AMR 安装器` (`8001927463581733`). Because its `manifest.json` omits `props.Category`, `IotPackageManager::executeInstallPackage()` keeps `v75` empty and preserves `oldPkg.category = "IM_PANEL_DICT"` on upgrade. Moreover, leaving version `"3.14.1"` would block future official `3.4.x` updates (`versionCompare("3.14.1", "3.4.x") > 0`).

### 3.2 Repair Applied & Log Verification

- Backed up `/systemdata/miniapp/data/mini_app/pkg/packages.json` to `/tmp/packages.json.before_of_fix.bak`.
- Unpacked stock factory preset `/oem/secondary/etc/miniapp/resources/presetpkgs/8001666679481944.amr` (`version: "3.4.0"`, `otaVersion: "5.4.0"`, pure JS/PNG) into slot `b/` (`/userdisk/secondary/miniapp/data/mini_app/pkg/8001666679481944/b/`).
- Patched only entry `8001666679481944` in `packages.json` (`total = 66` unchanged): `category: "IM_PANEL"`, `flag: 3`, `b: true`, `version: "3.4.0"`, `installPath`/`packageDir` pointing to slot `b/`. Uploaded atomically (`0644`), ran `sync`, reset `/tmp/app_crash_count` to `0`, and restarted `miniapp`.
- Post-restart live log (`DictPen_20261227_233843.log`) confirmed:
  - `AppLifecycle->appCreated` for `8001666679481944`
  - `No IM panel` occurrences dropped to **`0`**
  - `SecondaryStartupReady` reached; `APP_UPD` checks `3.4.0` cleanly (`no updates, rbCode: 407`)
  - *(Note: `youdao-im===themeName` / `im===created====finished` are emitted lazily when a user opens an input box.)*

### 3.3 Recommended OpenFalcon / `of-agent` Guard

When adding Y03 (or general stock-IME self-heal) to `of-agent`:
- Inspect `packages.json` for a unique `"category": "IM_PANEL"` entry (without bit `0x1000`); warn/offer repair if `8001666679481944` was rewritten to `"IM_PANEL_DICT"` or another non-`IM_PANEL` value, especially after third-party IME/Rime installers.

---

## 4. Y03 `5.4.1` IDA Pro 9.3 Findings

### 4.1 `libfalcon.so` (`build/ida-cache/y03_541_libfalcon.i64`)

| Symbol | Address | Key Observation |
| :--- | :--- | :--- |
| `greenui::InputMethodImpl::ensurePanel(void)` | `0x301350` | Guarded by static `byte_A3B5E8`; calls `PackageManager` vtable `+64` (`getPackageByCategory("IM_PANEL", ...)`); logs `"No IM panel app in local_packages.json, im not support.\n"` on miss. |
| `JQuick::IotPackageManager::getPackageByCategory` | `0x6249e0` | Scans RB-tree for matching `category` and skips entries where `(*(uint32_t*)(node + 328) & 0x1000) != 0`. |
| `JQuick::IotPackageManager::executeInstallPackage` | `0x62a600` | Reads `props` → `Category` only if `props` JSON type == `5` (object); if absent, `v75` stays empty and cannot overwrite a corrupted `oldPkg.category`. |
| `greenui::DRMNativeWindow::init(void)` | `0x2cc5d0` | Calls `NativeWindow::init`, then spawns detached `WinInputLoop` thread (`0x2000` stack) executing `greenui::winInputLoop`. |
| `greenui::DRMNativeWindow::processDirtyRect` | `0x2cc8a0` | Retains the same ping-pong dirty-rect union state machine documented in `display-rendering-weston-and-greenui-re.md`. |
| `falcon::FalconPage::checkRotation(void)` | `0x3386b0` | Reads `page_rotation_sku` and `page_rotation` from page props — critical for Y03's native portrait `568x1210` screen where individual pages may request rotated layout. |
| `JQuick::gst::VideoPlayer::prepare(void)` | `0x31b050` | Reads `video_direction` (`270` in Y03 `cfg.json`). |

Also confirmed present: `DRMNativeWindow::software_rotate`, `im::FalconIMPanel::*`, `im::FalconIMApp::*`, `greenui::_tp_direction`, `greenui::_im_panel`, and `/oem/secondary/etc/miniapp/{resources/presetpkgs/,resources/local_packages.json,jsapis/,resources/fonts/}`.

### 4.2 Split JSAPI Libraries (`5.4.1`)

Unlike older firmwares where most JSAPIs lived together in `libjsapi_export.so`, Y03 `5.4.1` splits them sharply:

- **`/etc/miniapp/jsapis/libjsapi_export_core.so`** (`1,124,264` B — `y03_541_libjsapi_export_core.i64`):
  - Houses core proxies: `JSGlobalProxy` (`startTextEdit`, `closeTextEdit`, `clearTextEditContent`, `sendTextEditFinishedSignal`, `sendApolloTextEditClosedSignal`, `closeIMApp`, `getHallDownState`, `themeName`, `keepScreenOn`, `isSurpportCamera`, `notifyHeadCameraViewStatus`, `requestLte*`), `JSButtonEventModuleProxy` (`onHallTop`, `onHallBottom`, `onHeadCameraPreviewButton*`), `JSBrightnessProxy::keepScreenOn`, `JSHeadCameraProxy`, `JSLteProxy`, `JSLogManagerProxy`, and `JSystemInfoProxy::{getHandedness,setHandedness}`.
  - Internal source path: `/build/hardware/workspace/Y03_Package/app/yd-dictpen-haasui/jsapi/core/...`.
- **`/oem/secondary/etc/miniapp/jsapis/libjsapi_export.so`** (`575,416` B — `y03_541_libjsapi_export.i64`):
  - Houses 11 product/media proxies (25 init funcs incl. trampolines): `JBatteryInfoProxy`, `JSCVPlayerProxy`, `JSCameraProxy`, `JSOtaProxy`, `JSPinnessProxy`, `JSProxy`, `JSResourceProxy`, `JSStreamTTSProxy`, `JSUploadAppLogProxy`, `JSVideoPlayerProxy`, `JScreenCastProxy`.
  - Modules: `camera`, `screencast`, `batteryInfo`, `pin`, `vhuman`, `vhumanonline`, `streamtts`, `ota`, `resource`, `uploadapplog`, `cvplayer`, `videoplayer`.

---

## 5. OpenFalcon Adaptation Checklist (`x7p-stock` Shared Flavor)

1. **Flavor reuse**: Target **`x7p-stock`** (`aarch64`, `glibc <= 2.36`). Use self-managed Weston reusing firmware `/usr/lib/libmali.so.1` (`g13p0`, same topology as `y02_1_platform`). Confirm on real hardware whether `pen_system_heap.ko` is needed or should be skipped because `/dev/dma_heap` is absent at boot.
2. **New profile** `openfalcon/profiles/youdao-spaceone-stock.json`:
   - `boardId: "youdao-spaceone"`, `platformId: "y03_platform"`, `fallbackSku: "OVERHEAD_Y03WG_SKU_CHN_PLUS"`
   - `screen`: `width: 568, height: 1210, xOffset: 0, yOffset: 0, stripMode: false`
   - `display`: `drmDevice: "/dev/dri/card0", touchDevice: "/dev/input/by-path/hyn_ts", tpDirection: 0, tpXOffset: 0, tpYOffset: 0, bpp: 32`
   - `backlightPath: "/sys/class/backlight/dcs-backlight/brightness"` (max `255`)
   - `audio`: speaker card `0` (`Master Playback Volume`, `numid=55`), capture card `1` (`Capture MIC Path` = `Main Mic`)
   - `storage.stockJsapiLibs`: keep `/etc/miniapp/jsapis/libjsapi_export_core.so` and `/oem/secondary/etc/miniapp/jsapis/libjsapi_export.so`
   - `storage.packageRegistryFiles`: include `/systemdata/miniapp/data/mini_app/pkg/packages.json` (or `/userdata/miniapp/...` symlink)
3. **Model detection**: Update `openfalcon/src/platform/device_profile.cpp` (`kKnownYoudaoModels` and `inferModelFromSkuAndScreenWithDt`) to recognize `"y03"` / `"Y03"` / `YDPX7-5`.
4. **OTA & CLI presets**: Add `youdao-spaceone` / `y03_platform` to `openfalcon-hub/scripts/publish-ota.sh` (`x7p-stock` routing) and `openfalcon-sdk/packages/cli/src/presets.ts`.
5. **UI & Peripherals**:
   - Ensure `openpen-home` and `openfalcon-sysui` support full-screen portrait `568x1210` (`stripMode: false`) and `page_rotation` / `video_direction=270` semantics where applicable.
   - Handle sliding camera Hall switch events (`gpio-keys` `SW=420`, codes `10`/`5`) and optional `JSHeadCameraProxy` / `JSLteProxy` stubs.

---

## 6. Local Cached Artifacts (Git-Ignored under `build/`)

| Path | Contents |
| :--- | :--- |
| `build/re-bins/y03/` | `miniapp`, `miniapp_cli`, `hal-screen`, `libydhal_devices.so`, `libjsapi_export.so`, `libjsapi_export_core.so`, `libfalcon.so`, and `configs/` (static `/etc`, `/oem/secondary/etc`, `/usr/configs` snapshot) |
| `build/ida-cache/y03_541_libfalcon.i64` | `138M` IDA Pro 9.3 cache of Y03 `5.4.1` `libfalcon.so` |
| `build/ida-cache/y03_541_libjsapi_export_core.i64` | `16M` IDA Pro 9.3 cache of `libjsapi_export_core.so` |
| `build/ida-cache/y03_541_libjsapi_export.i64` | `8.4M` IDA Pro 9.3 cache of `libjsapi_export.so` |
| `build/re-dumps/recon-y03-3W7J87/` | Sanitized `recon.json`, `draft_profile.json`, `stock_etc/` |
| `build/re-dumps/y03_spaceone_hw_probe.txt` | `796`-line hardware/BSP/ALSA/input/fonts probe |
| `build/re-dumps/y03_541_ida_probe.txt` | `idalib` probe output for `libjsapi_export_core.so`, `libfalcon.so`, and `libjsapi_export.so` |
