# Youdao X7 Pro (`RK3562_Y02_V0`) GPU Runtime ABI & Lag / Freeze Root-Cause RE Archive

- **Target Hardware / Board**: Youdao Dictionary Pen X7 Pro (`Rockchip RK3562 Y02 LP4 V10 Board`, `RK3562_Y02_V0`, SKU `OVERHEAD_Y02_SKU_CHN_PLUS`, OpenFalcon `platformId`: `popcorn_platform`)
- **Stock Firmware / Kernel**: `4.9.9` (Buildroot 2021.11, `glibc 2.36`), `Linux 5.10.160 #18 SMP Tue Jul 28 18:14:54 CST 2026 aarch64`
- **Inspected OpenFalcon Slot**: `x7p-stock-0.4.3-beta.18` (paired remote unit `286916`, `of-agent v0.1.0`)
- **Tooling**: `of-ctl` remote telemetry/strace/interaction + IDA Pro 9.3 headless (`idat`) with [`scripts/ida_dump_x7p_gpu.py`](scripts/ida_dump_x7p_gpu.py) + `aarch64-linux-gnu-objdump` against live `/dev/block/by-name/boot_a` (`kernel` FIT extraction)

---

## 1. Hardware, Kernel & Memory Baseline

### 1.1 Memory, CMA & eMMC Swap Topology

| Resource | Measured Value (`286916`) | Impact / Notes |
| --- | --- | --- |
| Physical RAM (`MemTotal`) | `1015568 kB` (~992 MiB) | Shared between OpenFalcon host, Weston, StockSidecar, `CaptureFrame` |
| CMA (`CmaTotal`) | `212992 kB` (208 MiB) | `CmaFree: 0 kB` under OpenFalcon + StockSidecar (`CmaAllocated: 75788 kB`, `CmaReleased: 137204 kB`) |
| Swap (`/userdisk/swap/swap.file`) | `1048572 kB` (~1 GiB on eMMC) | Used `~112 MB` (`SwapFree: 936688 kB`) under OpenFalcon; `~226–235 MB` in Stock baseline (historically hit `page allocation failure: order:4` in `S98usbdevice` when `CmaFree` dropped to ~16–17 MB) |
| Display / Panel | `card0-DSI-1` physical `280x936p60` (`Rockchip VOP2`) | Logical viewport `936x280` (`rotation: 270`, `tpDirection: 270`) |

### 1.2 Stock `boot_a` (`/dev/mmcblk0p6`) Kernel Image Layout

- Container: Rockchip FIT image (`totalsize = 0x800`), storing external `kernel` image + DTBs (`#_saradc_ch2_228`, `#_saradc_ch2_342`).
- Kernel payload (`//images/kernel`):
  - `type = kernel`, `compression = none` (uncompressed ARM64 `Image`, `ARMd` magic at `0x30838`)
  - `data-position = 0x30800`, `data-size = 0xaa6808`, `load = entry = 0x308000`
- Running kernel symbol layout (`/proc/kallsyms`):
  - `_text = 0xffffffc008100000`, `_stext = 0xffffffc008108800`, `_etext = 0xffffffc008668000`
  - Key runtime symbols resolved cleanly:
    - `devfreq_add_device`: `0xffffffc00852d484`
    - `devfreq_remove_device`: `0xffffffc00852ba04`
    - `of_dma_configure_id`: `0xffffffc008526cb4`
    - `dma_buf_export`: `0xffffffc008440dd8`
    - `regulator_unregister`: `0xffffffc00838adc0`
    - `__platform_driver_register`: `0xffffffc008417b48`
    - `__pm_runtime_resume`: `0xffffffc0084218d0`

---

## 2. Hypothesis 1 Audit: Community Mali / Kernel Modules vs Stock Kernel ABI

### 2.1 Deployed Module Hashes (`5.10.160`)

