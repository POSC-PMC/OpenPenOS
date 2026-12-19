# OpenPenOS / OpenFalcon Agent 协作速查指南

> **用途**：供新启动的 Agent 在 **15 秒内**建立全局心智模型，禁止一上来全盘 `find`/`grep` 或整文件通读万行巨石代码。  
> **深度复盘与重构规划**：见 [openfalcon/docs/ARCHITECTURE_REVIEW_AND_ROADMAP.md](openfalcon/docs/ARCHITECTURE_REVIEW_AND_ROADMAP.md)。

---

## 1. 多仓拓扑与职责边界

注意工作区根目录下存在 **多个独立 `.git` 仓库**，提交/查看历史时务必用 `git -C <dir>`：

| 目录 | 独立 Git | `.gitmodules` 追踪 | 核心职责 |
| :--- | :--- | :--- | :--- |
| `.` | `POSC-PMC/OpenPenOS.git` | 根仓 | Linux 6.1 BSP (`boards/youdao-{x3s,p5}`)、`bootmenu/`、`drivers/`、`rootfs/build-debian-rootfs.sh`、`services/{openpen-aid,openpen-denial}`、`scripts/`、`docs/re-archive/` |
| `openfalcon/` | `POSC-PMC/OpenFalcon.git` | **是**（当前 `5da5b0c`） | 主运行时 C/C++ (~119.5k LOC)、`libof_stock_sidecar.so`、内置 `apps/`、`profiles/*.json`、子引擎与主机单测 |
| `openfalcon-hub/` | `POSC-PMC/openfalcon-hub.git` | 否 | Rust 守护/工具 (`crates/{of-agent,of-ctl,of-relay,of-proto}`, ~21.4k LOC)、`bridge/ofbridge.c`、`miniapp/`、`scripts/publish-ota.sh` |
| `openfalcon-sdk/` | `POSC-PMC/OpenFalcon-SDK.git` | 否 | TS/JS SDK (`packages/{types,sdk,ui,vite-plugin,cli}`, ~18.1k LOC)、`native/`、`flutter/`、`sim-runtime.js` |
| `piliplus-openfalcon/` | `POSC-PMC/piliplus-openfalcon.git` | 否 | 第三方 Flutter 客户端移植 |

---

## 2. 机型 × 编译产物共享矩阵（改代码必看防回归表）

**修改任何渲染/触控/GPU/Sidecar/HAL/Profile 代码前，必须核对受影响的同包兄弟机型：**

| 编译产物 | 架构 / libc / 显示后端 | 覆盖机型 (`platformId`) | GPU / 合成器 / Sidecar 拓扑差异 |
| :--- | :--- | :--- | :--- |
| **`openpenos`** | `aarch64` Bookworm / Wayland-GLES2 | `youdao-x3s` (`x3s_platform`)<br>`youdao-p5` (`almond_platform`) | 主线 Linux 6.1 + Panfrost。**注意已知坑**：`rootfs/build-debian-rootfs.sh:939-945` 对 `youdao-p5` 找不到 `openfalcon/profiles/youdao-p5.json`（实名 `youdao-p5-openpenos.json`），会误退回过期的 `boards/youdao-p5/openfalcon_profile.json` |
| **`p5-stock`** | `aarch64` `glibc<=2.29` (含 `GLIBC_2.17` math `.symver`) / `wayland` | **P5** (`almond_platform`)<br>**X3S** (`cherry3566_platform`)<br>**X3** (`cherry3326_platform`) | P5/X3S: RK3566 `wl_shell` + `glibc 2.29`（X3S 需 `x3s-extra-libs`）<br>**X3**: RK3326 **`glibc 2.27`**（需 `libjpeg.so.62` + `libpng16` shim） |
| **`x7p-stock`** | `aarch64` `glibc<=2.36` / `wayland` + 静态 Cairo | **X7P Std** (`popcorn_platform`)<br>**X7P Y02-1** (`y02_1_platform`)<br>**X7** (`orange_platform`)<br>**X6P Gen2** (`melon_pro_platform`)<br>**P6** (`olive_platform`) | **4 种相反拓扑共用同一二进制**：<br>• `popcorn`: DT GPU `okay`，无原厂 Mali，`admit_enabled=1`，自管 Weston + Sidecar `DrmEvdev`<br>• `y02_1`: 原厂 `g13p0` Mali 常驻 `/dev/mali0` + `yd_hal_tap` 去重怪癖，仍需加载 `pen_system_heap.ko`，自管 Weston + Sidecar `DrmEvdev`<br>• `orange`: DT GPU **`disabled`**，需 `admit_disabled=1`，DRM `480x960` (`960x266 @ yoffset=107`)，`hyn_ts tp_xoffset=113`<br>• `melon_pro` / `olive`: **原厂 Weston (`wayland-0`) 常驻** + `g13p0` Mali，直连客户端（无 `gpu-runtime`），Sidecar 走 **`xdg_wm_base`**（无 `wl_shell`） |
| **`x5-stock`** | `armv7l` `glibc 2.23` / `kms` (`OF_USE_DRM=OFF` = 直写 `fbdev`) + 静态 Cairo | **X5** (`coco_platform`)<br>**X6P Gen1** (`melon_platform`) | CV1826 32 位 `fbdev`，Sidecar `FbdevEvdev`，无硬件 GLES |
| **`r3-stock`** | `armv7l` Cortex-A7 `uClibc-ng` / `kms` (DRM dumb) + 静态 Cairo | **R3** (`y11_platform`) | `<256MB` 低内存档位、`640x172` 窄屏、Sidecar `FbdevEvdev` |

