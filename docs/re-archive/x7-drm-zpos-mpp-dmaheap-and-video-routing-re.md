# X7 DRM `zpos` / MPP `dma_heap` 退出污染与原厂视频播放器路由逆向笔记

> **关联工单**：X7 (`orange_platform`, RK3562, Linux `5.10.160`, `OpenFalcon 0.2.18`) 打开一次 OpenFalcon 后即使退出切回原厂系统，所有播放器均失效，必须重启词典笔才恢复；P5 (`almond_platform`) 上 `8001687764241400` 播放视频跳转黑屏。  
> **缓存 `.i64` 来源**：`build/ida-cache/x7_orange_libfalcon.i64`、`build/ida-cache/weston_drm_backend.i64`、`build/ida-cache/pen_gpu_platform.i64`、`build/ida-cache/bifrost_kbase.i64`（均忽略于 `.gitignore`）。

---

## 1. X7 干净启动基线与原厂视频栈 (`libfalcon.so`)

X7 (`orange_platform`) 与 X7P 标准版 (`popcorn_platform`) 在干净启动时具有以下特征：
- **无**原厂 Weston (`/var/run/wayland-0` 不存在)。
- **无**原厂固件 Mali (`/usr/lib/libmali.so.1` 与 `/dev/mali0` 不存在)。
- **无** `/dev/dma_heap/system` 节点。

从 `x7_orange_libfalcon.i64` 提取的原厂显示与视频管线：
1. **`greenui::DRMNativeWindow`**：
   - 使用传统 `drmModeSetPlane` 提交 `AR24`/`XR24` UI 平面（通常选第一个支持 `XR24` 的 `plane[0]`）。
   - 初始化时仅通过 `drmModeObjectSetProperty` 将 **`plane[0].zpos` 设为 `3`**，依赖次级叠加平面（`plane[1..3]`）保持开机默认状态：`crtc_id=0, fb_id=0` 且 `zpos < 3`（升序 `0, 1, 2`）。
2. **`JQuick::gst::GStreamerVideoView` & `JQuick::gst::VideoPlayer`**：
   - `GStreamerVideoView::onDraw` 在 UI 平面上挖出 `0x00000000` (`kClear`) 透明洞。
   - `VideoPlayer` 下层使用 `kmssink driver-name=rockchip` 将 VPU 硬解帧投射到次级 overlay 平面（`zpos < 3`），音频走 `alsasink`（`speaker` / `bluealsa:DEV=...`）。

---

## 2. 退出后所有播放器失效的两大持久污染根因

### 2.1 `pen_system_heap.ko` (`/dev/dma_heap/system`) 劫持 `librockchip_mpp.so.0`
- `bootstrapSelfManagedWestonSession()` 启动自管 Weston + Mali `g29p1` 时会临时加载 `pen_gpu_power.ko`、`pen_gpu_platform.ko` (`admit_disabled=1 trial=6f70656e66616c63`)、`bifrost_kbase.ko` 与 **`pen_system_heap.ko`**。
- `pen_system_heap.ko` 创建 `/dev/dma_heap/system`（64 MiB 单块 / 128 MiB 缓冲池，带缓存 `GFP_HIGHUSER` scatter-gather heap），仅用于满足 Mali `g29p1` GBM/EGL 初始化。
- X7 (`Linux 5.10.160`) 上的 `/usr/lib/librockchip_mpp.so.0`（GStreamer `mppvideodec` 与 FFmpeg/rkmpp 共用）包含 `allocator_dma_heap.c`：
  - 干净启动时 `/dev/dma_heap/system` 不存在，MPP 自动退回 `allocator_drm` (`/dev/dri/card0` + `/dev/mpp_service`)。
  - OpenFalcon 退出后若 `pen_system_heap.ko` 仍驻留，新启动的任何播放器加载 `librockchip_mpp.so.0` 时，其 constructor `dma_heap_init()` 会打开 `/dev/dma_heap/system`，并通过 `try_flip_flag(MPP_ALLOC_FLAG_CACHABLE)` 将 `system-uncached` 请求重映射至非 CMA 的带缓存 scatter-gather 缓冲，导致 VPU/RGA/`kmssink` 导入失败或触及 64 MiB 上限。
- 此外，残留的 `pen_gpu_platform.ko` (`trial=6f70656e66616c63`) + `bifrost_kbase.ko` 也会阻断其他带独立 `pen-gpu-owner` trial 的原厂应用。

**安全卸载顺序与机型守卫（铁律 1/3）**：
1. **绝对前置守卫**：若 `/usr/lib/libmali.so.1` 存在，**立即跳过所有模块卸载**，保护 `y02_1`、`melon_pro`、`olive` 原厂固件 `g13p0` Mali。
2. 在 OpenFalcon 与自管 Weston 全部退出后，通过 `SYS_delete_module(..., O_NONBLOCK)`（遇 `EBUSY`/`EAGAIN` 重试最多 `10 × 30ms`）：
   1. 卸载 `pen_system_heap`（移除 `/dev/dma_heap/system`）。
   2. 读取 `/sys/module/pen_gpu_platform/parameters/trial`：仅当值（trim、忽略大小写）等于 OpenFalcon 专属令牌 `"6f70656e66616c63"`（`"openfalc"` 十六进制）时，依次卸载 `bifrost_kbase` -> `pen_gpu_platform` -> `pen_gpu_power`。

