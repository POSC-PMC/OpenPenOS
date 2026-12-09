# Youdao Dictionary Pen P5 (`Almond V2`) Hardware Reference

Verified from live running stock firmware (`Linux 4.19.161`) and decompiled `/sys/firmware/fdt` (`stock-ref/rk3566-p5-stock-4.19.dts`).

## 1. Core Platform

- **SoC**: Rockchip `RK3566` (4x Cortex-A55, Mali-G52 GPU, VOP2, RGA2, 0.8 TOPS RKNN NPU @ `fde40000`)
- **Board Compatible**: `"rockchip,rk3566-almond-v2"`, `"rockchip,rk3566"`
- **Model**: `Rockchip RK3566 Youdao Almond V2 Board`
- **RAM**: 1 GiB (`0x00a00000 - 0x3fffffff`; `ramoops` @ `0x00110000`, size `0xf0000`: `record=0x20000`, `console=0x80000`, `pmsg=0x50000`)
- **Storage**: 32 GiB eMMC (`mmcblk1` on `fe310000.sdhci`, HS200), `/userdisk` (`mmcblk1p12`, 24 GiB native `ext4`)
- **Boot Security**: Non-Secure (`RKNS`), OTP public-key hash unprogrammed, RSA2048-signed FIT `boot_a`/`boot_b` (`uboot_b` verifies FIT signatures; use zero-flash `openpen_kexec.ko` from `/userdisk`)
- **Debug UART**: `uart2` (`0xfe660000`, `ttyFIQ0` @ 1500000)

## 2. Power Rails & IO Domains (`RK817` @ I2C0 `0x20`)

> **CRITICAL**: `vdd_buck2` is a shared rail feeding CPU + GPU + NPU + DMC. IO voltage domains (`pmuio1/2`, `vccio1..6`) MUST match hardware wiring below (`vccio4 = 1.8V`, `vccio5 = 1.8V`) to avoid pad damage.

| Regulator | Voltage | Consumers |
| :--- | :--- | :--- |
| `vcc3v8_sys` | 3800 mV | System VSYS input |
| `vdd_buck2` | 900–1350 mV | Shared: `cpu0`, `gpu`, `rknpu`, `dmc` |
| `vdd_0v9_buck` | 1000 mV | Core logic 1.0V (`vdd_logic`) |
| `vdda_0v9` / `vdda0v9_pmu` | 900 mV | Analog / PMU 0.9V |
| `vcca1v8_pmu` | 1800 mV | PMU 1.8V, **`vccio5-supply`** |
| `vcc3v3_pmu` | 3000 mV | **`pmuio1-supply`**, **`pmuio2-supply`** |
| `vccio_acodec` | 3000 mV | **`vccio1-supply`** |
| `vcc_3v3` | 3000 mV | **`vccio3-supply`** |
| `vcc_1v8` | 1800 mV | **`vccio4-supply`**, `saradc-vref` |
| `vcc1v8_dvp` | 1800 mV | **`vccio6-supply`**, `sc035hgs-dovdd` |
| `vdd1v5_dvp` | 1500 mV | `sc035hgs-dvdd` |
| `vcc2v8_dvp` | 2800 mV | `sc035hgs-avdd` |
| `vcc_lcd` | 3300 mV | `dsi-panel-power`, `zinitix-5-0020-power` |
| `boost` / `otg_switch` | 5000 mV | USB OTG 5V VBUS boost |

## 3. Verified GPIO Pinout