---

## 3. 巨石文件行号速查表（直接 `StartLine`/`EndLine` 定点读，禁止全读）

### `openfalcon/src/runtime/main.cpp` (13,198 LOC)
- `L206`: `struct CrashBreadcrumbs` / `L277`: `struct CrashSink`
- `L693`: `struct HostAbiCaps` / `L871`: `struct FailedPluginDiag`
- `L1205`: `struct SubEngineCandidate` / `L1631`: `class SubEngineHostController`
- `L3023–L13020`: **`class RuntimeHost`**（关键方法锚点）：
  - `L3846`: `dispatchPackageBridgeEventToSessions` / `L4315`: `setShellModeOnMain`
  - `L4772`: `launchApp` / `L5688`: `runLoop`
  - `L6502`: `makeSessionHooks` / `L7491`: `startAppServiceByKey`
  - `L9386`: `pruneBackgroundSessions` / `L10005`: `handleControlCommand` (HTTP 调试服务)
  - `L12062`: `handlePanelPullMove` / `L12234`: `renderOrCaptureScene` / `L12732`: `hibernateStockSidecar`
- `L13021`: `falcon_entry` / `L13195`: `main`

### `openfalcon/src/jsapi/system_jsapis.cpp` (12,038 LOC)
- `L59–L68`: 全局单例指针 (`g_win`, `g_pkg`, `g_pwr`, `g_hooks`, `g_shellCancelFlags`)
- `L1623`: `WifiScanEntry` / `L2093`: `HttpCurlApi`（`L2033` `g_httpCancelMutex`）
- `L4027`: `extractFsPathArg`（FS/VFS） / `L4743`: `serializeJsStorageValue`（KV）
- `L4934`: `Md5Ctx`（Crypto） / `L5571`: `ZipWrap` / `L5668`: `SqliteApi`
- `L6194`: `ModSpec`（C 模块追踪） / `L6977`: `WsSessionState`（`L7003` `g_wsRegistryMtx`）
- `L7660`: `registerAidEventListener`（OCR/ASR） / `L8140`: `ServiceProxyEntry`

### `openfalcon/src/stock_sidecar/stock_sidecar_preload.cpp` (7,237 LOC)
- `L219`: `enum class SidecarDisplayMode` / `L1848`: `wl_shell` / `L1912`: `xdg_wm_base`
- `L3136`: `detectStockDisplayMode` / `L3189`: `initStockSidecar` constructor
- `L5728–L5895`: `__xstat` / `stat64` / `fstatat64` 拦截 / `L5909–L6060`: 原厂 C++ 符号 Hook

### `openfalcon/src/dom/dom_bindings.cpp` (6,917 LOC)
- `L1454–L1638`: Canvas 2D 批处理与图像读写 / `L5314–L6720`: `<video>`（FFmpeg / mpv / gst worker）

### `openfalcon/src/renderer/wl_cairo_window.cpp` (5,720 LOC)
- `L1541`: `loadKernelModuleFile` (`SYS_finit_module`) / `L1563`: `killStaleSelfWestonProcesses`
- `L1727–L1950`: RK3562 Mali `.ko` 加载与自管 Weston 启动 / `L2321`: `WlCairoWindow::init` / `L5356`: `renderAndPresent`

### `openfalcon/src/platform/device_profile.cpp` (1,985 LOC)
- `L126`: `applyStockCfgJson` / `L221`: `inferModelFromSkuAndScreenWithDt` / `L361`: `applyDeviceProfileJsonText`
- `L635–L970`: VFS `storage://` 路径解析 / `L973`: manifest 缓存 / `L1144–L1385`: 能力矩阵与 addon 探测
- `L1410`: `detectPlatformProfile` / `L1658`: `shellPrefsPath` / `L1833`: `EdgeGestureRecognizer`

