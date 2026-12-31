# OpenPenOS / OpenFalcon Agent 协作速查指南

> **用途**：供新启动的 Agent 在 **15 秒内**建立全局心智模型，禁止一上来全盘 `find`/`grep` 或整文件通读万行巨石代码。  
> **深度复盘与重构规划**：见 [openfalcon/docs/ARCHITECTURE_REVIEW_AND_ROADMAP.md](openfalcon/docs/ARCHITECTURE_REVIEW_AND_ROADMAP.md) 与 Phase 6 后复盘/渲染路线图 [openfalcon/docs/POST_REFACTOR_REVIEW_AND_RENDER_ROADMAP.md](openfalcon/docs/POST_REFACTOR_REVIEW_AND_RENDER_ROADMAP.md)。  
> **自动生成符号与行号速查**：见 [openfalcon/docs/CODE_MAP.md](openfalcon/docs/CODE_MAP.md) 与 [openfalcon-hub/docs/CODE_MAP.md](openfalcon-hub/docs/CODE_MAP.md)（修改大文件后执行 `python3 scripts/gen-code-map.py` 刷新，`--check` 校验过期）。  
> **子仓速查指南**：[openfalcon/AGENTS.md](openfalcon/AGENTS.md) · [openfalcon-hub/AGENTS.md](openfalcon-hub/AGENTS.md) · [openfalcon-sdk/AGENTS.md](openfalcon-sdk/AGENTS.md) · 同级 Demo 指南 [../openfalcon-demos/AGENTS.md](../openfalcon-demos/AGENTS.md)。

---

## 1. 多仓拓扑与职责边界

注意工作区根目录下存在 **多个独立 `.git` 仓库**，提交/查看历史时务必用 `git -C <dir>`：

| 目录 | 独立 Git | `.gitmodules` 追踪 | 核心职责 |
| :--- | :--- | :--- | :--- |
| `.` | `POSC-PMC/OpenPenOS.git` | 根仓 | Linux 6.1 BSP (`boards/youdao-{x3s,p5}`)、`bootmenu/`、`drivers/`、`rootfs/build-debian-rootfs.sh`、`services/{openpen-aid,openpen-denial}`、`scripts/{check-contracts.sh,check-all.sh}`、`docs/re-archive/` |
| `openfalcon/` | `POSC-PMC/OpenFalcon.git` | **是** | 主运行时 C/C++、`libof_stock_sidecar.so`、内置 `apps/`、`profiles/*.json`、子引擎与 15 套主机单测 |
| `openfalcon-hub/` | `POSC-PMC/openfalcon-hub.git` | 否（`.gitignore` 忽略） | Rust 守护/工具 (`crates/{of-agent,of-ctl,of-relay,of-proto}`, ~21.4k LOC)、`bridge/ofbridge.c`、`miniapp/`、`scripts/publish-ota.sh` |
| `openfalcon-sdk/` | `POSC-PMC/OpenFalcon-SDK.git` | 否（`.gitignore` 忽略） | TS/JS SDK (`packages/{types,sdk,ui,ui-core,solid,solid-ui,vue,vue-ui,vite-plugin,cli}`)、`native/`、`flutter/`、`sim-runtime.js` |

`OpenPenOS/` 内不再嵌套第三方 Demo / 移植应用仓；所有 Demo 统一迁至平级目录 `../openfalcon-demos/`。

### 同级 Demo / 移植应用仓（`../openfalcon-demos/`，与 `OpenPenOS` 平级，零嵌套）

详情、环境变量覆盖与跨仓路径约定见 [../openfalcon-demos/AGENTS.md](../openfalcon-demos/AGENTS.md)：

| 应用目录 | 运行时范式 | Git 分支 / 远端 | 构建入口 | 关键备注 |
| :--- | :--- | :--- | :--- | :--- |
| `../openfalcon-demos/mcpe-openfalcon/` | Native Game v2 (`openfalcon_game.h` v2 + Bionic shim) | `main`（无 remote，2 submodule） | `tools/build-amr.sh` | 保留本地 APK 与 `build-of-x64/_deps/nlohmann_json_ext-src`；`glibc_229_compat.cpp` 有适配差异 |
| `../openfalcon-demos/nbcraft-openfalcon/` | Native Game v1 (OpenGL 1.1 shim) | `openfalcon-port`（`nbcraft-org/nbcraft.git`，4 submodule） | `platforms/openfalcon/build-amr.sh` | vendored 头文件/垫片为较早 v1 副本，与 `openfalcon/` 存在版本漂移 |
| `../openfalcon-demos/piliplus-openfalcon/` | Flutter 3.47.5 + `media-mpv-v1` | `openfalcon`（`POSC-PMC/piliplus-openfalcon.git`） | `tools/build-openfalcon-amr.sh` | 引用 `../../OpenPenOS/openfalcon-sdk/flutter/packages/*` 与 `build/.dl/flutter-sdk-3.47.5` |
| `../openfalcon-demos/mydouyin-openfalcon/` | Vue 2 Strip-UI + 纯 Go 托管守护进程 | `main`（无 remote） | `tools/build-amr.sh` | 上游 Go 源码隔离在 `.upstream/`（防 `make clean` 误删） |

