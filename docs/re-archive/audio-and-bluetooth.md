# Youdao Stock Audio & Bluetooth Stack Reverse Engineering

Verified against P5 (`Almond_V0`) stock binaries (and cross-checked with remote X3S `Cherry-3566_V0` live runtime state):
- `/usr/bin/SoundPlayer`
- `/usr/bin/bt-manager`
- `/usr/lib/libydhal_devices.so`
- `/oem/YoudaoDictPen/output/libs/libyddal_adapter.so`
- `/oem/YoudaoDictPen/output/libs/libyddal_business.so`
- `/oem/YoudaoDictPen/output/libs/libyddal_common_soundplayer.so`
- `/oem/YoudaoDictPen/output/libs/libjsapi_export.so`
- `/oem/YoudaoDictPen/output/libs/libydubus_sender.so`
- `/usr/configs/youdao_hal_audio_config.json`

---

## 1. End-to-End Stock Architecture

```text
MiniApp / System JS
  ├─ JHeadSetInfoProxy::selectHeadset(type, addr, name)  [libjsapi_export.so @ 0x9c984]
  │    └─ YDALAPI::YHeadSetModule::selectHeadset         [libyddal_business.so]
  │         └─ changeToAudioDevice(type, addr)           [@ 0x11b454]
  │              ├─ YSoundPlayerInterface::onHeadSetStatusChanged(type, addr) [libyddal_common_soundplayer.so @ 0x973c]
  │              │    ├─ writes <type>@<macAddress>@ to /tmp/headSetStatus
  │              │    └─ queues WriteShmTask -> writeMsg() -> YShmSync("/oem/YoudaoDictPen/output/SoundPlayer", 1, 33800)
  │              │       with {"action":"headSetStatusChanged","type":N,"macAddress":...}
  │              ├─ YVolumeModule::setOutputDeviceType(type, addr)
  │              └─ YVolumeModule::notifyUpdateVolume()
  └─ JSVolumenessProxy::setVolume(val)                   [libjsapi_export.so @ 0xa6854]
       └─ YDALAPI::YVolumeModule::setVolume(val)         [libyddal_business.so @ 0x12de2c]
            ├─ YADAPTERAPI::YVolumeAdapter::setVolume    [libyddal_adapter.so @ 0x64564]
            └─ YDALAPI::YSettingManagerModule::setVolume

SoundPlayer (/usr/bin/SoundPlayer)
  ├─ reads /tmp/headSetStatus on startup & polls YShmSync requests in dataPlayResultMonitor
  │    (logs legacy "@@@@ ubus call headSetStatusChanged==action" and emits status on UBUS ID 101 yd_dal_common.soundplayer.status)
  ├─ headSetStatusChanged -> YAudioOutput::onHeadSetStatusChanged [libyddal_adapter.so @ 0x3e76c]
  ├─ playback lifecycle calls youdao_hal_audio_open / _close -> snd_pcm_open / snd_pcm_close
  │    (idle SoundPlayer does NOT hold bluealsa open)
  └─ volume control calls libydhal_devices.so (amixer_find_numid_by_name_needle + amixer_cget/amixer_cset)

bt-manager (/usr/bin/bt-manager)
  └─ watches BlueZ org.bluez.MediaTransport1 (AVRCP Volume), scales 0..127 via s[0] / 1.27,
     and emits UBUS yd_bt_mgr.bt_device.event (event ID 22) with {"a2dp_volume": "..."}
```

---

## 2. UBUS Event & Control Table (`libydubus_sender.so`)

From `ydubus_sender_send_event` (`0x2008` in `libydubus_sender.so`):

| ID | UBUS Event Name | Purpose |
|---:|-----------------|---------|
| 0 | `eq_drc_process.output.control` | EQ/DRC output control |
| 20 | `yd_bt_mgr.bt_device.status` | BT device status |
| 21 | `yd_bt_mgr.bt_device.list` | BT device list |
| 22 | `yd_bt_mgr.bt_device.event` | BT events (e.g. `{"a2dp_volume": "<pct>"}`) |
| 23 | `yd_bt_mgr.bt_device.control` | BT manager control commands |
| 80 | `yd_dal_common.soundrecord.control` | Recorder control |
| 81 | `yd_dal_common.soundrecord.status` | Recorder status |
| 100 | `yd_dal_common.soundplayer.control` | Legacy SoundPlayer UBUS event ID (actual `YSoundPlayerInterface` commands like `headSetStatusChanged`, `stop`, `playFile` travel over `YShmSync` `/oem/YoudaoDictPen/output/SoundPlayer`) |
| 101 | `yd_dal_common.soundplayer.status` | SoundPlayer status (`SoundPlayerStart`, playback events) |

`changeToAudioDevice` (`libyddal_business.so @ 0x11b454`) device type encoding:
- `0`: Internal Speaker (`targetAddr = ""`)
- `1`, `2`, `3`: Wired / Digital / Analog Type-C / 3.5mm headset
- `4`: Bluetooth A2DP (`targetAddr = "<MAC>"`; if not BT-connected, coerces `targetType` back to `0`)

---

## 3. Bluetooth A2DP (`bluealsa`) Volume Pitfalls

### 3.1 `snd_hctl` vs `snd_mixer_selem` Control Names
In `libydhal_devices.so`:
- `amixer_find_numid_by_name_needle` (`0x143e8`) walks raw ALSA **`snd_hctl`** elements and checks `strstr(name, needle)`.
- For Bluetooth A2DP volume (`sub_1206C`), it searches card `"bluealsa"` for substring `"A2DP Playback Volum"` because BlueALSA exposes raw control names formatted like:
  - `'<DeviceName> - A2DP Playback Volume'` (e.g. `'联想thinkplus-XT53 - A2DP Playback Volume'`), integer range `0..127`.
