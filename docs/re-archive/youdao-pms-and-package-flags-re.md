# Youdao Stock PMS (`libfalcon.so` / `miniapp_cli`) & Package Flag Reverse-Engineering

This note documents verified reverse-engineering findings from Youdao stock firmware binaries inspected with IDA Pro 9.3 (`idalib`), explaining:

1. Why Stock OS blocks uninstalling system MiniApps (including preset apps overridden by PStore `.amr` updates) while OpenFalcon's previous implementation allowed destructive uninstalls.
2. Why hidden system apps on legacy X3S leaked onto OpenFalcon's desktop while failing to appear in OpenFalcon Settings.

## 1. Analyzed Targets

| Device | Firmware | Architecture | Key Binaries (`build/re-bins/` - gitignored) | Dump (`build/re-dumps/` - gitignored) |
| --- | --- | --- | --- | --- |
| Youdao X3S | `3.4.5` | AArch64 | `build/re-bins/x3s/libfalcon.so`, `build/re-bins/x3s/miniapp_cli` | `build/re-dumps/decompiled_X3S_3.4.5.txt` |
| Youdao Y02-1 (RK3562 / X7P) | `4.34.0` | AArch64 | `build/re-bins/rk3562/libfalcon.so`, `build/re-bins/rk3562/miniapp_cli` | `build/re-dumps/decompiled_RK3562_4.34.0.txt` |

Note on `miniapp_cli`: Both OpenFalcon and Stock ship `miniapp_cli` talking HTTP-over-Unix-socket to `/var/run/miniapp-dbg.socket`:
- `miniapp_cli install "<path>"` -> `POST /install`
- `miniapp_cli uninstall "<appid>"` -> `POST /uninstall` with JSON `{"appID":"<appid>"}`
- `PStore_v1.2.4` invokes Stock `miniapp_cli uninstall "<appid>"` and checks the returned status/code.

## 2. Stock `libfalcon.so` PMS Architecture & Flag Bitmask

### Key Functions (`IotPackageManager`, `PkgUploadViews`, `PrimaryStartup`)
- `JQuick::IotPackageManager::loadInstalledPackages()` (`0x246310` on X3S `3.4.5`)
- `JQuick::IotPackageManager::executeRemovePackage(...)` (`0x248b80` on X3S `3.4.5`)
- `JQuick::IotPackageManager::executeInstallPackage(...)` (`0x249530` on X3S `3.4.5`)
- `PkgUploadViews::uninstall(HttpCtx&)` (`0x2d82f0` on X3S `3.4.5`) and `PkgUploadViews::install(HttpCtx&)` (`0x2d9ab0`)
- `falcon::PrimaryStartup::initial()` (`0x2f3bc0` on RK3562 `4.34.0`) & `install_system_app(...)` (`0x2f2920`)

### `packages.json` `flag` Bitmask
| Bit | Hex | Meaning in Stock `libfalcon.so` |
| --- | --- | --- |
| Bit 0 | `0x0001` | Non-removable system app (`executeRemovePackage` rejects with callback code `51` and log `[PMS]remove package(%s) failed, not allowed to remove system app.`) |
| Bit 1 | `0x0002` | Preset system app (system apps normally carry `flag = 3` = `0x1 \| 0x2`; if `0x2` is set without `0x1`, remove sets tombstone `0x1000`) |
| Bit 12 | `0x1000` | Tombstone for an uninstalled preset (`(flag & 0x1000) != 0` is skipped by `getInstalledPackages` and Stock launcher) |
| Bit 13 | `0x2000` | Hidden/invisible package (`props.Invisible == true` sets `0x2000` during install) |
| Bit 14 | `0x4000` | Third-party installed app (`16384` in `packages.json`) |

### Error Codes Returned by `executeRemovePackage`
- **`50`**: Package not found in PMS registry.
- **`51`**: Not allowed to remove system app (`(flag & 0x1) != 0`); `PkgUploadViews::uninstall` responds with failure (`"uninstall failed: 51"`).