---

## 2. 机型 × 编译产物共享矩阵（改代码必看防回归表）

**修改任何渲染/触控/GPU/Sidecar/HAL/Profile 代码前，必须核对受影响的同包兄弟机型：**

| 编译产物 | 架构 / libc / 显示后端 | 覆盖机型 (`platformId`) | GPU / 合成器 / Sidecar 拓扑差异 |
| :--- | :--- | :--- | :--- |
| **`openpenos`** | `aarch64` Bookworm / Wayland-GLES2 | `youdao-x3s` (`x3s_platform`)<br>`youdao-p5` (`almond_platform`) | 主线 Linux 6.1 + Panfrost。`rootfs/build-debian-rootfs.sh` 已修复为优先匹配 `${BOARD}-openpenos.json`，且 `boards/youdao-{p5,x3s}/openfalcon_profile.json` 已改为相对符号链接指向 `openfalcon/profiles/`（由 `scripts/check-contracts.sh` 守护） |
| **`p5-stock`** | `aarch64` `glibc<=2.29` (含 `GLIBC_2.17` math `.symver`) / `wayland` | **P5** (`almond_platform`)<br>**X3S** (`cherry3566_platform`)<br>**X3** (`cherry3326_platform`) | P5/X3S: RK3566 `wl_shell` + `glibc 2.29`（X3S 需 `x3s-extra-libs`）<br>**X3**: RK3326 **`glibc 2.27`**（需 `libjpeg.so.62` + `libpng16` shim） |
| **`x7p-stock`** | `aarch64` `glibc<=2.36` / `wayland` + 静态 Cairo | **X7P Std** (`popcorn_platform`)<br>**X7P Y02-1** (`y02_1_platform`)<br>**X7** (`orange_platform`)<br>**X6P Gen2** (`melon_pro_platform`)<br>**P6** (`olive_platform`) | **4 种相反拓扑共用同一二进制**：<br>• `popcorn`: DT GPU `okay`，无原厂 Mali，`admit_enabled=1`，自管 Weston + Sidecar `DrmEvdev`<br>• `y02_1`: 原厂 `g13p0` Mali 常驻 `/dev/mali0` + `yd_hal_tap` 去重怪癖，仍需加载 `pen_system_heap.ko`，自管 Weston + Sidecar `DrmEvdev`<br>• `orange`: DT GPU **`disabled`**，需 `admit_disabled=1`，DRM `480x960` (`960x266 @ yoffset=107`)，`hyn_ts tp_xoffset=113`<br>• `melon_pro` / `olive`: **原厂 Weston (`wayland-0`) 常驻** + `g13p0` Mali，直连客户端（无 `gpu-runtime`），Sidecar 走 **`xdg_wm_base`**（无 `wl_shell`） |
| **`x5-stock`** | `armv7l` `glibc 2.23` / `kms` (`OF_USE_DRM=OFF` = 直写 `fbdev`) + 静态 Cairo | **X5** (`coco_platform`)<br>**X6P Gen1** (`melon_platform`) | CV1826 32 位 `fbdev`，Sidecar `FbdevEvdev`，无硬件 GLES |
| **`r3-stock`** | `armv7l` Cortex-A7 `uClibc-ng` / `kms` (DRM dumb) + 静态 Cairo | **R3** (`y11_platform`) | `<256MB` 低内存档位、`640x172` 窄屏、Sidecar `FbdevEvdev` |

---

## 3. 常见任务 → 首读文件与精确行号（零 `grep` 直达表）