All four kernel modules active in slot `x7p-stock-0.4.3-beta.18/gpu-runtime/modules/5.10.160/` match `build/x7p-gpu-runtime/modules/5.10.160/` byte-for-byte:

| Module | SHA-256 | Role |
| --- | --- | --- |
| `pen_system_heap.ko` | `50ca842ae3bf6e6512609af47d92c4133e4a17e1af7eae384afe63d6e139c22f` | Bounded-recovery `dma_heap` (`system`) allocator (64 MiB max single alloc / 128 MiB pool cap, 64 ms reclaim cap) |
| `pen_gpu_power.ko` | `fca8cae862dc1992a3b9e9dd4102f6210bc87283ef71ddd63b8157d22f8fdd31` | Regulator supply proxy, OPP/domain policy, RK system monitor thermal notifier, `devfreq` wrapper |
| `pen_gpu_platform.ko` | `f0b1d53bb1fffc14ba80dc3e8c860f8a84ead7ee2bbc5a2c94d39387e0d7562a` | Platform device guard & `ff320000.gpu` admission / `dma_ops` save-restore |
| `bifrost_kbase.ko` | `f7c960b7c201be3b7c84389dc63e3e16d40f8db50a765521d164c2400d169670` | Arm Bifrost kbase (`g17p0-01eac0`, trial `pen-mali-6f70656e66616c63`) |

> Note: An unused legacy `/userdisk/openfalcon/gpu-runtime/modules/5.10.160/pen_system_heap.ko` (`0c77a264...`) exists outside the active beta.18 slot.

Userspace GPU stack (`openfalcon/src/renderer/wl_cairo_window.cpp`):
- Weston `10.0.1` (`drm-backend.so`, `gl-renderer.so`, `pen-shell.so`) + `libpen-mali-gbm-compat.so` + `libmali.so.1` (`OpenGL ES 3.2 v1.g29p1-12eac0.debc58fbf7181626c8911d8724daa774`, Mali-G52 1 core `r1p0` `0x7402`).

### 2.2 Symbol & Kernel Struct Offset Verification

1. **Undefined Symbol Cross-Check (`nm -u` vs live `/proc/kallsyms`)**:
   - Every symbol unresolved against `/proc/kallsyms` is a non-function data export (`arm64_use_ng_mappings`, `kmalloc_caches`, `memstart_addr`, `param_ops_*`, `platform_bus_type`, `system_*wq`, `_totalram_pages`, `vabits_actual`, `jiffies`, `kimage_voffset`, `gic_*`, `iomem_resource`), expected when the stock kernel is built with `CONFIG_KALLSYMS_ALL=n` and loaded without module symbol errors.
2. **Compile-Time & Binary Struct Offsets Verified via IDA (`pen_gpu_*.txt`, `bifrost_kbase.txt`) & `pen_system_heap.c`**:
   - **`pen_system_heap.c`**: Protected by compile-time `BUILD_BUG_ON` assertions for `dma_buf_ops` (offsets `64..112`), `dma_buf.priv = 136`, and `dma_buf.resv = 144`.
   - **`pen_gpu_platform.ko` (`struct device`)**: `kobj.kref` (`+56`), `driver_data` (`+104`), `bus` (`+112` checked against `&platform_bus_type`), `driver` (`+120`), `mutex` (`+128`), `dma_mask` (`+592`), `coherent_dma_mask` (`+600`), `of_node` (`+648`), `of_node_reused`/companion (`+664`), `dma_ops` (`+808`).
   - **`pen_gpu_power.ko`**: `pen_gpu_supply_get` reads `dev->of_node` at `+648` and `of_node->full_name` at `+16`; `pen_gpu_proxy_destroy` reads `rdev->dev` `kref` at `+56`; `pen_gpu_domain_get` verifies `rockchip,rk3562`, `arm,mali-bifrost`, 4 GPU clocks, `mali` regulator; `pen_gpu_devfreq_add` validates monotonically ordered OPPs and copies the 64-byte `struct devfreq_dev_profile` before calling `devfreq_add_device(dev, profile, "simple_ondemand", &data)`.
   - **`bifrost_kbase.ko`**: `kbase_devfreq_init` writes `*(_QWORD *)(devfreq + 168) = kbdev` (`devfreq->data`); `kbase_platform_rk_init` (`drivers/gpu/arm/bifrost/platform/rk/mali_kbase_config_rk.c`) initializes `power-off-delay-ms` (default `200 ms`) and `pen_mali_pm_bind`.

