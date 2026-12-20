# 显示渲染、脏矩形、Weston 10 与原厂 `greenui` / Mali 扩展逆向分析

> **逆向基线**：基于本地 IDA Pro 9.3 缓存库 `build/ida-cache/{x7p_y02_1_libfalcon,x6p_rk3562_libfalcon,libweston_10,weston_drm_backend}.i64` 以及 `build/{p5-sysroot/usr/lib/libmali.so.1.9.0,x7p-gpu-runtime/mali/lib/libmali.so.1}` 只读提取（2026-12-20）。  
> **配套脚本**：[scripts/ida_dump_display_pipeline.py](scripts/ida_dump_display_pipeline.py)（结尾调用 `DBFL_KILL`，只读不污染 `.i64` 缓存）。

---

## 1. 原厂 `libfalcon.so`（`greenui` + `JQuick`）真实图形与布局栈

对比 OpenFalcon 当前自研 Flexbox + 无 Atlas Cairo/GLES2 双写实现，原厂 `libfalcon.so` 实际**大量直接复用成熟三方库**，并在软件渲染下实现了保留式显示列表与双缓冲乒乓脏矩形局部旋转：

| 层次 | 原厂 `libfalcon.so` 选型 | 关键符号与地址（来自 `x7p_y02_1_libfalcon.i64` / `x6p_rk3562_libfalcon.i64`） | 对 OpenFalcon 的启示 |
| :--- | :--- | :--- | :--- |
| **Flexbox 布局** | **Meta `Yoga` (`YGNode*`)**（`useWebDefaults = false`） | `YGNodeCalculateLayout @ 0x278880`、`YGNodeCanUseCachedMeasurement @ 0x275670`、`YGNodeGetHasNewLayout @ 0x2788c0`、`YGNodeStyleSetColumnGap @ 0x2726a0`、`YGNodeStyleSetRowGap @ 0x2757c0`、`YGNodeLayoutGetHeight @ 0x274060` | 无需自研 2,192 行 `flexbox.cpp`；直接引入 Yoga（MIT，~80 KB）即可与原厂 100% 语义对齐 |
| **2D 光栅与字形缓存** | 轻量 **Skia 2D 核心** + **FreeType** | `SkCanvas`、`SkGlyphCache`、`SkScalerContext_FreeType @ 0x2733e0`、`SkARGB32_Blitter @ 0x27ab70`、`SkRGB16_Blitter @ 0x27a880`、`SkRGB16_Opaque_Blitter @ 0x275c10`、`.FT_Load_Glyph @ 0x279320` | 原厂按**单字形缓存 A8 掩码**并用 NEON blitter 合成；OpenFalcon 却每条 `<text>` 建独立整框纹理或每帧重新光栅化 |
| **保留式显示列表** | `greenui::RenderNode` + `DisplayListCanvas` | `greenui::RenderNode::replay @ 0x498380`、`greenui::RenderNode::beginRecord @ 0x2806e0`、`greenui::DisplayListCanvas::swap @ 0x272660`、`greenui::View::invalidateRenderNode @ 0x277de0` | 节点仅平移时不重新录制文本/子节点指令，且主/渲染线程解耦 |
| **动画 / XML / 二维码 / 视频** | 成熟三方库 | `lottie::LottieAnimationView::onDraw`、`Expat` (`XML_ParserFree`)、`libqrencode` (`QRcode_encodeString`)、`GStreamer` (`gst_video_overlay_set_render_rectangle @ 0x27c700`)、`drmModeSetPlane @ 0x272720` | OpenFalcon 已内嵌 `qrcode_gen.h`，但手写了 XML 解析、无 Lottie，且硬件 Plane/DMA-BUF 尚未打通 |

### 1.1 双缓冲乒乓脏矩形与局部 NEON 旋转（`x7p_y02_1_libfalcon.i64`）