### A/B Slot & Metadata Preservation During Updates (`executeInstallPackage`)
When installing/updating an existing `appid` (e.g., PStore updating a system IME override such as `8001666679481944`):
1. Preserves `oldPkg.flag` (clearing only tombstone `0x1000`), so system apps retain `0x3` even if the incoming `.amr` sets `"supportUnInstall": true`.
2. Preserves `oldPkg.category` when the incoming manifest `props.Category` / `category` is empty.
3. Flips the A/B slot (`b = !oldPkg.b` between `/a/` and `/b/`) while keeping the opposite slot and `<pkgRoot>/<appid>/data/` (`packageDir`) intact.

## 3. Device-Specific Quirks

### X3S (`3.4.5`) Hidden App Leak Root Causes
1. **Legacy `packages.json` / dual-IME quirks**:
   - X3S has two IME packages: `8001666679481944` (`category: "Youdao_IM"`) and legacy `8080272540443923` (`name: "输入法"`, `category: "INPUT_METHOD"`, `flag: 3`, `props: null`).
   - Stock `packages.json` on X3S can omit `props` (`null`) or `flag` (`0`) for system entries whose `Category`, `AddDesktop: false`, or `Invisible: true` live in `/etc/miniapp/resources/local_packages.json`.
   - Previously, `PackageManager::listInstalledApps` merged `prevIt` metadata *after* computing `showOnDesktop` and didn't read top-level `AddDesktop`/`Invisible` from `local_packages.json`.
2. **`openpen-home` fallback bypass & `jquick_pkg_bridge` gaps**:
   - `listAppsWithVisibility()` omitted hidden system apps (`(flag & 0x3) != 0` with `!origStock`, `HOME`, `TOP_PANEL`, `GUIDE`, `Youdao_IM`), so they never appeared in OpenFalcon Settings.
   - `openpen-home/index.js` only skipped an app from the `pm.getInstalledPackages()` fallback when `visById[item.appid]` existed and `!vr.showOnOpenFalcon` — meaning omitted hidden apps fell straight through onto the desktop and could not be hidden via `⋯`.
   - `jquick_pkg_bridge::isShownOnPlatform` only checked `0x1000` (missing `0x2000`, `props.Invisible`, `INPUT_METHOD`, `IM_PANEL_DICT`, and `8080272540443923`).

### RK3562 Y02-1 (`4.34.0`) Two-Tier Package Layout
- Primary mutable registry is `/userdata/miniapp/data/mini_app/pkg/packages.json` referencing `packageDir` and `installPath` under `/userdisk/secondary/miniapp/data/mini_app/pkg/<appid>/{a,b}/`.
- Secondary presets also reside under `/oem/secondary/etc/miniapp/resources/local_packages.json`.

## 4. OpenFalcon Fixes Enforced

- `PackageManager::canUninstallApp` + `uninstallApp`: enforce Stock code `50`/`51` protection across `systemPresetIds` (`local_packages*.json` & `presetpkgs/*.amr` honoring `SystemApp: false`), `(flag & 0x1)`, `isCoreNonOverwritableSystemApp`, `isSystemShellOrOverlayAppId`, `isStockSystemCategory`, and `supportUnInstall == false`; wired into `/uninstall`, `pm.uninstallApp`, and `pm.uninstall`.
- `PackageManager::installAmr`: blocks core shell/launcher overwrites, preserves `flag`, `category`, `packageDir`, `<app>/data/`, and Stock A/B slot rotation (`a/` vs `b/`).
- `PackageManager::ensureDirectoriesAndRegistry`: returns early under `mReadOnlyStockMode` so Stock `packages.json` is never modified or stripped.
- `guardrail.cpp` & `stock_sidecar_preload.cpp`: block untrusted mutations under `/userdisk{,/secondary}/miniapp/data/mini_app/pkg/<protectedId>` and `/userdata/miniapp/data/mini_app/pkg/<protectedId>` while keeping `<protectedId>/data` writable.
- `jquick_pkg_bridge.cpp`, `openpen-home/index.js`, `desktop_prefs.rs`, `guardrail_prefs.rs`: uniformly filter `0x3000`, `props.Invisible`, `INPUT_METHOD`, `IM_PANEL_DICT`, `8080272540443923`, and shadowed legacy hidden presets while keeping user-toggleable system apps configurable in Settings.