### 2.3 Live GPU & Weston Stress Verification (`286916`)

Under 24 rapid swipe scrolls on `openpen-home` plus launching/interacting with `8000000000000001`, `8080212246010681`, `8000000000000321`, and `8001782559140681`:
- **`devfreq` (`ff320000.gpu`) scaled cleanly**: `simple_ondemand` transitioned `Total transition : 28` (14x `300 MHz -> 700 MHz`, `1463 ms` at `700 MHz`, `10876 ms` at `300 MHz`), runtime PM suspended cleanly between idle bursts (`runtime_active_time: 12405`, `runtime_suspended_time: 546587`).
- **Frame times & visual integrity**: `lastFrameUs` measured `1843–5515 us` (`1.8–5.5 ms` per frame); `of-ctl shot` (`shot_openfalcon.png`, `shot_after_stress.png`) confirmed zero display corruption or hang.
- **Heap recovery & `dmesg`**: `pen_system_heap` `recovery_stats` stayed `0` across all fields (`requests=0 retries=0 recovered=0 failed=0`); `dmesg` showed zero Mali/GPU/DRM/pageflip/freeze/allocation errors.

**Conclusion on Hypothesis 1**: The community Mali/GPU kernel stack (`bifrost_kbase.ko` + `pen_gpu_*.ko` + `pen_system_heap.ko` + `g29p1` + Weston `10.0.1`) is **ABI-compatible with X7P `5.10.160 #18` and does NOT cause kernel/GPU driver lockups or systemic stutter by itself**. Note one software pacing caveat in OpenFalcon's renderer: `wl_gles_renderer.cpp:305` uses `eglSwapInterval(edpy, 0)` paired with `wl_cairo_window.cpp:2383` (`!mFrameCallbackPending || (nowMs - mLastPresentMs >= 25)`), meaning if Weston is stalled by CPU starvation beyond 25 ms, `eglSwapBuffers` can push into Mali's backbuffer queue until `wl_buffer.release`.

---

## 3. Verified Root Causes of X7P Lag, Freezes & Variable User Reports

### 3.1 Root Cause #1: Post-Boot `StockSidecar` Hidden Animation Spin (`~120–130%` CPU Burn, Load `3.43`)

On cold switch into OpenFalcon (`x7p-stock-0.4.3-beta.18`), OpenFalcon (`pid=2847`) prewarms Stock's `/usr/bin/miniapp` (`pid=2920`) with `libof_stock_sidecar.so`:
1. **`StockSidecar` DRM path ignores `g_visible`**:
   - In `openfalcon/src/stock_sidecar/stock_sidecar_preload.cpp`, `g_visible` (`false` when hidden) only gates `fbdevSidecarLoopThread` (`line 2282`).
   - On X7P, Stock renders through the **DRM interposer** (`drmModeSetCrtc`, `drmModeSetPlane`, `drmModePageFlip`, `drmModeDirtyFB` at `lines 4243–4318`), which unconditionally calls `presentVirtualDrmFbToHostShm(fb_id)` -> `presentRotatedOrLinearBufferToHostShm(...)` -> CPU-rotates (`rot=270`) the entire `936x280` frame into SHM (`lines 1580–1703`) and fires a `2048`-byte `OfSubMsgType::FramePresented` datagram to OpenFalcon host (`line 1703`) **even while `g_visible == false` and `!g_allowStockHome`**.