| Linux GPIO | Rockchip Pin | Direction | Function |
| :--- | :--- | :--- | :--- |
| `gpio-0` | `GPIO0_A0` | IN | Pen-tip `pressure_gpio` (`aw8680x` / `led_control`) |
| `gpio-3` | `GPIO0_A3` | IN | `rk817` PMIC IRQ |
| `gpio-4` | `GPIO0_A4` | IN | `sc7a20` G-sensor IRQ |
| `gpio-5` | `GPIO0_A5` | OUT | `aw8680x` reset (`aw8680x_rst`) |
| `gpio-6` | `GPIO0_A6` | IN | `led_control` `led_pressure_gpio` |
| `gpio-8` | `GPIO0_B0` | OUT | `aw8680x` wake (`aw8680x_wake`) |
| `gpio-12` | `GPIO0_B4` | OUT | `BES2600` WLAN `poweren` |
| `gpio-14` | `GPIO0_B6` | OUT | Type-C analog audio / USB switch |
| `gpio-15` | `GPIO0_B7` | IN | `husb311` Type-C CC controller `int-n` |
| `gpio-16` | `GPIO0_C0` | OUT | `BES2600` WLAN `vbat` |
| `gpio-17` | `GPIO0_C1` | IN | `BES2600` WLAN `host_wake_irq` |
| `gpio-61` | `GPIO1_D5` | OUT | Pen-tip Fill LED 1 (`sysfs`) |
| `gpio-62` | `GPIO1_D6` | OUT | Pen-tip Fill LED 2 (`sysfs`) |
| `gpio-77` | `GPIO2_B5` | OUT | `ttyS1` BT UART RTS |
| `gpio-79` | `GPIO2_B7` | OUT | BT reset (`bt_default_reset`) |
| `gpio-83` | `GPIO2_C3` | IN | `BES2600` host IRQ (`bes2600_host_irq`) |
| `gpio-84` | `GPIO2_C4` | OUT | `BES2600` wakeup (`bes2600_wakeup`) |
| `gpio-104` | `GPIO3_B0` | IN | `aw883xx` SmartPA IRQ |
| `gpio-105` | `GPIO3_B1` | OUT | `aw883xx` SmartPA reset |
| `gpio-111` | `GPIO3_B7` | OUT | MIPI-DSI Panel `enable-gpios` |
| `gpio-113` | `GPIO3_C1` | OUT | MIPI-DSI Panel `reset-gpios` |
| `gpio-138` | `GPIO4_B2` | OUT | `SC035HGS` Camera `pwdn-gpios` |
| `gpio-149` | `GPIO4_C5` | OUT | `BT541` Touchscreen reset (`bt541_reset_gpio`) |
| `gpio-150` | `GPIO4_C6` | IN | `BT541` Touchscreen IRQ |
| `gpio-153` | `GPIO4_D1` | OUT | `BT541` Touchscreen power (`bt541_pwr_gpio`) |

## 4. I2C Bus Map

- **`i2c0` (`fdd40000`)**:
  - `0x19`: `gsensor,sc7a20` (3-axis accelerometer)
  - `0x20`: `rockchip,rk817` (PMIC + Charger + Battery Gauge + Audio Codec + Power Key)
  - `0x4e`: `hynetek,husb311` (USB Type-C CC / PD controller)
  - `0x5c`: `awinic,aw8680x` (Pen-tip pressure sensor MCU)
- **`i2c2` (`fe5b0000`)**:
  - `0x31`: `smartsens,sc035hgs` (Active Global-Shutter Scan Sensor -> `csi2-dphy0`)
  - `0x30` / `0x60`: `sc031gs` / `ov7251` (alternate sensor footprints)
- **`i2c3` (`fe5c0000`)**:
  - `0x34`: `awinic,aw883xx_smartpa` (Speaker SmartPA on `i2s3_2ch`)
- **`i2c5` (`fe5e0000`)**:
  - `0x20`: `zinitix,bt541` (Active Touchscreen on P5)
  - `0x1a` / `0x38`: `hynitron,hyn_ts` / `focaltech,fts` (alternate footprints)

## 5. Subsystem Notes

- **Display (`simple-panel-dsi` MIPI-DSI0 2-lane)**: `480×960` @ `35 MHz` (`hback=36, hfront=50, hsync=10, vback=20, vfront=20, vsync=10`), visible strip `266×960` centered at `x_offset = 107`.
- **Audio**:
  - Card 0: `rk817-codec` (`i2s1_8ch` + `pdm` dual mic capture).
  - Card 1: `aw883xx` SmartPA (`i2s3_2ch` speaker output).
- **Wireless (`BES2600`)**: SDIO `mmc0` (`fe2c0000.dwmmc`) + UART1 BT (`/dev/ttyS1`), firmware in `/lib/firmware/best2002_*` and `bes2600_*`.

## 6. OpenPenOS Zero-Flash Secondary Boot (`openpen_kexec.ko`)