1. **`greenui::DRMNativeWindow::processDirtyRect @ 0x2c8010`**：
   - 在双缓冲标志 `*(uint8_t*)(this + 304)` 为真时，内部维护两块静态脏区矩形 `xmmword_A50A20` 与 `xmmword_A50A38`，由 `byte_A50A48 ^= 1` 每帧乒乓翻转；
   - 每次提交前，将**当前帧脏区与上一帧脏区求并集**写入输出 `greenui::Rect`，确保前后缓冲在双缓冲交替翻页时都不会残留旧像素，同时**绝不退化为全屏重绘**。
2. **`greenui::DRMNativeWindow::performDraw @ 0x2cdbb0` + `software_rotate @ 0x2c8530`**：
   - 回放 `DisplayListOp` 到临时 `SkBitmap` 后，仅将 **`dirtyRect` 子矩形**传入 `DRMNativeWindow::software_rotate`，使用 ARMv8 NEON 向量指令旋转写回 DRM Dumb Buffer，再调用 `drmPushBuffer @ 0x27bef0`。
   - 对比：OpenFalcon `KmsDisplayBackend::blitCanvasToTarget`（`openfalcon/src/renderer/kms_display.cpp`）每帧对整屏像素做纯 C++ 标量 16×16 分块旋转拷贝。

### 1.2 独立 `"render"` 线程（`x6p_rk3562_libfalcon.i64`）

- **`greenui::WLNativeWindow::draw @ 0x290670`**：主线程仅向 `DisplayListCanvas` 录制 `std::vector<DisplayListOp*>`，调用 `Choreographer::startBarrier` 后通过 `JQuick::Handler::postAtTime` 投递到独立线程 `JQuick::HandlerThread("render")` 执行 **`WLNativeWindow::syncDraw @ 0x2903dc`**。
- **关键事实（原厂局限）**：`WLNativeWindow::syncDraw` 在 Wayland 模式下**仍然走纯 CPU Skia → `wl_shm` 全帧 `memset(v11, 0, w * h * 4)` 软渲染**，并未启用 Mali GPU 加速。因此 OpenFalcon 的 GLES2 后端在架构上限上显著优于原厂，但当前因缺少 Glyph Atlas、流式批处理与局部 damage，反而在大量小矩形（如弹幕）场景被频繁 `glBufferData` / 切纹理拖慢。

---

## 2. Weston 10.0.1 合成能力矩阵（`libweston_10.i64` & `weston_drm_backend.i64`）

| 能力 | 关键符号 / 字符串证据 | 实机含义与 OpenFalcon 现状 |
| :--- | :--- | :--- |
| **DMA-BUF 零拷贝协议** | `linux_dmabuf_setup @ 0x44d0c`、`weston_compositor_import_dmabuf @ 0x39090`、`weston_compositor_dmabuf_can_scanout @ 0x390a4`、`drm_fb_get_from_dmabuf @ 0x242c4`、`zwp_linux_dmabuf_v1`、`zwp_linux_dmabuf_feedback_v1` | Weston 10.0.1 原生支持直接导入客户端 `dmabuf` 并在合适条件下直通 DRM scanout；OpenFalcon 尚未接入 |
| **Subsurface / Viewporter** | `wl_subcompositor_interface`、`wl_subsurface_interface`、`weston_surface_damage_subsurfaces @ 0x3b06c`、`wp_viewporter` | 支持将视频层/SubEngine/弹幕层拆为独立 `wl_subsurface` 交给合成器硬件层或独立缓冲刷新，无需整帧拷贝进宿主纹理 |
| **局部合成 Damage** | `pixman_renderer_repaint_output @ 0x464a4`、`surface_damage_buffer @ 0x3a72c`、`FB_DAMAGE_CLIPS` (`0xcc55`) | X7 `orange_platform` 等无 GPU 机型走 Pixman 软件合成，**强依赖客户端 `wl_surface_damage_buffer`** 缩小重混区域；OpenFalcon 当前始终提交 `(0, 0, mBufW, mBufH)` 全屏 damage |
| **DRM Overlay Plane** | `drmModeSetPlane @ 0x4f9a8`、`WDRM_PLANE_TYPE_OVERLAY`、`0x9e29` (`no in-fence support`)、`0xaad0` (`unsuitable transform`) | DRM 后端支持混合/纯 Plane 模式，但若缺少 in-fence 或屏幕旋转 transform 不匹配会回退到 renderer 合成，需注意 `westonHandlesSpinRotation` 与 fence 配合 |

