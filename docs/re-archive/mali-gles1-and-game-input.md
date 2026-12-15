# Stock Mali-G52 (`r25p0`) GLES 1.1 / FBO & Multi-Touch Input Findings

This document records verified ABI, shared-library, headless EGL, and input findings across Youdao stock firmware sysroots (`build/p5-sysroot`, `build/x7p-deps`, `build/x7p-gpu-runtime`) and OpenPenOS (`build/bookworm-sysroot`) for native 3D game runtimes (`native-game-v1`).

## 1. Mali-G52 User-Space Blob vs. Stub Sonames

Inspected artifacts:
- `build/p5-sysroot/usr/lib/libmali.so.1.9.0`, `libEGL.so.1`, `libGLESv1_CM.so.1`, `libGLESv2.so.2`
- `build/x7p-gpu-runtime/mali/lib/libmali.so.1`, `libEGL.so.1`, `libGLESv2.so.2`, `libgbm.so.1`, `libpen-mali-gbm-compat.so`
- `build/bookworm-sysroot/usr/lib/aarch64-linux-gnu/libGL.so.1.7.0`, `libEGL.so.1.1.0`, `libGLESv1_CM.so.1`, `libGLESv2.so.2.1.0`

Key verified facts:
1. **Empty Soname Facades**: Stock `libEGL.so.1`, `libGLESv1_CM.so.1`, and `libGLESv2.so.2` (~5.7–5.8 KB ELF objects) contain no GL/EGL code; they only declare `DT_NEEDED: libmali.so.1` (plus `libgbm.so.1` on P5) so linker namespaces resolve against the unified `libmali.so.1` binary.
2. **X7 Pro GPU Runtime Omits `libGLESv1_CM.so.1`**: `build/x7p-gpu-runtime/mali/lib/` ships `libEGL.so.1`, `libGLESv2.so.2`, `libgbm.so.1`, `libmali.so.1`, and `libpen-mali-gbm-compat.so`, with **no** `libGLESv1_CM.so.1` file on disk.
3. **`libmali.so.1` Exports Full GLES 1.1 CM + FBO**: Symbol inspection (`nm -D`) and string inspection on both P5 (`OpenGL ES-CM 1.1 v1.r25p0-01eac0`) and X7P (`OpenGL ES-CM 1.1`) `libmali.so.1` confirm both export:
   - Fixed-function GLES 1.1 symbols: `glMatrixMode`, `glLoadMatrixf`, `glOrthof`, `glFrustumf`, `glVertexPointer`, `glColorPointer`, `glTexCoordPointer`, `glNormalPointer`, `glAlphaFunc`, `glFogf`, `glFogfv`, `glEnableClientState`, `glDisableClientState`, `glDrawArrays`
   - Framebuffer Object symbols: `GL_OES_framebuffer_object`, `glGenFramebuffers`, `glBindFramebuffer`, `glFramebufferTexture2D`, `glRenderbufferStorage`, `glCheckFramebufferStatus`, `glReadPixels`, plus `*OES` aliases.
4. **Linking Policy for Native Games**:
   - Native `.amr` game binaries MUST **NOT** declare `DT_NEEDED` on `libGL.so.1`, `libGLESv1_CM.so.1`, `libGLESv2.so.2`, or `libEGL.so.1`.
   - Instead, resolve EGL and GL/GLES entrypoints dynamically at runtime via `dlopen` (`libmali.so.1` -> `libGLESv1_CM.so.1` -> `libGLESv2.so.2` -> `libGL.so.1`) and `eglGetProcAddress`, enabling a single `aarch64` (`glibc 2.29` baseline) binary to run across OpenPenOS (Mesa Panfrost) and stock P5/X3S/X7P firmware (Mali-G52 blob).

## 2. Headless EGL Initialization & Mali GBM Master Conflict

- Stock/OEM Mali GBM implementations that import `drmSetInterfaceVersion` require DRM master privileges and fail or conflict with an active compositor (Weston) when probed by a child subengine process.
- Subengines must inspect the ELF `DT_STRTAB` of the loaded `libEGL` / `libgbm` shared object for `drmSetInterfaceVersion` before calling `gbm_create_device` on `/dev/dri/renderD*`, and otherwise fall back cleanly in order:
  1. Non-master GBM render node (e.g. Mesa `libgbm` or `libpen-mali-gbm-compat.so` with NPU `renderD*` nodes skipped)
  2. `EGL_PLATFORM_SURFACELESS_MESA`
  3. `eglGetDisplay(EGL_DEFAULT_DISPLAY)` + `eglCreatePbufferSurface` (or `EGL_KHR_surfaceless_context`)
  4. `EGL_PLATFORM_WAYLAND_KHR` if needed