2. **Stock Home keeps decoding flash PNGs at ~24 FPS while hidden**:
   - Observed live via `strace` on `286916`: `pid=2920` `tid=3013` continuously opened/decoded `/userdata/miniapp/data/mini_app/pkg/8080222437664451/a//assets/images/y02/defaultAnimation/popcorn/*.png` (~72 KB/frame), and `tid=2986` called `sendto(34, ..., 2048)` every `~23–42 ms`.
   - Each packet woke `pid=2847` (`fd=33`), driving **~74% CPU** in `pid=2920` and **~40–58% CPU** in `pid=2847` (`load average: 3.43`, runnable threads `2847`, `2986`, `3013` + `bes2600_wq` in `D` state).
   - Once a real Stock app (`8080212246010681`) was launched and closed (transitioning Stock off `8080222437664451`'s home page), both `pid=2920` and `pid=2847` dropped to **`<1%` CPU** idle (`strace` on `2847` showed calm `ppoll` wakeups every ~0.5–1.0s for `DeviceHalHub::isScreenOff` / `pollWestonSpinConfig`).

### 3.2 Root Cause #2: `~2.8s` Main-Thread Freeze on Every Return to `openpen-home`

Live `openfalcon.log` timings on `286916` (~200 installed packages):
- Cold launch of `openpen-home`: **`5019 ms`**
- Every `Resumed resident 'openpen-home'`: **`2843 ms` (`bg_count=2`)**, **`2789 ms` (`bg_count=3`)**, **`2785 ms` (`bg_count=4`)**

Code path (`main.cpp:4923–4927` -> `openpen-home/index.js:62–167` -> `pkg_manager.cpp:1896–1981`):
- `openpen-home` `onShow()` synchronously runs `refreshAll()` -> `refreshApps()` -> `ofMod.listAppsWithVisibility()`, which executes inside OpenFalcon's **single-threaded UI/main loop**:
  1. `PackageManager::listInstalledApps()` parses `/userdata/miniapp/data/mini_app/pkg/packages.json` (`130 KB`).
  2. For every one of the ~200 apps, `listAppsWithVisibility()` calls **uncached** `parseAppOpenFalconManifest(a.pkgDir)` **twice per app** (`pkg_manager.cpp:1931` directly, and `pkg_manager.cpp:1946 -> 555` inside `isOpenFalconExclusiveManifest`), each time opening `manifest.json` from flash and running a full `JQuick::Json::parse` (`device_profile.cpp:788`).
  3. On a user pen with ~150–200 installed apps, every Home navigation triggers **~400 synchronous `manifest.json` reads + JSON parses** plus full `this.apps` array replacement, freezing UI input and rendering for nearly **3 seconds** (explaining why heavy 3rd-party users report severe Home stutter while clean pens see much less!).

### 3.3 Root Cause #3: Memory / CMA Pressure & Third-Party App Conflict Matrix

With `StockSidecar` (`389 MB` RSS, `2.8 GB` VSZ, holding **44 RKNPU `/dmabuf:` FDs**) resident alongside OpenFalcon (`70–83 MB` RSS) + Weston (`14 MB` RSS) + `CaptureFrame` (`21 MB` RSS):
- `CmaFree` drops to **`0 kB`** and `/userdisk/swap/swap.file` (eMMC swap) absorbs `~112–235 MB` of dirty/anonymous pages, adding eMMC page-in stalls when heavy apps allocate memory.

Third-party `.amr` packages and daemons found on `286916` explaining per-user variance:

| Package / Daemon | Identity / Native Components | Observed / Verified Conflict Behavior |
| --- | --- | --- |
| `8001237796221269` (`Chromium`) | `pen_browser`, bundled `weston` (`--socket=pen-chromium`), `drm-backend.so`, `pen-gpu-owner`, `gpu/mali`, `pen-chromium.lock`, `capture-route.lock` | Expects direct `/dev/dri/card0` DRM master & `stock-owned-development-v1`; OpenFalcon's Weston (`wayland-of-0`) already holds `card0` DRM master, colliding when launched via StockSidecar or standalone |
| `8002026111400001` (`WPE`) | `assets/scp-web-host` (`wpe_display_drm_new`, `wpe_display_drm_connect`, `/dev/dri/card0`) + `libjsapi_scphost_1400977070.so` | Attempts direct DRM connection on `/dev/dri/card0`, conflicting with OpenFalcon's Weston DRM master |
| `9920686697094435` (`怀旧游戏模拟器`) | `assets/bin/{gbaplayer2,nesplayer,retro-wrap,guard.sh,gbad,imekey}` | `guard.sh` assumes exclusive `/dev/dri/card0` ownership, blocks waiting for `/usr/bin/miniapp` to exit and restarts `/usr/bin/runDictPen`, clashing with OpenFalcon's lifecycle |
| `8001782559140681` (`学习计划` / PStore) | `libjsapi_pstore_license_2089524981.so`, `libsqlite3`, `libcurl`, probes `/userdisk/pstore/.display_mode` & `/etc/miniapp/resources/cfg.json` | Historically crashed OpenFalcon QuickJS (`quickjs.c:4756 js_free_shape0` -> `gc_decref` assert on Dec 6); under `StockSidecar`, `Guardrail:stock` repeatedly blocks its `popen` system-config probes (`boot_or_sys_mutation`) |
| `8000000000000321` (`ExView`) | `libjsapi_{exview,nkws,nkhttp,sqlite3,fs}.so` | Launches via `StockSidecar` cleanly under `x7p-stock-0.4.3-beta.18` (`lastFrameUs: 2210`), adds background RSS |
| `/userdisk/pm/bin/pm-guard` (`v1.2`) | Unstripped AArch64 daemon (`pid=1260`), HTTP `127.0.0.1:18765`, `/var/run/pm-guard.sock` | Designed to interpose `/var/run/miniapp-dbg.socket -> .real` + `/proc/fs_guard/*`. On firmware `4.9.9` `/proc/fs_guard/*` is absent and framework reclaimed the socket (`socket interception DISABLED`); passive PID watcher only |

---

## 4. Reusable Headless IDA Pro 9.3 Workflow

Use [`scripts/ida_dump_x7p_gpu.py`](scripts/ida_dump_x7p_gpu.py) to dump GPU `.ko`, `.so`, or system daemon binaries into `/home/xiaoheng/Documents/youdao/OpenPenOS/build/re-dumps/` and `.i64` caches into `/home/xiaoheng/Documents/youdao/OpenPenOS/build/ida-cache/`:

```bash
mkdir -p build/ida-cache build/re-dumps

TVHEADLESS=1 /home/xiaoheng/ida-pro-9.3/idat -A \
  -o"$(pwd)/build/ida-cache/pen_gpu_power.i64" \
  -S"$(pwd)/docs/re-archive/scripts/ida_dump_x7p_gpu.py $(pwd)/build/re-dumps/pen_gpu_power.txt" \
  "$(pwd)/build/x7p-gpu-runtime/modules/5.10.160/pen_gpu_power.ko"
```

- Pass an optional second regex inside `-S"... out.txt <regex>"` to target specific symbols/strings inside large binaries (over 120 functions); smaller modules automatically dump all code functions.

---

## 5. X7P Mixed-BOM Variant Matrix (`Y02` vs. `Y02-1` 长续航版)

Youdao X7 Pro (`RK3562`, `280x936`) ships in at least two hardware/firmware BOM variants that must stay strictly isolated inside `openfalcon/`:

| Dimension | Standard `Y02` (`286916` / `popcorn_platform`) | Long-Battery `Y02-1` 长续航版 (`newpen-stock-cache` / `y02_1_platform`) | Variant-Isolation Invariant |
| --- | --- | --- | --- |
| Stock Kernel | `5.10.160 #18` | `5.10.160 #24` (`Fri May 29 18:06:40 CST 2026`) | Never assume `#18`-only offsets when patching shared runtime code |
| Firmware `/usr/lib/libmali.so.1` | Absent (`x7p-gpu-runtime` provides `g17p0` `.ko` + `g29p1` `libmali`) | Present (`libmali-bifrost-g52-g13p0-wayland-gbm.so`, `43.3 MB`, + `libmali_hook.so.1` + `libEGL.so.1` needing both) | `WlCairoWindow::bootstrapSelfManagedWeston` sets `useFirmwareMali = (access("/usr/lib/libmali.so.1", R_OK) == 0 && access("/sys/module/pen_gpu_platform", F_OK) != 0)`; `CMakeLists.txt` keeps `/usr/lib` ahead of `gpu-runtime/mali/lib` in `OF_FALCON_RPATH` |
| Platform Profile & Registry | `popcorn_platform` | `y02_1_platform` | `isSameBoardSiblingPlatform()` preserves `y02_1_platform` vs. `popcorn_platform`; caches must key by `platId` |
| Touch / Display Sleep | `sitronix_ts_spi` (`/proc/ts_suspend` / `/sys/module/sitronix_ts_spi`) | Variant-specific panel/touch stack | Preserve `setScreenOff` Sitronix SPI ordering and `/dev/fb0` / Weston bringup |

---

## 6. IDA Pro 9.3 RE of Stock `libfalcon.so` (`Choreographer` & `NativeWindow`)

Dumped from `build/newpen-stock-cache/syslibs/libfalcon.so` (`Y02-1`) into `build/re-dumps/x7p_y02_1_libfalcon_anim.txt` (`2936` lines):

```bash
TVHEADLESS=1 /home/xiaoheng/ida-pro-9.3/idat -A \
  -o"$(pwd)/build/ida-cache/x7p_y02_1_libfalcon.i64" \
  -S"$(pwd)/docs/re-archive/scripts/ida_dump_x7p_gpu.py $(pwd)/build/re-dumps/x7p_y02_1_libfalcon_anim.txt Choreographer|scheduleFrame|ImageFrame|NativeWindow" \
  "$(pwd)/build/newpen-stock-cache/syslibs/libfalcon.so"
```

Key findings from the decompilation:
1. `greenui::Choreographer::mainInstance()` initializes the `0x48`-byte singleton.
2. `greenui::Choreographer::startBarrier()` locks `[this+64]`, sets `nextFrameTime [this+40] = -1` and `mBarrier [this+60] = 1`, and calls `Handler::removeMessages(1)`.
3. `greenui::Choreographer::scheduleFrameLocked()` checks `mBarrier [this+60]` and drops message `1` whenever the barrier is active, halting `greenui::Choreographer::doFrame()` and `greenui::ImageFrame::onDrawDelayCallback()`.
4. **Trap identified in `greenui::NativeWindow::performTraversal2()`**: `performTraversal2()` invokes `Choreographer::stopBarrier(a1[7])` internally during traversal. Therefore, a single `startBarrier()` on hide can be undone if an async frame traversal is already queued; `stock_sidecar_preload.cpp` re-asserts `startBarrier()` inside `presentVirtualDrmFbToHostShm` and `surfaceCommit` whenever `!g_visible` to keep hidden 24 FPS `popcorn/*.png` decode loops throttled.

---

## 7. Implemented Fixes & Live Verification Telemetry (`286916`)

### Code Changes Applied in `openfalcon/`
- **`openfalcon/src/stock_sidecar/stock_sidecar_preload.cpp`**:
  - Added `g_vdrmLatestFbId`, `g_vdrmPendingWhileHidden`, `g_choreoBarrierActive`, `setSidecarChoreographerPaused(bool)` (calling `greenui::Choreographer::{mainInstance,startBarrier,stopBarrier}` plus `malloc_trim(0)` on hide), and `onSidecarVisibilityChanged(bool)` across sidecar launch/show/hide/lifecycle transitions.
  - Gated `surfaceCommit` (still releasing `wl_buffer`) and `presentVirtualDrmFbToHostShm` while `!g_visible && g_hdr->bootDone`, eliminating background VirtualDRM frame uploads and 2048-byte IPC floods.
  - Stripped benign shell redirections (`2>/dev/null`, `2>&1`, etc.) in `evaluateSidecarCommand` (`kGuardProtectSystemFs`) so read-only config probes are not falsely blocked, and blocked standalone DRM-master takeover binaries (`pen-gpu-owner`, `browser-supervisor`, `pen_browser`, `scp-web-host`, `retro-wrap`, `gbaplayer2`, `nesplayer`, `gbplayer`) under `kGuardProtectDisplayHijack`.
- **`openfalcon/src/platform/device_profile.cpp`**: Added mutex-guarded `(size, mtimeSec, mtimeNsec)` cache (`g_manifestCache`) in `parseAppOpenFalconManifest()`, eliminating repeated `manifest.json` / `openfalcon.json` re-parses.
- **`openfalcon/include/openfalcon/pkg_manager.h` & `openfalcon/src/ipc/pkg_manager.cpp`**: Added visibility list cache (`mVisCacheValid`, `mVisCacheKey`, `mCachedVisApps`) keyed by `mCacheFingerprint + "|" + platId + "|" + fileStatFingerprint(...)` (preserving `popcorn_platform` vs. `y02_1_platform` separation) and eliminated redundant per-app `isOpenFalconExclusiveManifest()` re-parses inside `listAppsWithVisibility()`.
- **`openfalcon/apps/openpen-home/index.js`**: Replaced `O(N^2)` `out.find(...)` with `outById` map lookup and deduplicated `this.apps` updates via `this._lastAppsSig` in `refreshApps()`.
- **`openfalcon/src/runtime/guardrail.cpp` & `openfalcon/src/runtime/main.cpp`**: Added standalone DRM-master takeover binary blocking (`classifyShellCommandForPolicy` / `detectExclusiveDrmConflict`) to show a friendly guard page (`独占屏幕应用需在原厂系统运行`) before native library loading when launching conflicting DRM/Weston apps (`Chromium` / `WPE` / `怀旧游戏模拟器`), and deferred `mStockSidecarPrewarmPending` while `userBusy`.

### Live Verification on Paired Device `286916` (`dev-test` vs. `beta.18`)

| Metric / Check | Baseline (`beta.18`) | Fixed (`dev-test`) |
| --- | --- | --- |
| `openpen-home` cold launch | `5019 ms` | `1778 ms` |
| Resident `openpen-home` resume (`bg_count=2..4`) | `2785–2843 ms` | `593–780 ms` (`595 / 593 / 780 / 701 ms`) |
| `StockSidecar` (`/usr/bin/miniapp`, `SC_PID=3430`) 3s idle delta | `~74% CPU` (continuous `Animation has started.`) | `+1` jiffy (`utime 221->222`, `stime 143->143` pre-launch; `600->601`, `164->164` post-apps; `~0.3% CPU`) |
| Host `openfalcon` (`OF_PID=3381`) 3s delta | `~40–58% CPU` | `utime 737->780` (`+43` jiffies at boot+6s); `2707->2764` (`+57` jiffies steady idle, main thread only, 0 Mali thread spin) |
| Stock Wordbook (`8080212246010681`) via `StockSidecar` | Renders; spins in background on close | Routed in `20 ms`, renders cleanly (`shot_wordbook.png`), zero background `Animation has started.` after stop |
| `ExView` (`8000000000000321`) & `8001782559140681` | Launches via `StockSidecar` | Routed in `17–21 ms`, zero `Guardrail` blocks in `stock-sidecar.log` |
| `Chromium` (`8001237796221269`) DRM conflict guard | Collides on `/dev/dri/card0` | Blocked cleanly (`lastLaunchGuard`: `独占屏幕应用需在原厂系统运行...`), host compositor & `openpen-home` intact (`shot_fixed_verify.png`) |

---

## 8. Decoupling `pen_system_heap.ko` (`/dev/dma_heap/system`) from Pre-Existing `/dev/mali0`

### 8.1 Field Incident (`SA-3LFLJ97T` / `605138`, `Y02` Kernel `#13`)

- **Observed device state**: `Rockchip RK3562 Y02 LP4 V10 Board` (`popcorn_platform`, `OVERHEAD_Y02_SKU_CHN_PLUS`, firmware `4.9.7`), `Linux 5.10.160 #13 SMP Sun Sep 21 16:12:53 CST 2025 aarch64`, `of-agent v0.2.18`, slot `x7p-stock-0.4.3-beta.21`.
- **Symptom**: Switching to OpenFalcon immediately exited self-managed Weston in `<10 ms` (`weston.log`: `failed to initialize egl` -> `fatal: failed to create compositor backend`; `openfalcon.log`: `Self-managed weston exited early (status=256)`), triggering the 10s Dead-Man's Switch rollback (`restore_stock_runtime()`). Stock `/usr/bin/miniapp` cold-start replayed Youdao's boot splash (`show logo start` in `/userdata/syslog/messages`), making the switch look like a device reboot to the user even though kernel uptime remained continuous (`/proc/uptime`).
- **Root cause in kernel/syslog**:
  - Earlier in the same boot, third-party `POSC聊天` (`8000000000182377` v2.8.11) insmodded `/userdata/posc-gpu-y02/bifrost_kbase.ko` (`671,744` bytes, `g17p0-01eac0 (UK version 11.37)`, `srcversion=4667E398C639FBA28A919A9`), leaving `/dev/mali0` resident without unloading on exit and without loading `pen_system_heap.ko` (`/dev/dma_heap/system` absent).
  - Standard `Y02` kernels do not expose `/dev/dma_heap/system` natively, while bundled `gpu-runtime/mali/lib/libmali.so.1` (`g29p1`) requires `/dev/dma_heap/system` during `eglInitialize`.
  - Previously `WlCairoWindow::bootstrapSelfManagedWeston()` nested `pen_system_heap.ko` loading inside `if (access("/dev/mali0", R_OK | W_OK) != 0)`, so pre-existing `/dev/mali0` skipped `pen_system_heap.ko` completely.

### 8.2 IDA Pro 9.3 Cross-Check (`pen-gpu-owner`) & Fix

Decompiling `pen-gpu-owner` from `8001237796221269` (`LinuxOperations::Existing @ 0x1f118`, `LinuxOperations::Probe @ 0x23554`, `SystemHeapOperations @ 0x28e20`) confirmed upstream tracks `/dev/mali0` and `/dev/dma_heap/system` (`pen_system_heap.ko`) as independent resources. When `useFirmwareMali` is `false` (Standard `Y02`), loading `pen_system_heap.ko` on top of an already-loaded third-party `bifrost_kbase.ko` enables `eglInitialize` cleanly.

- **Fix (`openfalcon/src/renderer/wl_cairo_window.cpp`, `WlCairoWindow::bootstrapSelfManagedWeston`)**:
  - Hoisted `modDir` resolution above the `/dev/mali0` gate and moved `/dev/dma_heap/system` / `pen_system_heap.ko` initialization outside `if (access("/dev/mali0", R_OK | W_OK) != 0)`.
  - Preserved strict `Y02-1` isolation via `!useFirmwareMali` (`access("/usr/lib/libmali.so.1", R_OK) == 0 && access("/sys/module/pen_gpu_platform", F_OK) != 0`) so `Y02-1` (`#24` kernel with firmware `g13p0` Mali) never loads `pen_system_heap.ko`.
  - Added a bounded `25 x 10 ms` wait loop for `/dev/dma_heap/system` before spawning `weston`, without adding a software (`--use-pixman`) fallback so genuine GPU/driver failures still roll back to Stock cleanly with diagnostics.