- It then reads/writes by `numid=%d` using `amixer_cget` (`0x13d54`) / `amixer_cset` (`0x135ec`) via `snd_ctl`.

**Bug in standard `snd_mixer_selem` lookups**:
- ALSA simple mixer (`snd_mixer_selem_get_name`) **strips** the trailing `" Playback Volume"` suffix, producing `'<DeviceName> - A2DP'`.
- Therefore, searching `snd_mixer_selem` for `"A2DP Playback Volume"` (or running `amixer -D bluealsa sset 'A2DP' <pct>%`) fails whenever BlueALSA names the control `'<DevName> - A2DP'`.

### 3.2 `bluealsa` `SoftVolume` vs AVRCP
- BlueALSA D-Bus `org.bluealsa.Manager1.GetPCMs` can expose A2DP sinks with `"SoftVolume": false` (observed on X3S with `联想thinkplus-XT53`, `Volume: 2056` = `0x0808`, raw ALSA `values=8,8` out of `0..127`).
- In `bt-manager`, `sub_40DB48` scales BlueZ `MediaTransport1.Volume` (`0..127`) via `/ 1.27` to emit `{"a2dp_volume": ...}` on UBUS event `22`.
- When OpenFalcon runs its central PCM mixer (`HostAudioMixer`) or controls A2DP volume directly, **only** setting BlueALSA raw mixer values can be insufficient or out of sync depending on headset AVRCP behavior vs `SoftVolume`. OpenFalcon must match BlueALSA `snd_hctl` / `snd_mixer_selem` `"A2DP"` controls reliably and handle headsets whose hardware AVRCP volume is ignored or decoupled.

---

## 4. Stock `/usr/configs/youdao_hal_audio_config.json` & OpenFalcon Profile Matrix

All models below come verbatim from `/usr/configs/youdao_hal_audio_config.json` (pulled from P5) paired with `openfalcon/profiles/*.json`:

| Stock Hardware Key | OpenFalcon Profile | `speaker_card_id,sub` | `speaker_vol_ctl_numid` | `mic_card_id,sub` | `analog_hs_card,numid` | `digital_hs_card` | OpenFalcon `hal` Config Notes |
|---|---|---|---|---|---|---|---|
| `Cherry-3566_V0` | `youdao-x3s-stock.json` | `0,0` | `3` | `0,1` | `0`, `5` | `1` | `x3s_platform`: `alsaCard: 0`, `alsaVolumeControl: "Master"`, `alsaFallbackControl: "Master APlayback"`, `alsaCapturePcm: "softvol_cap"`, `volumeCurve: "linear_percent"` |
| `Almond_V0` (P5) | `youdao-p5-stock.json` / `youdao-p5-openpenos.json` | `1,0` (`aw883xx`) | `6` | `0,1` | `0`, `3` | `2` | `almond_platform`: `alsaCard: 1`, `alsaVolumeControl: "Master Playback Volume"`, `alsaFallbackControl: "Master"`, `alsaCapturePcm: "hw:0,1"`, `volumeCurve: "linear"` |
| `Apollo_V0` | — | `1,0` | `6` | `0,1` | `0`, `6` | `2` | RK3566/SmartPA family |
| `Apollo_Pro_V0` | — | `1,0` | `6` | `0,1` | `0`, `6` | `2` | USB Type-C CC via `/sys/kernel/husb311/cc_status` |
| `Hermes_V0` | — | `1,0` | `6` | `0,1` | `0`, `6` | `2` | GPIO-63 analog detect |
| `RK3562_Melon_V0` | `youdao-x6pro-rk3562-stock.json` | `1,0` | `54` | `0,0` | `0`, `51` | `2` | `melon_platform` (`OVERHEAD_X62_SKU_CHN_PLUS`): `enable_rk_aac: true`, proc hp `/proc/hp/status` |
| `RK3562_Olive_V0` | — | `1,0` | `54` | `0,0` | `0`, `49` | `2` | `enable_rk_aac: true`, proc hp `/proc/hp/status` |
| `Cherry_Cvitek_1826_V0` / `V1_5G` | `youdao-x5-stock.json` | `1,0` | `7` | `2,0` | `3`, `5` | `4` | `coco_platform` (CV1826): `cvitek_platform_flag: true`, `enable_cvitek_hpf: true` |
| `CV1826_Melon_V0` | `youdao-x6pro-stock.json` | `1,0` | `7` | `2,0` | `3`, `5` | `4` | `melon_platform` (`OVERHEAD_X61_SKU_CHN_PRO`): `cvitek_platform_flag: true`, `enable_cvitek_sw_dcb: true` |
| `Plum_V0` | — | `2,0` | `5` | `1,0` | `2`, `5` | `3` | `cvitek_platform_flag: true`, `enable_cvitek_eqdrc: true` |
| `Cherry_V0` | — | `0,0` | `3` | `0,1` | `0`, `5` | `1` | Early Cherry RK3326 |
| `Exam_V0` | — | `0,0` | `3` | `0,1` | `0`, `3` | `1` | Shared card 0 codec |

*(Speaker hardware volume mapping in `libydhal_devices.so` uses `spk_vol_table` of 101 entries at `.data` `0x398B8` on P5. `youdao-r3-stock.json` (`y11_platform`, RV1106) and `youdao-x7pro-stock.json` (`popcorn_platform`, RK3562 `Y02`) use separate firmware trees not listed in P5's `youdao_hal_audio_config.json`.)*