## 3. Multi-Touch & Synthetic Keep-Awake Input Filtering

- Stock `input-event-daemon` and `YBrightnessModule::keepScreenOn()` invoke `yd_hal_tap()`, which injects synthetic touch coordinates such as `(1024, 1024)` / `(1025, 1025)` exceeding panel bounds (`<= 800` / `<= 960`).
- When upgrading `wl_cairo_window.cpp` and `kms_display.cpp` from single-touch (`slot == 0`) to multi-touch (`ABS_MT_SLOT` `0..4`):
  - Track `ABS_MT_TRACKING_ID`, `ABS_MT_POSITION_X`, `ABS_MT_POSITION_Y`, `hasCoords`, `pendingDown`, `pendingUp`, and `syntheticFrame` **per slot** so a keep-awake pulse or tap on slot 0 never corrupts or cancels an active secondary finger on slot 1..4.
  - Apply `isSyntheticKeepAwakePoint` and 180° left/right-hand grip rotation uniformly to every touch slot before dispatching `TouchPhase` + `pointerSlot` to `DomBridge` or `SubEngineHostController`.

## 4. Unified `libmali.so.1` Context API Guard on FBO Entrypoints

Disassembly of P5 `build/p5-sysroot/usr/lib/libmali.so.1` (`r25p0`) shows that entrypoints inspect the thread-local GL context's API-version word at `[tls_ctx + 16]` (`0` = GLES 1.1 CM, `1` = GLES 2.0+):
- **Un-suffixed FBO functions** (e.g., `glBindFramebuffer` at `0x13aaa0`) execute `ldr w2, [x3, #16]; cbz w2, ...` and reject GLES 1.1 CM contexts (`GL_INVALID_OPERATION`).
- **`*OES`-suffixed FBO functions** (e.g., `glBindFramebufferOES` at `0x136c80`) execute `ldr w2, [x3, #16]; cmp w2, #1; b.eq ...` and accept GLES 1.1 CM contexts (while rejecting ES 2.0+ contexts).
- Therefore, headless FBO hosts in GLES 1.1 mode (`OF_GAME_GL_ES1`) must resolve `gl*OES` FBO/RBO symbols **before** un-suffixed names, and drain `glGetError()` after depth-format fallback probing (`GL_DEPTH24_STENCIL8_OES` `0x88F0` -> `GL_DEPTH_COMPONENT16_OES` `0x81A5`) so user GL error checks remain clean.

## 5. Glibc 2.34+ `Scrt1.o` vs. Stock Glibc 2.29 `.init_array` Execution

- Cross-compiling a PIE (`ET_DYN`) `aarch64` executable with modern host GCC against `build/p5-sysroot` (which provides `crt1.o` / `crti.o` / `crtn.o`, without `Scrt1.o`) picks up the host toolchain's `Scrt1.o`, whose `_start` passes `init = NULL` (`x3 = 0`) to `__libc_start_main`.
- Disassembly of P5 `build/p5-sysroot/lib/libc.so.6` (`__libc_start_main` at `0x20d10` -> `0x20d80: cbz x19, 20d9c`) confirms that on glibc `<= 2.33`, `__libc_start_main` only invokes executable `.init_array` C++ global constructors when `init` is non-null (`ld-2.29.so` runs `DT_INIT_ARRAY` only for shared libraries, not the main executable when `init == NULL`). As a result, `main()` runs with uninitialized zeroed C++ globals (`std::map`, `std::string`, etc.).
- Wrapping `__libc_start_main` (`-Wl,--wrap=__libc_start_main`) to supply a hidden `csu_init` iterating `__preinit_array_start..end`, `_init()`, and `__init_array_start..end` when `init == NULL` fixes C++ static constructor initialization on glibc 2.29 while remaining safe on glibc `>= 2.34` (where `__libc_start_main` invokes `init` if non-null and skips its internal executable `DT_INIT_ARRAY` pass).
