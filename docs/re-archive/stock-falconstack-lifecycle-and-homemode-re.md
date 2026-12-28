# Stock `falcon::FalconStack` Lifecycle & RK3562 `HOME_MODE` Dual-Layer Stack RE

Verified via IDA Pro 9.3 (`idalib`) against cached `build/ida-cache/x6p_rk3562_libfalcon.i64` (Youdao X6 Pro Gen2 `MELON LP4 V10 Board`, RK3562, `libfalcon.so` MD5 `e0f4427dcb628ff5b775b30e9edfda91`, `glibc 2.36`) and live ADB reproduction on device `9D92700007501243`.

> Reusable read-only extraction script: [`scripts/ida_dump_falcon_stack.py`](scripts/ida_dump_falcon_stack.py).

---

## 1. `falcon::FalconStack` Object Layout

Derived from `FalconStack::{appCreated, appAttached, appResumed, appPaused, appDetached, appDestroyed, startApp, closeApp, safeGetTopApp, getStack}` in `x6p_rk3562_libfalcon.i64`:

| Offset | Type (AArch64) | Field / Role |
| :--- | :--- | :--- |
| `+0x00` | `JQuick::Mutex*` | Lock protecting `mApps` and `mAttachedStack` |
| `+0x08` | `JQuick::Mutex*` | Lock protecting `mCallbacks` |
| `+0x10..+0x27` | `std::vector<falcon::FalconApp*>` | `mApps`: all created/live app instances (inserted at `begin()` in `appCreated`, erased in `appDestroyed`) |
| `+0x28..+0x3f` | `std::vector<falcon::FalconApp*>` | `mAttachedStack`: window Z-order stack (`back()` is top/resumed; modified by `appAttached`, `appResumed`, `appDetached`, `appDestroyed`) |
| `+0x40..+0x57` | `std::vector<falcon::FalconStack::Callback*>` | Registered lifecycle listeners (includes `falcon::ListenFalconLifecycle`) |
| `+0x58..+0x6f` | `std::vector<StartAppInterceptorFn>` | Start-app interceptors registered via `addStartAppInterceptor` |

### Key Behavior in `appResumed @ 0x2f1fa4`
- Acquires mutex `+0x00`, grabs previous `mAttachedStack.back()` as `prevTop`.
- If `prevTop != app`, moves `app` to `mAttachedStack.back()` (`erase` + `push_back`).
- Releases mutex and sends `"app.moveToBack"` with JSON payload `{"topAppId": "<resumedAppId>"}` to `prevTop`.
- Notifies all `Callback::appResumed(app)` (`vtable +24`).
- Calls `JQuick::notifyAppLifecycle(2, appId)`.

---

## 2. `JQuick::LifecycleState` Enum & `FalconStack::Callback` Vtable

All 6 lifecycle transitions observed across `FalconStack`:

| `LifecycleState` int | Caller (`x6p_rk3562_libfalcon.i64`) | `Callback` vtable offset | Notes |
| :---: | :--- | :---: | :--- |
| `1` | `FalconStack::appCreated @ 0x2f1b98` | `+16` | App instance created & added to `mApps` |
| `2` | `FalconStack::appResumed @ 0x2f1fa4` | `+24` | App moved to top of `mAttachedStack` |
| `3` | `FalconStack::appPaused @ 0x2f0fd4` | `+32` | App paused (no stack mutation) |
| `4` | `FalconStack::appDestroyed @ 0x2f13a0` | `+56` | Erased from both `mApps` and `mAttachedStack` |
| `5` | `FalconStack::appAttached @ 0x2f1cfc` | `+40` | Inserted at `mAttachedStack.begin()` if absent |
| `6` | `FalconStack::appDetached @ 0x2f1234` | `+48` | Erased from `mAttachedStack` |

### Empty-Stack Home Trigger
- `falcon::ListenFalconLifecycle::appDetached @ 0x2f4fcc` reads `FalconStack::getStack()` (`+0x28..+0x3f`).
- **Only when `mAttachedStack` is completely empty (`begin == end`)**, it posts `falcon::launchHome @ 0x2f4370` onto `falcon::mainHandler`, which calls `startApp("HOME", "index", {})` via `falcon::getAppByCategory @ 0x2f4234`.
- When a foreground app closes its root page (`FalconApp::closePageById` sees vector size == 1 and calls `close(0)` → `appDetached`), if **another** app remains in `mAttachedStack`, `launchHome` is **never called**; instead the underlying app becomes top and emits `notifyAppLifecycle(2, "<underlyingAppId>")`.

