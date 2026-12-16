# Youdao X7 Pro Long-Battery Edition (`Y02-1`) Hardware, Touch & Sidecar RE Archive

Verified against live device telemetry (`SA-X7NUU6P2`, `y02_1_platform`), pulled stock binaries (`/build/re-bins/x7p-longbat/`), cached syslibs (`/build/newpen-stock-cache/`), and headless IDA Pro 9.3 (`idat`) Hex-Rays dumps (`/build/re-dumps/x7p_y02_1_*.txt`).

---

## 1. Standard X7 Pro (`Y02`) vs Long-Battery X7 Pro (`Y02-1`) Comparison Matrix

| Item | Standard X7 Pro (`Y02`) | Long-Battery X7 Pro (`Y02-1`) |
| --- | --- | --- |
| Device Tree Model | RK3562 Y02 | `Rockchip RK3562 Y02-1 LP4 V10 Board` |
| `get_pcba_version` | `RK3562_Y02_V0` | `RK3562_Y02-1_V0` |
| Stock Platform ID | `popcorn_platform` | `y02_1_platform` |
| Stock SKU | `OVERHEAD_Y02_SKU_CHN_PLUS` | `OVERHEAD_Y02-1_SKU_CHN_PLUS` |
| `youdao_get_platform_version()` | `—` (`Y02`) | `37` (`0x25`, verified in `libydhal_devices.so` screen switch) |
| Kernel Build | `5.10.160 #18` | `5.10.160 #24 SMP` (`rk3562_linux_y02-1_defconfig`, Buildroot 2021.11) |
| Firmware Build | `4.9.9` | `Tue Jun 2 2026` (`BUILD_INFO` / `/build/hardware/workspace/Y02-1_Package`) |
| Panel / DRM / Display | `936x280`, rot `270`, DSI-1 | `936x280`, rot `270`, `panel id = 6`, DSI `792 x 1 Mbps` |
| Stock Mali Userspace | Absent from `/usr/lib/` (uses `x7p-gpu-runtime`) | Present: `/usr/lib/libmali.so.1.9.0` (`libmali-bifrost-g52-g13p0-wayland-gbm.so`) + `/usr/lib/libmali_hook.so.1.9.0` |
| Battery / Fuel Gauge | RK817 PMIC | `rk817-bat` (`fcc = 1522` mAh reported in dmesg) |
| Touch Controller | `/dev/input/by-path/sitronix_ts_spi` | `/dev/input/by-path/sitronix_ts_spi` -> `/dev/input/event4` |
| Touch Firmware | `—` | `Firmware version: 02` / `Firmware revision: 01.01.01.07` |
| Idle Daemon Policy (`/etc/input-event-daemon.conf`) | `570s / 600s / 1200s` | `570s = hal-screen down`, `600s = len_onoff.sh off; hal-screen off; freq_adj low`, `1200s = system_sleep_wakeup` |
| App Package Root | `/userdisk/miniapp/...` | `/userdisk/secondary/miniapp/data/mini_app/pkg` |

> **Variant Isolation Rule**: Standard X7P (`popcorn_platform`, `#18`) and Long-Battery X7P (`y02_1_platform`, `#24`) have different kernels and firmware Mali stacks (`x7p-gpu-runtime` vs stock `g13p0` `libmali.so.1`). Keep `wl_cairo_window.cpp` Mali selection (`useFirmwareMali`) and any `Y02-1`-specific handling strictly gated by runtime hardware detection / platform ID.

---

## 2. Touchscreen (`sitronix_ts_spi`) Evdev Geometry & Live Multi-Slot Behavior

Observed via `evtest /dev/input/event4` and `/sys/devices/platform/ff220000.spi/spi_master/spi0/spi0.0/sitronix_ts_spi.0/`:

- **Input node**: `sitronix_ts_spi` (`Bus=001c`, SPI0 CS0 `ff220000.spi`).
- **Supported events**: `EV_SYN`, `EV_KEY` (`BTN_TOUCH` = `330`, plus wake/gesture keys), `EV_ABS`:
  - `ABS_MT_SLOT` (`47`): `Min = 0, Max = 1` (2 concurrent hardware slots).
  - `ABS_MT_POSITION_X` (`53`): `Min = 0, Max = 279`.
  - `ABS_MT_POSITION_Y` (`54`): `Min = 0, Max = 935`.
  - `ABS_MT_TOUCH_MAJOR` (`48`): `Min = 0, Max = 255`.
  - `ABS_MT_PRESSURE` (`58`): `Min = 0, Max = 255` (`255` on contact, `0` on lift).
  - `ABS_MT_TRACKING_ID` (`57`): sysfs/evtest capability reports `Min = 0, Max = 2`, while live kernel `input_mt` emits monotonic tracking IDs (e.g. `2377`, `2410`, `2411`) on contact and `-1` on release.
- **Sticky `ts_suspend` quirk**: On `platform_version == 37` (`Y02-1`), `yd_hal_screen_off` writes `"1"` to `/sys/devices/platform/ff220000.spi/spi_master/spi0/spi0.0/sitronix_ts_spi.0/ts_suspend` (`0xf9d0`), while `yd_hal_screen_on` (`0xf558`) only writes `"0"` under `off_51190` / `off_51128` depending on platform branch and fails to reliably clear `ts_suspend` when called standalone during remote wake. Always explicitly write `0` to `sitronix_ts_spi.0/ts_suspend` (via `find /sys/devices -name ts_suspend`) after `hal-screen on`.
- **Two-slot palm/grip activation**: Live capture during single-handed horizontal swiping (`280x936` rotated 270 deg) showed Slot 1 (`ABS_MT_SLOT = 1`) frequently activating near edge `Y` (`57..97, 895..766`) while Slot 0 is actively dragging. Any secondary-slot (`pointerSlot > 0`) `click` synthesis in DOM bindings fires unintended taps while swiping/gripping.

---

## 3. Headless IDA Pro 9.3 Findings (`libydhal_devices.so` & `libfalcon.so`)

### 3.1 `libydhal_devices.so` (`Y02-1`, 275,152 bytes, SHA256 `cfa44ec5...`)

Analyzed into `/build/ida-cache/x7p_y02_1_libydhal_devices.i64` -> `/build/re-dumps/x7p_y02_1_libydhal_devices.txt`:

- **`sub_10A24 @ 0x10a24`**: Scans `/dev/input/event0..N` using `sub_10494` (`EV_ABS` capability check) and `sub_1072C(fd, 3)` (`ABS` device match) to locate the touchscreen (`event4`, `sitronix_ts_spi`).
- **`yd_hal_tap(int64_t packedXY, uint32_t action) @ 0x10bb0`**:
  - Unpacks `x = (int32_t)a1`, `y = (int32_t)(a1 >> 32)`.
  - Writes raw `struct input_event` (24 bytes on AArch64) directly to `/dev/input/event%d`:
    - `EV_ABS ABS_MT_POSITION_X = x`
    - `EV_ABS ABS_MT_POSITION_Y = y`
    - `action == 0` (Down): `ABS_MT_TRACKING_ID = 0`, `EV_KEY BTN_TOUCH = 1`
    - `action == 1` (Move): `X/Y` only
    - `action == 2` (Up): `ABS_MT_TRACKING_ID = -1`, `EV_KEY BTN_TOUCH = 0`
    - Followed by `EV_SYN SYN_REPORT = 0`.