### 2.2 Weston 10 原子 KMS `WDRM_PLANE_ZPOS` 状态泄漏
从 `weston_drm_backend.i64` 反编译确认：
- Weston 10 的 `drm_output_propose_state` (`0x27f70`) 会将提升的叠加平面 `WDRM_PLANE_ZPOS` 设为 `zpos_max (3)`。
- 在 `drm_output_deinit_planes` (`0x21cc4`) 中，当 `b->atomic_modeset != 0` 时 **Weston 完全跳过 `drm_plane_reset_state`**；Linux DRM 内核也不会在 `close(drm_fd)` 时复位 plane 属性。
- 导致退出后次级平面可能残留 `zpos = 3` 或激活的 `CRTC_ID`/`FB_ID`，与原厂 `DRMNativeWindow` (`plane[0].zpos = 3`) 冲突或遮挡 `kmssink` 下层视频。

**两阶段无冲突恢复流程**（纯 Linux DRM UAPI `ioctl`，零 `libdrm` 依赖）：
- **绝对前置守卫**：若 `/var/run/wayland-0` 存在（原厂 Weston 机型 `melon_pro`/`olive`），**立即跳过**。
- 打开 `/dev/dri/card0` (`O_RDWR | O_CLOEXEC`) -> `DRM_IOCTL_SET_MASTER`（尽力）-> 开启 `DRM_CLIENT_CAP_UNIVERSAL_PLANES` -> 获取 plane 列表 `[p_0..p_{n-1}]`：
  1. **Pass 1**：对所有次级平面 `i >= 1` 调用 `DRM_IOCTL_MODE_SETPLANE` (`crtc_id=0, fb_id=0`) 解绑。
  2. **Pass 2**：对每个平面 `i >= 0` 查询 `"zpos"` 属性范围 `[min, max]`，通过 `DRM_IOCTL_MODE_OBJ_SETPROPERTY` 将 `zpos` 恢复为 `clamp(i, min, max)`（典型 `0, 1, 2, 3`）。
- 最后 `DRM_IOCTL_DROP_MASTER` 并关闭 FD。

该逻辑同时部署在：
- `openfalcon-hub/crates/of-agent/src/switcher.rs`（`restore_stock_runtime()` 与 `emergency_force_restore_stock()`）
- `openfalcon/src/platform/self_weston_supervisor.cpp`（`stopSelfManagedWestonSession()`）

---

## 3. 原厂系统视频播放器 (`8001661999525016`) 调用契约与 OpenFalcon 拦截架构

在已连接 P5 (`2D11000004118617`, `almond_platform`) 上通过 `miniapp_cli disasm` 实测第三方应用 `8001687764241400` (`apps_bilis` / `VideoPlayer.mixins[0].methods`)：
- **在线视频**：构造本地代理 `http://127.0.0.1:18180/__video_proxy__/...` 后调用：
  ```js
  $falcon.navTo("falcon://8001661999525016/index", { url: proxyUrl, title: this.videoTitle || "" });
  ```
  随后 `closeSelfPage()` 返回 `apps_bilis` 并保持 `127.0.0.1:18180` 代理常驻后台。
- **本地视频**：调用 `shell.openSystemVideo(videoPath, title)` 与 `$falcon.navTo("falcon://8001661999525016/index", { url: path, title })`。
- **原黑屏原因**：`openfalcon/src/runtime/session_manager.cpp` 此前仅在磁盘不存在 `8001661999525016` 时回退到 `openfalcon-video`，导致原厂设备仍将其路由至 `StockSidecar`，产生无帧 `0x00000000` 黑屏洞。

**当前统一路由架构（内置播放器优先 + 可扩展“打开方式”）**：
1. `RuntimeHost::launchApp` 顶部通过 `tryRouteSystemVideoPlayerLaunch()` 拦截 `isStockVideoPlayerAppId(appId)`（支持 `__of_force_stock_player=1` 调试直通）。
2. 无 URI 时直接进入内置 `openfalcon-video` 本地媒体库；有 URI 时合成 `IntentRequestSpec`（`action: "view"`，无后缀代理地址默认 `mimeType: "video/*"`，共享默认键 `"view:video/*"`）。
3. `openfalcon/apps/openfalcon-video/manifest.json` 声明 `openfalcon.intents` (`priority: 100`)。仅安装内置播放器或已记住默认播放器时直达播放（同时投递 `Intent` 与兼容 query `?url=...&videoPath=...&title=...`）；安装 2 个及以上播放器且未设默认（或请求 `preferChooser`）时，弹出原生 `"打开方式"` 覆盖层（支持 `"仅这次"` / `"✓ 始终"`）。
4. `isVideoProxyOwnerPinned()` 同时跟踪 `mActiveMediaPlayerAppId`，确保用户选用三方播放器时后台代理应用（如 `8001687764241400`）也不会被误回收。
5. `openfalcon-sysui/settings.js` 提供 `"默认打开方式"` 计数与 `"重置默认打开方式"` 入口。