---

## 3. RK3562 X6 Pro Dual-Layer `[HOME, HOME_MODE]` Stack

On X6 Pro (`/etc/miniapp/resources/local_packages.json` and `/userdisk/miniapp/data/mini_app/pkg/packages.json`), two home-role packages coexist:

| App ID | Name | `Category` | Role |
| :--- | :--- | :--- | :--- |
| `8080222437664451` | 词典笔桌面 | `HOME` | Primary Stock launcher (`g_stockHomeId`) |
| `8001680085293935` | 桌面模式 | `HOME_MODE` | Standby clock screen (attached over `HOME` during boot on X6P) |

Observed transition sequence on X6 Pro:
1. Boot prewarm (`g_visible == false`): attaches `8080222437664451` (`HOME`), then resumes `8001680085293935` (`HOME_MODE`). Stack becomes `[HOME, HOME_MODE]`.
2. User opens Stock Settings (`8080272425914438`) from OpenFalcon System Settings (`openfalcon-sysui` `settings?tab=network`). Stack becomes `[HOME, HOME_MODE, 8080272425914438]`.
3. User swipes Back in Stock Settings: `8080272425914438` detaches, exposing `8001680085293935` (`HOME_MODE`). `libfalcon.so` emits `notifyAppLifecycle(2, "8001680085293935")` — **not** `8080222437664451`!

### Why the Original Sidecar Trapped on the Clock Screen
1. `collectSidecarHomeIds()` in `openfalcon/src/stock_sidecar/sidecar_stock_hooks.cpp` only matched `cat == "HOME"` and ignored `"HOME_MODE"`.
2. `isSidecarRegistryHomeApp()` only scanned `packages.json` paths and missed `/etc/miniapp/resources/local_packages.json` / `/oem/secondary/etc/miniapp/resources/local_packages.json`.
3. `isSidecarBgOrOverlayCategory()` included `"HOME_MODE"`, so Host's `__stock_resumed__` handler in `openfalcon/src/runtime/main.cpp` treated `8001680085293935` as an ignored background daemon before checking whether a foreground Stock app had exited to a Stock Home-like layer with a Host `mTaskStack` entry underneath.
4. Re-entering a Stock app that was already `rs.currentStockApp` at top of `FalconStack` in `stock_sidecar_preload.cpp` composited a frame without emitting `__stock_resumed__`, causing Host's Launch Splash overlay to wait for its timeout watchdog when the scene was static.

---

## 4. Sidecar ↔ Host Synchronization Rules (4 Scenarios)

| Scenario | Sidecar (`sidecar_stock_hooks.cpp`) | Host (`src/runtime/main.cpp`) |
| :--- | :--- | :--- |
| **1. Silent boot prewarm** (`g_visible == false`) | `HOME` / `HOME_MODE` resume sets `g_bootHomeSeen = true`; `hideToHostHome` remains `false`. | Stays on `openpen-home` with zero flash. |
| **2. Cold-boot race while target app launches** (`g_visible == true`, `rs.launchingApp` active & before `launchWatchdogDeadlineMs`) | `HOME -> HOME_MODE` transition is suppressed by `rs.launchingApp.empty() \|\| monotonicMs64() >= rs.launchWatchdogDeadlineMs`. | Splash stays active until target app mounts and clears `rs.launchingApp`. |
| **3. Swipe-back exit from Stock app to `HOME` or `HOME_MODE`** | `isUnrequestedRegistryHome` triggers `hideToHostHome = true` and emits `NavRequest(1, 0, "", "index")`. | Even if `__stock_resumed__` arrives for `HOME` / `HOME_MODE`, `stockAppReturnedToHomeWithHostBackStack` runs **before** `isBgStockDaemon`, hides Sidecar, pops `mTaskStack`, and restores the caller (e.g. `openfalcon-sysui` `settings?tab=network`). |
| **4. Explicit user launch of `桌面模式` (`8001680085293935`)** | `rs.hostTrackedApp == "8001680085293935"`, so `isUnrequestedRegistryHome` is `false`; re-entry also emits `__stock_resumed__` for instant splash dismissal. | Displays `桌面模式` normally and tracks it as `activeApp`. |