Stock Youdao P5 U-Boot (`uboot_a/b`) validates RSA2048 FIT signatures on `boot_a`/`boot_b`. To run OpenPenOS without flashing any eMMC boot/system partition (`/dev/mmcblk1p1..p10`), all OpenPenOS artifacts are staged under `/userdisk` (`/dev/mmcblk1p12`):

- **Zero-Flash Kexec Module**: `drivers/kexec_mod/openpen_kexec.ko` (`openpen_kexec.c`, `relocate_stub.S`) loaded cleanly on Stock `4.19.161` without `CONFIG_KEXEC=y`.
- **Userspace Stager & Invoker**: `bootmenu/p5_kexec_loader.c` (`openpen-p5-kexec`, invoked via `/userdisk/openpenos-boot.sh`).
- **Staged Boot Directory**: `/userdisk/.openpenos_boot/{Image, rk3566-youdao-p5.dtb, initramfs.cpio.gz, openpen_kexec.ko, openpen-p5-kexec}`.
- **Debian Rootfs Image**: `/userdisk/.openpenos_root.img` (mounted by `OpenPenBoot` / `initramfs` and packed reproducibly by `BOARD=youdao-p5 ./rootfs/build-debian-rootfs.sh` into `out/youdao-p5/openpenos-debian-bookworm-arm64.tar.gz`).
- **Return to Stock**: Selecting Return to Stock in `OpenPenBoot` or running `openpenos-kexec-stock` triggers a standard hardware reboot (`LINUX_REBOOT_CMD_RESTART`) back into untouched Stock Youdao OS.

## 7. OpenPenOS Linux `6.1.172` Verified Driver & Subsystem Matrix

| Subsystem | Device / Bus | Driver / Module | Status on `6.1.172` |
| :--- | :--- | :--- | :--- |
| **Display & GPU** | MIPI-DSI0 (`480×960`, visible `266×960` rotated) + Mali-G52 | `vop2`, `simple-panel-dsi`, `panfrost`, Weston (`rotate-270`) | Verified (`OpenFalcon` GLES2 active) |
| **Touch & Keys** | BT541 Touch (`i2c5@0x20`), Volume Key (`saradc0`), Power Key (`rk817`) | `zinitix`, `adc-keys`, `rk805-pwrkey` | Verified (`event0..2`) |
| **Audio Out / In** | SmartPA (`i2c3@0x34` `i2s3_2ch`) + Dual PDM Mics (`pdm`) | `snd_soc_aw883xx` (`card 1`), `rk817-codec` (`card 0`) | Verified (`aplay` / `arecord`) |
| **Scan Camera & LEDs** | `SC035HGS` (`i2c2@0x31` -> `csi2-dphy0` -> `rkisp-vir0`), Fill LEDs (`GPIO1_D5/D6`) | `drivers/camera/sc035hgs_p5.ko`, `gpio-leds` (`scan-white`, `scan-ir`) | Verified (`640×480` NV12 streaming on `/dev/video0`) |
| **Pen-Tip Pressure** | `AW8680X` MCU (`i2c0@0x5c`), Comparator (`GPIO0_PA0`) | `drivers/input/aw8680x_p5.ko` (safe boot only), `gpio-keys` (`KEY_F13`) | Verified (`event3` + `openpen-aid`) |
| **Wi-Fi & BT (`BES2600`)** | SDIO `mmc0` (`fe2c0000.dwmmc`), `rk817-clkout`, UART1 (`/dev/ttyS1`) | `sources/bes2600` (`bes2600.ko`, `BES2600_DUMP_FW_DPD_LOG=y`, `DPD_BIN_SIZE=0x3AF8`), `patches/kernel-6.1/0004-clk-rk808-fix-rk8xx-clkout-id-table.patch`, `bes_hciattach` | Verified (`wlan0` scan + `hci0` `UP RUNNING` + BlueZ `Powered: yes`) |
| **Sensors, PD & NPU** | `SC7A20` (`i2c0@0x19`), `HUSB311` (`i2c0@0x4e`), `RKNN` (`fde40000`) | `st_accel_i2c`, `tcpci_husb311`, `rknpu` | Verified |