- **Root Cause of Ghost Taps (`yd_hal_tap` + Kernel `EV_ABS` Deduplication)**:
  - Stock `YBrightnessModule::keepScreenOn()` periodically invokes `yd_hal_tap` with off-panel sentinel coordinates `(1024, 1024)` / `(1025, 1025)` to reset `input-event-daemon`'s idle timer (`[Idle] reset`).
  - **1st synthetic tap**: Kernel `input_handle_abs_event` sees `ABS_MT_POSITION_X` changed (`realX -> 1024`) and `ABS_MT_POSITION_Y` changed (`realY -> 1024`), so userspace receives `X=1024, Y=1024, TRACKING_ID=0, BTN_TOUCH=1`. Previously, `WlCairoWindow::drainWaylandEvdevEvents` and `KmsDisplayBackend::drainEvdevEvents` set `st.syntheticFrame = true` only for that packet and reset `st.syntheticFrame = false` on `Up`, leaving `st.lastRawX / st.lastRawY` holding the prior real finger position.
  - **2nd+ consecutive synthetic tap**: Because `input_dev->absinfo[ABS_MT_POSITION_X].value` is **still `1024`**, the Linux input core **drops the duplicate `X`/`Y` events** and delivers ONLY `ABS_MT_TRACKING_ID=0, BTN_TOUCH=1, SYN_REPORT` followed by `ABS_MT_TRACKING_ID=-1, BTN_TOUCH=0, SYN_REPORT`! Userspace sees no `>= 1000` coordinate in that packet, treats `st.syntheticFrame` as `false`, and replays a phantom click at `(st.lastRawX, st.lastRawY)`.
  - **Fix requirement**: Maintain persistent per-slot `rawXIsSynthetic` / `rawYIsSynthetic` flags initialized via `EVIOCGABS` on open and updated only when `ABS_MT_POSITION_{X,Y}` (or `ABS_{X,Y}`) arrives, never cleared on `SYN_REPORT` or `Up`, plus interpose `yd_hal_tap` inside `libof_stock_sidecar.so`.

### 3.2 `hal-screen` (`Y02-1`) & `libydhal_devices.so` Screen Control

- **`hal-screen` (`0x16f0` `main`)**: Thin CLI wrapper calling `yd_hal_screen_module_new()` over the virtual table (`on` -> `+0x18`, `off` -> `+0x20`, `reset` -> `+0x28`, `set_brightness` -> `+0x08`, `get_brightness` -> `+0x10`, `set_state` -> `+0x30`, `get_state` -> `+0x38`).
- **`sub_EA94 @ 0xea94` / `sub_EE20 @ 0xee20` / `sub_F558 @ 0xf558` (`yd_hal_screen_on`) / `sub_F9D0 @ 0xf9d0` (`yd_hal_screen_off`) / `yd_hal_screen_reset @ 0xff90`**:
  - Explicitly branches on `youdao_get_platform_version() == 37` (`0x25`) alongside `24` and `32` for RK3562 PWM backlight + `modetest -M rockchip -aw ...:DPMS` + `ts_suspend`.

### 3.3 Stock `libfalcon.so` (`Y02-1`, `/build/newpen-stock-cache/syslibs/libfalcon.so`)

Analyzed via `/build/ida-cache/x7p_y02_1_libfalcon.i64` -> `/build/re-dumps/x7p_y02_1_drm_touch.txt` & `x7p_y02_1_wininputloop.txt`:

- **`greenui::winInputLoop @ 0x2cc9f0`**: Opens `tp` (`/dev/input/by-path/sitronix_ts_spi`) and optionally `mouse` (`/dev/input/mouse0`), dispatches up to 5 slots (`ABS_MT_SLOT` `0..4`, `EV_ABS` `53/54` with `_tp_direction`/`_tp_xoffset`/`_tp_yoffset`, `57` tracking ID) into `DRMNativeWindow::inputTouchEvent` (`0x2cc7c0`) -> Choreographer callback `doInputTouchEvent` (`0x2c9880`).
- **`greenui::ScrollView::onInterceptTouchEvent @ 0x47ef60`**: Intercepts drag cleanly once `|x - downX| > mTouchSlop` along scroll axis (`mScrollState = 1`) and cancels child press via `requestDisallowInterceptTouchEvent`.
- **StockSidecar close stack-pop behavior**: Closing an underlying background stock app in `libfalcon.so` via `CloseStockApp` causes stock `PageStack`/`JSAms` to resume (`state == 2`) the previous app left on stock's internal stack; when `stock_sidecar_preload.cpp` sees `state == 2` while `!g_visible`, it emits `NavRequest(appId, "__stock_resumed__")` unless suppressed during an active host-initiated background close window.