---

## 3. 原厂 Mali 驱动 (`libmali.so`) 已验证扩展清单

从 `build/p5-sysroot/usr/lib/libmali.so.1.9.0`（P5 `r25p0`）与 `build/x7p-gpu-runtime/mali/lib/libmali.so.1`（RK3562 `g13p0`）提取的 EGL / GLES 关键扩展：

| 用途 | P5 `r25p0` (`libmali.so.1.9.0`) | RK3562 `g13p0` (`libmali.so.1`) | OpenFalcon 优化用途 |
| :--- | :--- | :--- | :--- |
| **局部重绘 / Damage** | `EGL_KHR_partial_update`<br>`EGL_KHR_swap_buffers_with_damage`<br>`EGL_EXT_swap_buffers_with_damage` | 同左 | 替代全屏 `glClear` + 全屏 swap，小面积弹幕/光标仅更新脏区 |
| **零拷贝 DMA-BUF / 同步** | `EGL_KHR_image_base`<br>`EGL_EXT_image_dma_buf_import`<br>`EGL_KHR_gl_texture_2D_image`<br>`EGL_KHR_gl_renderbuffer_image`<br>`EGL_KHR_fence_sync` / `EGL_KHR_wait_sync` | 同左，额外包含：<br>`EGL_EXT_image_dma_buf_import_modifiers`<br>`EGL_ANDROID_native_fence_sync` | `flutter_subengine` / 视频解码与宿主之间用 `gbm_bo` + `dma_buf` fd + `EGLImage` 零拷贝传递，**替代 `glFinish()` + `glReadPixels()` + `glTexSubImage2D()`** |
| **YUV / 缓冲 / 像素格式** | `GL_OES_EGL_image_external_essl3`<br>`GL_EXT_YUV_target`<br>`GL_EXT_buffer_storage`<br>`GL_EXT_read_format_bgra` | 同左 | 直接在 GLES2/3 片元着色器采样硬件 YUV 帧；`GL_EXT_buffer_storage` 降低频繁小批 VBO 上传开销 |
| **驱动兼容性陷阱** | — | 注意 `g13p0` / Mali TBDR 下 Flutter Impeller 需过滤 `GL_EXT_multisampled_render_to_texture*` 与 `GL_EXT_discard_framebuffer`（见 `flutter_subengine/main.cpp`） | 保持现有 Mali quirk 过滤，启用 `EGL_KHR_fence_sync` 时保留无 DMA-BUF 机型回退 |

---

## 4. 复现命令（只读查询，约 2 秒）

```bash
# 查看 Weston 10 合成器关键符号与字符串
TVHEADLESS=1 /home/xiaoheng/ida-pro-9.3/idat -A \
  -S"$(pwd)/docs/re-archive/scripts/ida_dump_display_pipeline.py /tmp/weston_probe.txt" \
  "$(pwd)/build/ida-cache/libweston_10.i64"

# 查看原厂 libfalcon.so 并导出核心绘制/脏矩形 Hex-Rays 反编译
TVHEADLESS=1 /home/xiaoheng/ida-pro-9.3/idat -A \
  -S"$(pwd)/docs/re-archive/scripts/ida_dump_display_pipeline.py /tmp/falcon_draw.txt decompile" \
  "$(pwd)/build/ida-cache/x7p_y02_1_libfalcon.i64"
```
