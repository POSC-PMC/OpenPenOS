# OpenPenOS Reverse-Engineering Archive

This directory archives verified reverse-engineering findings, IPC/ALSA/D-Bus protocols, hardware configuration matrices, and reusable analysis scripts for Youdao stock firmware binaries, so future device bring-up and bugfixes do not repeat IDA Pro work from scratch.

> **Storage policy**: Keep raw stock binaries, IDA `.i64` databases, and bulk decompilation dumps **out of Git** (under `/build/re-bins/`, `/build/ida-cache/`, `/build/re-dumps/`, which are ignored by `.gitignore`). Check in only clean Markdown analyses and reusable scripts under `docs/re-archive/`.

## Index

- **[audio-and-bluetooth.md](audio-and-bluetooth.md)** — Stock `SoundPlayer`, `libydhal_devices.so` (`amixer` / `snd_hctl` / `bluealsa` / `spk_vol_table`), `bt-manager` (`bluealsa` + AVRCP), `libyddal_adapter.so` / `libyddal_business.so` / `libyddal_common_soundplayer.so` (`YHeadSetModule`, `YVolumeModule`, `YSoundPlayerInterface`), `/tmp/headSetStatus`, UBUS events, and the full cross-device `/usr/configs/youdao_hal_audio_config.json` vs OpenFalcon profile matrix.
- **[mali-gles1-and-game-input.md](mali-gles1-and-game-input.md)** — Stock Mali-G52 (`r25p0` P5 / X7P) `libmali.so.1` GLES 1.1 CM + FBO symbol exports, empty stub sonames, headless EGL/GBM master conflict avoidance, and per-slot multi-touch synthetic keep-awake filtering.
- **[x7p-gpu-runtime-and-lag-re.md](x7p-gpu-runtime-and-lag-re.md)** — X7 Pro (`RK3562_Y02_V0`, firmware `4.9.9`, kernel `5.10.160 #18`) `boot_a` FIT layout, `pen_system_heap`/`pen_gpu_power`/`pen_gpu_platform`/`bifrost_kbase` struct offsets & devfreq verification, live StockSidecar DRM idle spin, `2.8s` `openpen-home` `onShow` manifest-reparse freeze, CMA/eMMC swap telemetry, `pm-guard` v1.2, and third-party `.amr` DRM-master conflict matrix.
- **[x7p-long-battery-hardware-and-touch-re.md](x7p-long-battery-hardware-and-touch-re.md)** — X7 Pro Long-Battery Edition (`RK3562_Y02-1_V0`, `y02_1_platform`, `platform_version == 37`, kernel `5.10.160 #24`) vs Standard `Y02` hardware delta, firmware `g13p0` Mali, `sitronix_ts_spi` (`fw 02 / 01.01.01.07`) MT-B geometry & sticky `ts_suspend`, `yd_hal_tap` (`0x10bb0`) kernel `EV_ABS` deduplication phantom-tap RE, and stock `DRMNativeWindow::winInputLoop` (`0x2cc9f0`) analysis.
- **[youdao-pms-and-package-flags-re.md](youdao-pms-and-package-flags-re.md)** — Youdao X3S (`3.4.5`) & RK3562 Y02-1 (`4.34.0`) Stock `libfalcon.so` PMS (`IotPackageManager::executeRemovePackage`, `executeInstallPackage`, `loadInstalledPackages`, `PkgUploadViews::uninstall`), `packages.json` flag bitmask (`0x1`/`0x2`/`0x1000`/`0x2000`/`0x4000`), error codes (`50`/`51`), A/B slot preservation, X3S legacy hidden/IME quirks, and RK3562 two-tier `/userdata` + `/userdisk/secondary` layout.
- **[../openfalcon/docs/stock-falcon-symbols.md](../openfalcon/docs/stock-falcon-symbols.md)** — P5 (`Almond_V0`) `libfalcon.so` touch, Choreographer, gesture, Yoga layout, RichText, IME, service bridge, and `YBrightnessModule::keepScreenOn()` symbols.
- **[../openfalcon/docs/device-sleep-prevention.md](../openfalcon/docs/device-sleep-prevention.md)** — Kernel/power-management sleep & wakeup architecture across all pen models (`R1`, `R3`, `X5`, `X3S`, `P5`, `X6P`, `X7P`).

## Reusable IDA Pro 9.3 Scripts

### `scripts/ida_dump_audio_bt.py`

Headlessly loads an AArch64 stock ELF binary with IDA Pro 9.3 (`/home/xiaoheng/ida-pro-9.3/idat`), searches strings and symbols matching audio/Bluetooth/route keywords, and exports Hex-Rays decompilations (with disassembly fallback) to a text dump:

```bash
mkdir -p build/ida-cache build/re-dumps build/re-bins/p5

# Pull target binaries from device via adb or of-ctl, then run:
/home/xiaoheng/ida-pro-9.3/idat -A -B \
  -o"$(pwd)/build/ida-cache/SoundPlayer.i64" \
  -S"$(pwd)/docs/re-archive/scripts/ida_dump_audio_bt.py $(pwd)/build/re-dumps/SoundPlayer.txt" \
  "$(pwd)/build/re-bins/p5/SoundPlayer"
```

Note: Remember to pass the output path inside the `-S"..."` argument string (e.g. `-S"script.py out.txt"`), because IDAPython reads arguments from `idc.ARGV`. To inspect an existing `.i64` database read-only, call `idaapi.set_database_flag(idaapi.DBFL_KILL)` inside a script before exiting.

### `scripts/ida_dump_x7p_gpu.py`

Headlessly inspects X7P GPU runtime `.ko` modules (`pen_gpu_power.ko`, `pen_gpu_platform.ko`, `bifrost_kbase.ko`), userspace EGL/GBM wrappers (`libpen-mali-gbm-compat.so`), Weston shell plugins (`pen-shell.so`), or guard daemons with IDA Pro 9.3 (`idat`), automatically dumping all functions for small modules (`<= 120` code functions) or keyword/regex-filtered functions for larger binaries:

```bash
TVHEADLESS=1 /home/xiaoheng/ida-pro-9.3/idat -A \
  -o"$(pwd)/build/ida-cache/pen_gpu_power.i64" \
  -S"$(pwd)/docs/re-archive/scripts/ida_dump_x7p_gpu.py $(pwd)/build/re-dumps/pen_gpu_power.txt" \
  "$(pwd)/build/x7p-gpu-runtime/modules/5.10.160/pen_gpu_power.ko"
```

### `scripts/ida_dump_pms.py`

Headlessly inspects Youdao stock `libfalcon.so` or `miniapp_cli` ELF binaries using IDA Pro 9.3 `idalib` to dump `IotPackageManager` / `PkgUploadViews` / `PrimaryStartup` decompilations and PMS strings:

```bash
IDADIR=/home/xiaoheng/ida-pro-9.3 \
LD_LIBRARY_PATH=/home/xiaoheng/ida-pro-9.3 \
PYTHONPATH=/home/xiaoheng/ida-pro-9.3/idalib/python \
python3 docs/re-archive/scripts/ida_dump_pms.py \
  --binary build/re-bins/x3s/libfalcon.so \
  --out build/re-dumps/pms_x3s.txt
```