| 高频任务 | 首读文件与精确行号 | 补充文档 / 诊断命令 |
| :--- | :--- | :--- |
| **显示 / 弹幕掉帧** | `openfalcon/src/renderer/display_list.cpp` (`L887` `roundedContainerNeedsChildClip`, `L1008` `recordDomDisplayList`)；`wl_gles_renderer.cpp` (`L1169` `resolveTextTex`, `L1454` `resolveCanvasTex`, `L1531` `flushBatch`, `L1887` `replayDisplayList`, `L2259` `renderTargetPass`)；`wl_cairo_window.cpp` (`L1649` `replayDisplayList`, `L2076` `paintNode`, `L2293` `renderAndPresent`)；`src/layout/text_breaker.cpp` (`libunibreak` UAX #14 + 缓存)；`kms_display.cpp` (`L660` `blitCanvasToTarget`, `L898` `renderAndPresent`) | [POST_REFACTOR_REVIEW_AND_RENDER_ROADMAP.md](openfalcon/docs/POST_REFACTOR_REVIEW_AND_RENDER_ROADMAP.md) · [display-rendering-weston-and-greenui-re.md](docs/re-archive/display-rendering-weston-and-greenui-re.md) · `/displayDiag` |
| **触控偏移 / 去重** | `openfalcon/include/openfalcon/evdev_touch_tracker.h`（共享 5 槽位 MT-B + `yd_hal_tap` 去重 + 坐标映射）；`openfalcon/src/renderer/wl_cairo_window.cpp` (`L828` `initWaylandEvdevFallback`, `L872` `drainWaylandEvdevEvents`, `L2809` `exportTouchDiagJson`)；`kms_display.cpp` (`L421` `initTouch`, `L1118` `drainTslibEvents`, `L1199` `drainEvdevEvents`)；`src/dom/dom_input_events.cpp` (`L1365` `onTouch`) | `touch_filter_test` · `/touchDiag` · `/touchMode` |
| **物理按键 / 息屏 / 背光** | `openfalcon/src/hal/hal_input_keys.cpp` · `hal_key_policy.h` · `hal_display_power.cpp`；`openfalcon/src/runtime/power_manager.cpp`；`openfalcon/src/runtime/subengine_rpc_router.cpp` (`L183` `device.setBrightness`, `L700` `device.setBrightnessPercent`) | `openfalcon/docs/device-sleep-prevention.md` · `display_power_test` · `hal_input_audio_test` |
| **原厂 Sidecar / Hook** | `openfalcon/src/stock_sidecar/stock_sidecar_preload.cpp` · `sidecar_wayland_server.cpp` · `sidecar_virtual_drm_fb.cpp` · `sidecar_stock_hooks.cpp`；`openfalcon/src/runtime/stock_sidecar_coordinator.cpp`；`debug_http_server.cpp` (`L204` `/stock-diag`, `L218` `/sidecar-diag`)；`session_manager.cpp` (`L4338` `hibernateStockSidecar`) | `openfalcon/docs/STOCK_SIDECAR_RE_AND_ADAPTATION.md` · `sidecar_lifecycle_test` · `miniapp_cli sidecar-diag` |
| **Flutter / mpv 子引擎** | `openfalcon/src/flutter_subengine/main.cpp` (DMA-BUF 4 槽位环 + `EGL_KHR_fence_sync` + `GL_EXT_read_format_bgra`/NEON 回退)；`openfalcon/src/runtime/subengine_host.cpp` (`SCM_RIGHTS` FD 传输)；`openfalcon/src/media/{mpv_addon_runner.cpp,of_mpv_worker.c,openfalcon_mpv_bridge.c,gst_pipeline_underlay.cpp}` | `openfalcon/docs/ROCKCHIP_VPU_RGA_RE_AND_ACCEL.md` · `openfalcon-sdk/AGENTS.md` |
| **UI v2 (`of-ui-v2`) / Yoga** | `openfalcon/src/ui_v2/{ui_engine_v2.cpp,ui_v2_cmodule.cpp,ui_v2_bootstrap.h}` · `openfalcon/include/openfalcon/ui_engine_v2.h` | `ui_engine_v2_test` · `openfalcon-sdk/docs/ui/ui-v2-engine.md` |
| **VPN / 代理 / `of_daemon`** | `openfalcon/src/runtime/vpn_proxy.cpp` · `openfalcon/src/jsapi/system_jsapis.cpp` (`js_openfalcon_startDaemon`) | `vpn_proxy_test` · `openfalcon-sdk/docs/api/vpn-and-proxy.md` |
| **JSAPI 新增 / 排障** | `openfalcon/src/jsapi/system_jsapis.cpp` (`L282` `global`, `L1024` `systemInfo`, `L3221` Clipboard/IME/Dev)；`jsapi_audio_conn.cpp` (`L55`/`L537`)；`jsapi_pm_am.cpp` (`L54`)；`jsapi_ai_ocr_asr.cpp` (`L55`)；`jsapi_fs_storage.cpp` (`L44`/`L639`/`L760`)；`jsapi_crypto_zip_sqlite.cpp` (`L43`/`L679`/`L777`)；`jsapi_http_ws.cpp` (`L44`/`L1548`) | [CODE_MAP.md](openfalcon/docs/CODE_MAP.md) 第 2 节 · `/mod-diag` · `/trace` |
| **跨机型 Profile / OTA** | `openfalcon/profiles/*.json`；`openfalcon/src/platform/device_profile.cpp` (`L127` `applyStockCfgJson`, `L371` `applyDeviceProfileJsonText`, `L789` `exportEffectiveProfileDiagJson`)；`openfalcon-hub/scripts/publish-ota.sh` (`L126–L218`, `L303+`)；`openfalcon-sdk/packages/cli/src/presets.ts`（10 机型自动契约门禁） | `profile_matrix_test` · `./scripts/check-contracts.sh` · `miniapp_cli profile-diag` |
| **构建工具链 / 单测** | `openfalcon/Makefile` · `openfalcon/CMakeLists.txt`（主机单测静态库 `of_test_{platform,guardrail,hal}_core`）· `openfalcon/CMakePresets.json` · `openfalcon/cmake/toolchains/*.cmake` · `openfalcon/tools/lib/elf_closure_check.py` | `make check` · `make -C openfalcon check` · `python3 scripts/gen-code-map.py --check` |

---

## 4. 重构后模块与巨石文件行号速查表（直接 `StartLine`/`EndLine` 定点读，禁止全读）

### `openfalcon/src/runtime/`、`src/media/`、`src/hal/`（主运行时、护栏、VHAL 与 HAL）
- `crash_diagnostics.{h,cpp}` (**520 LOC**)：`CrashBreadcrumbs` (`.h:11`) / `CrashSink` (`.cpp:222`)
- `elf_abi_probe.{h,cpp}` (**627 LOC**)：`HostAbiCaps` (`.h:10`) / `FailedPluginDiag` (`.h:16`) / `getHostAbiCaps()`
- `subengine_host.{h,cpp}` (**177 / 1,502 LOC**)：`SubEngineCandidate` / `SubEngineHostController` / `subengine_ipc.h` (**441 LOC**，256KB 分片 IPC + `SCM_RIGHTS` FD 传输、`DmaBufSetup`/`DmaBufAck`、`InjectTestOcr`/`SyncStockToggle`)
- `app_plugin_inspector.{h,cpp}` (**60 / 627 LOC**)：单遍 `(workspaceDir, mtime)` 缓存扫描器（64KB 分块滑窗检测，替代 3 处重复全量扫描）
- `stock_sidecar_coordinator.{h,cpp}` (**158 / 333 LOC**)：`StockSidecar` 生命周期状态机、分级内存驻留与 `openfalcon-sysui` 覆盖免疫协调器（支撑 `/sidecar-diag`）
- `sidecar_lifecycle_test.cpp` (**272 LOC**)：分级驻留、覆盖免疫、`SidecarRegistry` 与 `AppPluginInspector` 跨块边界单测
- `guardrail_rules.{h,cpp}` (**72 / 521 LOC**)：零 QuickJS/JQuick 依赖的共享安全规则引擎（主运行时 + `libof_stock_sidecar.so` + VHAL 三端合一；区分 `FsGuardSurface::JsOrPluginFs` 与 `SidecarPreload`）
- `guardrail_policy.cpp` (**814 LOC**)：策略 JSON 持久化、`effectiveGuardrailModeForApp()` 多会话隔离、审计环与 `/guardrail`
- `cmodule_inspector.cpp` (**878 LOC**)：QuickJS CModule 包装、Vue 响应式防护、`/mod-diag` 与 `/trace`
- `aid_client.cpp` (**202 LOC**)：`openpen-aid` IPC 客户端（接入 `mini_json::parse`）
- `src/media/gst_pipeline_underlay.{h,cpp}` (**51 / 997 LOC**)：GStreamer 管线改写与 BGRx `<hole>` Underlay 帧桥（已解除 `renderer -> guardrail.h` 耦合）
- `vhal.cpp` (**1,959 LOC**) + `vhal_internal.h` (**23 LOC**) + `vhal_elf_patcher.cpp` (**189 LOC**，复用共享 `elf_got_patcher.{h,cpp}`，`PT_LOAD` 调用方归属与 `PT_GNU_RELRO` 恢复)
- `src/hal/`：`device_hal.cpp` (**467 LOC**，`HalWindowBridge` 解耦渲染器，统一 grip-hand 回调)、`hal_display_power.cpp` (**599 LOC**)、`hal_audio_route.cpp` (**785 LOC**，进程内 `AlsaDyn` + 有界非 Shell 探测)、`hal_connectivity.cpp` (**869 LOC**，`AF_BLUETOOTH` ioctl / `SIOCGIFADDR` / `wpa_supplicant` UNIX socket、可 join 异步扫描队列与 Buildroot DHCP 回退)、`hal_input_keys.cpp` (**301 LOC**)、`hal_key_policy.h` (**181 LOC**)、`display_power_test.cpp`、`hal_input_audio_test.cpp` (**225 LOC**)
- `guardrail_rules_test.cpp` (**255 LOC**)：三端规则对齐、多会话隔离与 VHAL PC 归属单测
- `vpn_proxy.cpp` (**846 LOC**) + `vpn_proxy_test.cpp` (**179 LOC**)：`VpnProxyManager`、单请求代理路由与受保护 VPN daemon 保活
- `native_game_sdk_test.cpp` (**355 LOC**)：Native Game SDK v2（8 槽位触控、4 槽位 DMA-BUF fence、`safeArea`）单测
- **`RuntimeHost`（Phase 9 已拆为 6 模块，`visibility("hidden")`）**：
  - `runtime_host.h` (**598 LOC**)：类声明、7 个嵌套结构体、模板 `withSessionLooperScope` 与共享状态
  - `main.cpp` (**2,159 LOC**，原 10,215 LOC)：`init` (`L8`)、`runLoop` (`L939`)、`falcon_entry` (`L1982`)、`main` (`L2156`)、Looper/AID/媒体回调排空
  - `session_manager.cpp` (**4,344 LOC**)：`dispatchPackageBridgeEventToSessions` (`L11`)、`launchApp` (`L399`)、`makeSessionHooks` (`L1501`)、`startAppServiceByKey` (`L2499`)、`pruneBackgroundSessions` (`L3162`)、`ensureStockSidecarAlive` (`L4246`)、`hibernateStockSidecar` (`L4338`)
  - `debug_http_server.cpp` (**1,752 LOC**)：`handleControlCommand` (`L105`，39 路由：`/profile-diag` `L200`、`/stock-diag` `L204`、`/sidecar-diag` `L218`、`/displayDiag` `L922`、`/touchDiag` `L931`、`/ime-diag` `L1574`)、`serializeDomTreeJson`
  - `subengine_rpc_router.cpp` (**889 LOC**)：`handleSubEngineRpc` (`L134`，43 RPC)、`buildUnifiedSystemSnapshotJson`、触控档位路由
  - `panel_slide_controller.cpp` (**862 LOC**)：`setShellModeOnMain` (`L296`)、`handlePanelPullMove` (`L517`)、`tickPanelSlide` (`L671`)、`renderOrCaptureScene` (`L689`)、IME OCR/LocalSend 同步

### `openfalcon/src/ui_v2/`（`ModernUiEngineV2` / `of-ui-v2`）
- `include/openfalcon/ui_engine_v2.h` (**582 LOC**)：引擎公共契约与节点/过渡类型
- `ui_engine_v2.cpp` (**3,017 LOC**)：Meta Yoga 标准 Web Flex、60fps 原生过渡、`VirtualList` 与 `Portal`/`Modal` 返回栈
- `ui_v2_cmodule.cpp` (**679 LOC**)：`of:ui` CModule 绑定
- `ui_v2_bootstrap.h` (**850 LOC**)：纯净 ES2020 非 DOM Web 全局引导
- `ui_engine_v2_test.cpp` (**1,691 LOC**)：UI v2 布局/回收/脏区/事件与过渡单测

### `openfalcon/src/jsapi/`（系统 JSAPI，Phase 9 已拆为 7 模块）
- `jsapi_internal.h` (**125 LOC**)：`JsApiHostContext` 与跨模块共享辅助声明
- `system_jsapis.cpp` (**5,535 LOC**，原 7,398 LOC)：`global` (`L282`)、`systemInfo` (`L1024`)、`batteryInfo` (`L1114`)、Clipboard/IME/Dev (`L3221`)
- `jsapi_audio_conn.cpp` (**905 LOC**)：`volume`/`soundPlayer` (`L55`)、`wifi`/`bluetooth`/`headSetInfo` (`L537`)
- `jsapi_pm_am.cpp` (**629 LOC**)：`pm`/`$am` (`L54`)、`updater`/`brightness`
- `jsapi_ai_ocr_asr.cpp` (**542 LOC**)：`ocr`/`scan`/`asr`/`voice`/`ai` (`L55`) 与 `dispatchAidEventToJs`
- `jsapi_fs_storage.cpp` (**1,020 LOC**)：`fs` (`L44`)、`path` (`L639`)、`storage` (`L760`)
- `jsapi_crypto_zip_sqlite.cpp` (**1,330 LOC**)：`crypto` (`L43`)、`zip` (`L679`)、`sqlite3` (`L777`)
- `jsapi_http_ws.cpp` (**2,356 LOC**)：`http`/`fetch` (`L44`)、RFC 6455 WebSocket (`L1548`)

### `openfalcon/src/stock_sidecar/`（已拆为 5 个内聚模块 + polyfill，零 `JS_`/`JQuick` 未定义符号）
- `sidecar_internal.h` (**377 LOC**)：跨模块共享状态、可见性收口与函数声明
- `stock_sidecar_preload.cpp` (**1,583 LOC**，原 7,237 LOC)：构造/析构、IPC 调度、护栏策略（共享 `guardrail_rules`）与合成器入口
- `sidecar_wayland_server.cpp` (**858 LOC**)：无头嵌入式 Wayland 合成器（`wl_shell` + `xdg_wm_base` + 触摸注入）
- `sidecar_virtual_drm_fb.cpp` (**1,831 LOC**)：虚拟 DRM / FBDEV / Evdev 后端与帧呈现
- `sidecar_posix_hooks.cpp` (**604 LOC**)：`LD_PRELOAD` POSIX/libc 拦截（文件/目录/命令/stat/ioctl）
- `sidecar_stock_hooks.cpp` (**369 LOC**)：原厂 `libfalcon.so` / `YDALAPI` / `greenui` 符号 Hook（`mini_json` / `yyjson` / `stock_dal_symbols`）
- `sidecar_qjs_polyfills.{h,cpp}` (**1,626 LOC**)：老版原厂 `libfalcon.so` QuickJS polyfill (`fs`/`path`/`storage`/`util`)

### `openfalcon/src/dom/` & `openfalcon/src/layout/`（Phase 10 拆分与三方库收敛）
- `jsfm_pre_vue.js` (**2,136 LOC**) & `jsfm_post_vue.js` (**2,443 LOC**)：独立 JS 引导源码（由 `tools/gen_jsfm_header.py` 构建期生成头文件，取代原 `jsfm_bootstrap.h`）
- `dom_video.cpp` (**1,642 LOC**)：`<video>` 外部解码 worker（FFmpeg / mpv / gst）
- `dom_bindings.cpp` (**2,601 LOC**，原 5,299 LOC) + `dom_internal.h` (**22 LOC**)：QuickJS 引导、DOM 树/样式变更、KV 与诊断
- `dom_canvas2d.cpp` (**594 LOC**)：Canvas 2D FNV-1a opcode 分发 + 设备空间脏子矩形追踪（配合 `resolveCanvasTex` 局部 `glTexSubImage2D` 上传）
- `dom_input_events.cpp` (**2,282 LOC**)：命中测试、`tickAnimations` (`L1085`)、`onTouch` (`L1365`) 与按键/生命周期派发
- `flexbox.cpp` (**1,012 LOC**，原 2,202 LOC) + `css_parser.cpp` (**1,339 LOC**，栈归一化 + 编译期去冲突 FNV-1a `switch` 分发) + `text_breaker.{h,cpp}` (**49 / 401 LOC**，`libunibreak 6.1` UAX #14 + 词元/段落缓存) + `richtext.cpp` (**1,504 LOC**)

### `openfalcon/src/renderer/` & `openfalcon/src/platform/`
- `src/platform/self_weston_supervisor.{h,cpp}` (**549 LOC**)：`loadKernelModuleFile` (`L86`, `SYS_finit_module`)、`killStaleSelfWestonProcesses` (`L108`) 与 RK3562 自管 Weston 启动
- `include/openfalcon/{evdev_touch_tracker.h,display_list.h}` & `src/renderer/display_list.cpp` (**1,019 LOC**)：Phase 9 统一 5 槽位 `evdev` 多点触控状态机与后端无关 `DisplayList` 录制层
- `src/renderer/wl_cairo_window.cpp` (**2,837 LOC**，原 5,530 LOC)：`WlCairoWindow::init` (`L888`)、`replayDisplayList` (`L1649`)、`paintNode` (`L2076`)、`renderAndPresent` (`L2293`)
- `src/renderer/window_image_cache.cpp` (**1,395 LOC**) & `window_overlays.cpp` (**868 LOC**) & `wl_window_internal.h` (**23 LOC**)：图片解码/缓存与 Toast/HeadsUp/IME/PowerMenu/IntentChooser 系统覆盖层
- `src/renderer/wl_gles_renderer.cpp` (**2,503 LOC**)：`resolveTextTex` (`L1169`)、`resolveCanvasTex` (`L1454`, 脏子矩形局部上传)、`flushBatch` (`L1531`)、`replayDisplayList` (`L1887`)、`paintNodeGl` (`L2222`)、`renderTargetPass` (`L2259`)
- `src/renderer/kms_display.cpp` (**1,441 LOC**)：复用 `EvdevTouchTracker`、`renderAndPresent` (`L898`)、`drainEvdevEvents` (`L1199`)
- `src/platform/runtime_env.cpp` (**133 LOC**) + `include/openfalcon/runtime_env.h`：`RuntimeEnvConfig` 环境变量统一收口
- `src/platform/device_profile.cpp` (**1,182 LOC**，原 1,985 LOC)：`applyStockCfgJson` (`L127`)、`inferModelFromSkuAndScreenWithDt` (`L222`)、`applyDeviceProfileJsonText` (`L371`)、`exportEffectiveProfileDiagJson` (`L789`)、`evaluatePlatformProfileForTest` (`L1097`)、`detectPlatformProfile` (`L1112`)
- `src/platform/sys_config_store.cpp` (**351 LOC**)：从 `include/openfalcon/device_identity.h` (**94 LOC**) 下沉的文件 I/O 与 `/dev/vendor_storage` `ioctl`
- `src/platform/{elf_got_patcher,mini_json,stock_dal_symbols}.cpp` (**261 / 219 / 329 LOC**，头文件 `41 / 55 / 55 LOC`)：零 QuickJS/JQuick 依赖的共享 GOT/PLT 补丁器、基于 `third_party/yyjson` (`0.13.0`, MIT) 的统一 JSON 层（同步收口 `jquick_json.cpp` 459 LOC、`flutter_subengine`、`sidecar_stock_hooks`、`openpenos_platform`、`miniapp_cli`）与原厂 DAL 符号/守卫页（`PROT_NONE`）层
- `src/platform/stock_ocr_voice.cpp` (**1,267 LOC**) & `stock_platform.cpp` (**669 LOC**) & `stock_integration_test.cpp` (**355 LOC**)：原厂 OCR/离线语音 Hook（仅驱动本地离线 ASR，禁用原厂云端语音接口）、统一 `DeviceHalHub` 屏幕/握持手势集成与 Phase 5/10 单测
- `src/platform/sidecar_registry.{h,cpp}` (**97 / 609 LOC**)：统一 Addon/Worker/GPU-runtime 发现（`addons/<id>` 规范布局 + 顶层兼容回退）、`addon.json` 解析与 `StockSidecar` 分级驻留阈值计算
- `src/platform/{vfs_storage,app_manifest,runtime_capabilities,shell_prefs,edge_gesture}.cpp` (**292 / 201 / 250 / 194 / 163 LOC**)：VFS 沙箱、清单缓存、能力矩阵、Shell 偏好、边缘手势
- `include/openfalcon/{dom_style_fastpath.h,dirty_region.h}` & `third_party/{stb/stb_rect_pack.h,yyjson,libunibreak}`：Phase 7 动画快车道、零依赖脏矩形/局部旋转、分页字形图集（16 槽位 VBO Ring + 圆角安全内区裁剪省略）、Phase 8 SubEngine `SCM_RIGHTS` / DMA-BUF / fence 零拷贝管线与 Phase 10 `yyjson`/`libunibreak` 收敛（由 `render_pipeline_test` 848 LOC 覆盖）

### `openfalcon-hub/` 关键入口（详见 [openfalcon-hub/AGENTS.md](openfalcon-hub/AGENTS.md) 与 [openfalcon-hub/docs/CODE_MAP.md](openfalcon-hub/docs/CODE_MAP.md)）
- `crates/of-proto/src/{addons,ipc,tunnel,ota,recon,news}.rs`（单源 `KNOWN_ADDON_SPECS` 与协议定义）
- `crates/of-agent/src/`：`{switcher,drm_cleanup,storage,hub_pkg_locator,remote,tunnel_exec,screenshot,lan,pkg_scanner,desktop_prefs,guardrail_prefs,recon,mem_swap,news,tls_http,watchdog}.rs` 与 `updater/{mod,runtime_ota,hub_self_ota,tests}.rs`
- `crates/of-ctl/src/{main,client,bundle,cmd_adapt,cmd_remote,cmd_ops}.rs` · `crates/of-relay/src/{main,security,http_api,ws_broker}.rs`
- `miniapp/src/{pages/index.vue,components/*Tab.vue,styles/hub.less,utils/formatters.ts,version.ts}` · `miniapp/src-stock/app.js` · `miniapp/vite.config.ts`
- `scripts/publish-ota.sh`（flavor 打包、`addon_defs` 与 27 条路由表）

---

## 5. 跨机型修改 7 条铁律

1. **共包校验**：改 `x7p-stock` 必须同时推演 **自管 Weston DRM（X7/X7P-Std/Y02-1）** 与 **原厂 Weston 直连（X6P-RK3562/P6）**；改 `p5-stock` 必须兼顾 **glibc 2.29（P5/X3S）** 与 **glibc 2.27（X3）**。
2. **X6 Pro 同名双平台**：涉及“X6 Pro”先确认 SoC——`melon_platform` = 32 位 CV1826 (`x5-stock`)；`melon_pro_platform` = 64 位 RK3562 (`x7p-stock`)。
3. **RK3562 四变体 GPU/DT**：绝不写死 `/dev/mali0` 或假设 DT `okay`；`finit_module` 返回 `EEXIST` 必须用 `/sys/module/<name>` 二次验证真实驻留。
4. **低内存与窄屏守卫**：`R3` 等 `<256MB` 机型禁用高内存视频/多常驻路径；`openfalcon-sysui` / `openpen-home` 修改必须兼容 `640x172`（R3）与 `800x254`（X3S/X5）。
5. **配置源唯一性**：硬件差异优先收敛进 `openfalcon/profiles/*.json` 的 `RuntimePlatformProfile` 字段/quirk，不在渲染器/HAL 硬编码 `boardId`；改动 profile 时同步核对 `openfalcon-hub/scripts/publish-ota.sh` 与 `openfalcon-sdk/packages/cli/src/presets.ts`。
6. **双仓共享文件同步**：修改 `openfalcon_game.h` 或 `glibc_229_compat.cpp` 时必须同步 `openfalcon/` 与 `openfalcon-sdk/`（双向漂移已修复，并由 `scripts/check-contracts.sh` 字节级校验强制门禁）。
7. **libc / `_STAT_VER_LINUX` 边界**：`uClibc-ng`、ARM32 `glibc 2.23`、AArch64 `glibc 2.27/2.29`、AArch64 `glibc 2.36` 混编时留意符号版本与 `stat64` 结构布局。

---

## 6. IDA Pro 9.3 逆向工作流（先查缓存再跑分析）

- **工具路径**：`/home/xiaoheng/ida-pro-9.3/`（`idat` 无头命令行 / `idalib/python` API）。
- **硬规则**：启动 IDA 前**先查 [docs/re-archive/README.md](docs/re-archive/README.md)、`ls build/ida-cache/`（已有 22 个预分析 `.i64`，461 MB）与 `build/re-dumps/`**；严禁将原厂二进制、`.i64` 或大段反编译 dump 提交进 Git。
- **2 秒增量查询现有 `.i64` 模板**：
  ```bash
  TVHEADLESS=1 /home/xiaoheng/ida-pro-9.3/idat -A \
    -S"docs/re-archive/scripts/ida_dump_x7p_gpu.py build/re-dumps/out.txt" \
    build/ida-cache/<target>.i64
  ```
  > 显示/Weston/greenui 管线只读脚本：`docs/re-archive/scripts/ida_dump_display_pipeline.py`。只读查询脚本结尾应调用 `idaapi.set_database_flag(idaapi.DBFL_KILL)` 与 `idc.qexit(0)`，避免写回损坏缓存或挂起不退出。

---

## 7. 本地构建、诊断与统一回归门禁

```bash
# 一键全量门禁（契约校验 + OpenFalcon Host 15 套 C++ 单测 + openfalcon-hub Rust 单测）
make check                    # 等价于 ./scripts/check-all.sh

# 校验 / 刷新自动生成的符号行号速查表（修改大文件后执行）
python3 scripts/gen-code-map.py --check
python3 scripts/gen-code-map.py

# 仅跑 OpenFalcon Host 单测（15 套）
make -C openfalcon check

# 仅跑静态契约门禁（双仓共享文件、Board Profile 符号链接、12 份 JSON 与 OTA 路由校验）
./scripts/check-contracts.sh

# 真机/本地诊断当前生效配置、能力枚举、来源溯源与环境变量
miniapp_cli profile-diag      # 对应运行时 HTTP 调试端点 /profile-diag
miniapp_cli stock-diag        # 对应运行时 HTTP 调试端点 /stock-diag（DAL 符号与 OCR/语音状态）
miniapp_cli sidecar-diag      # 对应运行时 HTTP 调试端点 /sidecar-diag（Sidecar 驻留、插件缓存与 addons 状态）

# 交叉编译原厂目标（在 openfalcon/ 内执行）
make -C openfalcon p5-stock -j$(nproc)   # P5 / X3S / X3
make -C openfalcon x7p-stock -j$(nproc)  # X7P Std / Y02-1 / X7 / X6P-RK3562 / P6
make -C openfalcon x5-stock -j$(nproc)   # X5 / X6P-CV1826
make -C openfalcon r3-stock -j$(nproc)   # R3
```