### `openfalcon-hub/` 关键入口
- `crates/of-agent/src/{switcher.rs,updater.rs,recon.rs,remote.rs,storage.rs,guardrail_prefs.rs,desktop_prefs.rs}`
- `scripts/publish-ota.sh`（`L126–L218` 按 flavor 打包，`L303+` 路由表）

---

## 4. 跨机型修改 7 条铁律

1. **共包校验**：改 `x7p-stock` 必须同时推演 **自管 Weston DRM（X7/X7P-Std/Y02-1）** 与 **原厂 Weston 直连（X6P-RK3562/P6）**；改 `p5-stock` 必须兼顾 **glibc 2.29（P5/X3S）** 与 **glibc 2.27（X3）**。
2. **X6 Pro 同名双平台**：涉及“X6 Pro”先确认 SoC——`melon_platform` = 32 位 CV1826 (`x5-stock`)；`melon_pro_platform` = 64 位 RK3562 (`x7p-stock`)。
3. **RK3562 四变体 GPU/DT**：绝不写死 `/dev/mali0` 或假设 DT `okay`；`finit_module` 返回 `EEXIST` 必须用 `/sys/module/<name>` 二次验证真实驻留。
4. **低内存与窄屏守卫**：`R3` 等 `<256MB` 机型禁用高内存视频/多常驻路径；`openfalcon-sysui` / `openpen-home` 修改必须兼容 `640x172`（R3）与 `800x254`（X3S/X5）。
5. **配置源唯一性**：硬件差异优先收敛进 `openfalcon/profiles/*.json` 的 `RuntimePlatformProfile` 字段/quirk，不在渲染器/HAL 硬编码 `boardId`；改动 profile 时同步核对 `openfalcon-hub/scripts/publish-ota.sh` 与 `openfalcon-sdk/packages/cli/src/presets.ts`。
6. **双仓共享文件同步**：修改 `openfalcon_game.h` 或 `glibc_229_compat.cpp` 时必须同步 `openfalcon/` 与 `openfalcon-sdk/`（当前 `glibc_229_compat.cpp` 存在双向漂移，见复盘文档 Bug #2）。
7. **libc / `_STAT_VER_LINUX` 边界**：`uClibc-ng`、ARM32 `glibc 2.23`、AArch64 `glibc 2.27/2.29`、AArch64 `glibc 2.36` 混编时留意符号版本与 `stat64` 结构布局。

---

## 5. IDA Pro 9.3 逆向工作流（先查缓存再跑分析）

- **工具路径**：`/home/xiaoheng/ida-pro-9.3/`（`idat` 无头命令行 / `idalib/python` API）。
- **硬规则**：启动 IDA 前**先查 [docs/re-archive/README.md](docs/re-archive/README.md)、`ls build/ida-cache/`（已有 20 个预分析 `.i64`，453 MB）与 `build/re-dumps/`**；严禁将原厂二进制、`.i64` 或大段反编译 dump 提交进 Git。
- **2 秒增量查询现有 `.i64` 模板**：
  ```bash
  TVHEADLESS=1 /home/xiaoheng/ida-pro-9.3/idat -A \
    -S"docs/re-archive/scripts/ida_dump_x7p_gpu.py build/re-dumps/out.txt" \
    build/ida-cache/<target>.i64
  ```
  > 只读查询脚本结尾应调用 `idaapi.set_database_flag(idaapi.DBFL_KILL)` 与 `idc.qexit(0)`，避免写回损坏缓存或挂起不退出。

---

## 6. 本地构建与最小回归验证命令

```bash
# OpenFalcon Host 构建与 C++ 单测
cmake -S openfalcon -B openfalcon/build/host && cmake --build openfalcon/build/host --parallel
./openfalcon/build/host/ime_engine_test && \
./openfalcon/build/host/touch_filter_test && \
./openfalcon/build/host/pkg_security_test

# OpenFalcon Hub Rust 单测
cargo test --manifest-path openfalcon-hub/Cargo.toml

# 交叉编译原厂目标（在 openfalcon/ 内执行）
make -C openfalcon p5-stock -j$(nproc)   # P5 / X3S / X3
make -C openfalcon x7p-stock -j$(nproc)  # X7P Std / Y02-1 / X7 / X6P-RK3562 / P6
make -C openfalcon x5-stock -j$(nproc)   # X5 / X6P-CV1826
make -C openfalcon r3-stock -j$(nproc)   # R3
```
