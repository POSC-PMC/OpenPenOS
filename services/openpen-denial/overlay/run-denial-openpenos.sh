#!/bin/bash
# SPDX-License-Identifier: MIT
# OpenPenOS Mesa/Panfrost session launcher for Denial desktop
set -eu
set -o pipefail
umask 077

export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

assets=$1
state=$2
mode=${3:-desktop}
runtime=$assets/runtime

test "$(uname -m)" = aarch64 || { echo 'Denial 需要 ARM64'; exit 1; }
test -x "$runtime/tools/engine-check" || { echo '请先完成 Denial 独立目录部署'; exit 1; }

system=$runtime/system
libs=$system/usr/lib/aarch64-linux-gnu
loader=$libs/ld-linux-aarch64.so.1
panfrost_dir=$state/gpu-panfrost
panfrost_libs=$panfrost_dir/usr/lib/aarch64-linux-gnu
if [ -d "$panfrost_libs" ]; then
    library_path=$panfrost_libs:$libs:$system/lib/aarch64-linux-gnu:$assets/desktop-apps/usr/lib/aarch64-linux-gnu
else
    library_path=$libs:$system/lib/aarch64-linux-gnu:$assets/desktop-apps/usr/lib/aarch64-linux-gnu
fi
bundle=$runtime/denial/usr/lib/denial/flutter
denial=$runtime/denial/usr/bin/deniald
if [ -f "$assets/deniald" ]; then
    chmod 700 "$assets/deniald"
    denial=$assets/deniald
fi
export LD_LIBRARY_PATH=
unset LD_PRELOAD LD_AUDIT

probe() {
    "$loader" --inhibit-cache --library-path "$library_path" "$denial" --version
    "$loader" --inhibit-cache --library-path "$library_path" \
        "$runtime/tools/engine-check" "$bundle/lib/libflutter_engine.so"
    if [ -x "$assets/aot-check" ] && [ -s "$assets/denial-shell-aot.so" ]; then
        "$loader" --inhibit-cache --library-path "$library_path" \
            "$assets/aot-check" "$bundle/lib/libflutter_engine.so" \
            "$assets/denial-shell-aot.so" "$bundle/data/flutter_assets" "$bundle/data/icudtl.dat"
    fi
    echo 'Denial OpenPenOS ARM64/Panfrost 运行环境检查通过'
}

if [ "$mode" = probe ]; then
    probe
    exit 0
fi

# Optional local hardware overrides in /mnt/userdisk/denial/hardware.conf
if [ -r "$state/hardware.conf" ]; then
    while IFS='=' read -r key value || [ -n "$key" ]; do
        case "$key" in
            DENIAL_DRM_CONNECTOR|DENIAL_PANEL_SCALE|DENIAL_PANEL_ORIENTATION|DENIAL_ALSA_PLAYBACK_PCM|DENIAL_POWER_DEVICE|DENIAL_BACKLIGHT|DENIAL_PERSIST_DIR|DENIAL_WIFI_INTERFACE|DENIAL_WPA_CONTROL_DIR|DENIAL_TOP_DASHBOARD|DENIAL_USE_STOCK_SHELL|DENIAL_ON_DEMAND_KEYBOARD)
                export "$key=$value"
                ;;
        esac
    done <"$state/hardware.conf"
fi

# Auto-select MIPI-DSI connector on VOP2 (disambiguating card1-DSI-1 vs card1-Writeback-1)
card=
selected_connector=
for connector in /sys/class/drm/card[0-9]*-*/status; do
    [ -r "$connector" ] || continue
    read -r status < "$connector"
    [ "$status" = connected ] || continue
    node=${connector%/*}
    node=${node##*/}
    if [ -n "${DENIAL_DRM_CONNECTOR:-}" ]; then
        [ "$node" = "$DENIAL_DRM_CONNECTOR" ] || continue
    else
        case "$node" in
            *-Writeback-*) continue ;;
            *-DSI-*) ;;
            *) [ -z "$selected_connector" ] || continue ;;
        esac
    fi
    devnode=/dev/dri/${node%%-*}
    [ -c "$devnode" ] || continue
    card=$devnode
    selected_connector=$connector
    break
done

if [ -z "$card" ]; then
    echo '未检测到已连接的 MIPI-DSI DRM 显示设备' >&2
    exit 1
fi

persist=${DENIAL_PERSIST_DIR:-$state}
mkdir -p "$persist"
persist=$(cd "$persist" && pwd -P)

if [ "$mode" = desktop ]; then
    probe
    systemctl start upower.service 2>/dev/null || true
    exec /usr/local/sbin/openpenos-denial-session /bin/bash "$assets/run-denial-openpenos.sh" "$assets" "$state" session
fi

test "$mode" = session
test -n "${DENIAL_SESSION_READY:-}" && test -n "${DENIAL_SESSION_RELEASED:-}"

if [ -r "$runtime/share/fonts/NotoColorEmoji.ttf" ]; then
    export DENIAL_EMOJI_FONT=$runtime/share/fonts/NotoColorEmoji.ttf
fi

connector_dir=${selected_connector%/*}
connector_id=${connector_dir##*/}
output=${connector_id#*-}
native_mode=$(head -n 1 "$connector_dir/modes")
native_width=${native_mode%x*}
native_height=${native_mode#*x}

# Compute OpenPenOS visible strip geometry from panel scanout mode
if [ "$native_width" = "480" ] && [ "$native_height" = "960" ]; then
    # Youdao P5: 480x960 DSI panel, visible strip 266x960 at x=107
    panel_x=107
    panel_y=0
    panel_width=266
    panel_height=960
elif [ "$native_width" = "480" ] && [ "$native_height" = "800" ]; then
    # Youdao X3S: 480x800 DSI panel, visible strip 254x800 at x=113
    panel_x=113
    panel_y=0
    panel_width=254
    panel_height=800
else
    panel_x=0
    panel_y=0
    panel_width=$native_width
    panel_height=$native_height
fi

orientation=${DENIAL_PANEL_ORIENTATION:-portrait}
if [ "$orientation" = "landscape" ]; then
    grip="$(load_sys_cfg grip_hand 2>/dev/null || echo left)"
    if [ "$grip" = "right" ]; then
        panel_rotation=90
    else
        panel_rotation=270
    fi
else
    panel_rotation=0
fi

panel_transform=$panel_rotation
[ "$panel_rotation" != 0 ] || panel_transform=normal
export DENIAL_OUTPUT_VIEWPORT="$output,$panel_x,$panel_y,$panel_width,$panel_height"
printf 'transform=%s,%s\nscale=%s,%s\n' "$output" "$panel_transform" "$output" "${DENIAL_PANEL_SCALE:-1}" >"$state/panel-output.conf"
output_config=$state/panel-output.conf
echo "DENIAL_PANEL mode=$native_mode viewport=$DENIAL_OUTPUT_VIEWPORT transform=$panel_transform orientation=$orientation"

export HOME=$persist
export XDG_CONFIG_HOME=$persist/config
export XDG_CACHE_HOME=$state/cache
export XDG_DATA_HOME=$persist/data
export XDG_STATE_HOME=$persist/.local/state
export XDG_RUNTIME_DIR=$state/run
mkdir -p "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"

if [ "${DENIAL_USE_STOCK_SHELL:-0}" != 1 ] && [ -s "$assets/denial-shell-aot.so" ]; then
    patched=$XDG_RUNTIME_DIR/denial-pen-shell
    mkdir -p "$patched/lib"
    if [ -s "$assets/shell-fonts/MaterialIcons-Regular.otf" ]; then
        [ ! -L "$patched/data" ] || rm -f "$patched/data"
        mkdir -p "$patched/data/flutter_assets/fonts"
        for entry in "$bundle/data"/*; do
            [ "${entry##*/}" = flutter_assets ] || ln -sfn "$entry" "$patched/data/${entry##*/}"
        done
        for entry in "$bundle/data/flutter_assets"/*; do
            [ "${entry##*/}" = fonts ] || ln -sfn "$entry" "$patched/data/flutter_assets/${entry##*/}"
        done
        for entry in "$bundle/data/flutter_assets/fonts"/*; do
            ln -sfn "$entry" "$patched/data/flutter_assets/fonts/${entry##*/}"
        done
        ln -sfn "$assets/shell-fonts/MaterialIcons-Regular.otf" "$patched/data/flutter_assets/fonts/MaterialIcons-Regular.otf"
    else
        ln -sfn "$bundle/data" "$patched/data"
    fi
    ln -sf "$bundle/lib/libflutter_engine.so" "$patched/lib/libflutter_engine.so"
    ln -sf "$assets/denial-shell-aot.so" "$patched/lib/libapp.so"
    bundle=$patched
fi

export DENIAL_COMPOSITOR_BINARY=$assets/denial-command.sh
export DENIAL_PORT_COMPOSITOR=$denial
export DENIAL_PORT_LOADER=$loader
export DENIAL_PORT_LIBRARY_PATH=$library_path
export DENIAL_PEN_SYSTEM_HELPER=$assets/openpenos-denial-system.sh
export DENIAL_PEN_VOLUME_HELPER=$assets/openpenos-denial-volume.sh
export DENIAL_PEN_SESSION_AUTH=1
chmod 700 "$DENIAL_COMPOSITOR_BINARY" "$DENIAL_PEN_SYSTEM_HELPER" "$DENIAL_PEN_VOLUME_HELPER"

if [ -z "${DENIAL_ALSA_PLAYBACK_PCM:-}" ]; then
    if tr -d '\0' </proc/device-tree/compatible 2>/dev/null | grep -q "youdao,p5"; then
        export DENIAL_ALSA_PLAYBACK_PCM="plug:spk_softvol"
    else
        export DENIAL_ALSA_PLAYBACK_PCM="plug:spk_dmix"
    fi
fi

if [ ! -e "$XDG_DATA_HOME/fonts" ]; then
    ln -s "$runtime/share/fonts" "$XDG_DATA_HOME/fonts"
fi

# Mainline Mesa 25.0 Panfrost + KMSRO configuration (with EGL_ANDROID_native_fence_sync)
export XKB_CONFIG_ROOT=$system/usr/share/X11/xkb
export FONTCONFIG_FILE=$assets/fonts.conf
if [ -d "$panfrost_libs/dri" ]; then
    export DENIAL_PANFROST_DIR=$panfrost_dir
    export GBM_BACKENDS_PATH=$panfrost_libs/gbm
    export LIBGL_DRIVERS_PATH=$panfrost_libs/dri
    export __EGL_VENDOR_LIBRARY_FILENAMES=$panfrost_dir/50_mesa.json
else
    export LIBGL_DRIVERS_PATH=$libs/dri
    export __EGL_VENDOR_LIBRARY_FILENAMES=$system/usr/share/glvnd/egl_vendor.d/50_mesa.json
fi
export DENIAL_NO_VULKAN=1
export NO_COLOR=1
export DENIAL_GL_DIAGNOSTICS_DIR=$state
export LIBSEAT_BACKEND=${LIBSEAT_BACKEND:-builtin}
export SEATD_VTBOUND=0
unset DISPLAY WAYLAND_DISPLAY LD_PRELOAD LIBGL_ALWAYS_SOFTWARE

MALI_LIB=
. "$assets/desktop-runtime.sh"
. "$assets/audio-runtime.sh"

cleanup_session() {
    stop_audio
    stop_session_bus
}
trap cleanup_session EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

export DENIAL_MOBILE_DEFAULT_FULLSCREEN=${DENIAL_MOBILE_DEFAULT_FULLSCREEN:-1}
export DENIAL_RESIZE_ON_SCREEN_KEYBOARD=${DENIAL_RESIZE_ON_SCREEN_KEYBOARD:-1}
if welcome_window_exceeds_output "$panel_width" "$panel_height" "$panel_rotation" "${DENIAL_PANEL_SCALE:-1}"; then
    export DENIAL_DEFER_WELCOME=1
    export DENIAL_FIT_INITIAL_WINDOWS=1
    export DENIAL_ON_DEMAND_KEYBOARD=${DENIAL_ON_DEMAND_KEYBOARD:-1}
    DENIAL_TOP_DASHBOARD=${DENIAL_TOP_DASHBOARD:-1}
fi
if [ "${DENIAL_TOP_DASHBOARD:-0}" = 1 ]; then
    export DENIAL_TOP_DASHBOARD
else
    unset DENIAL_TOP_DASHBOARD
fi

setup_desktop_apps
export DENIAL_PEN_VOLUME_HELPER=$assets/openpenos-denial-volume.sh
export DENIAL_PEN_SYSTEM_HELPER=$assets/openpenos-denial-system.sh
export DENIAL_PEN_SESSION_AUTH=1

# Register one-tap launcher card inside Denial to switch back to OpenFalcon desktop
mkdir -p "$XDG_RUNTIME_DIR/denial-bin" "$XDG_DATA_HOME/applications"
ln -sf "$assets/desktop-app.sh" "$XDG_RUNTIME_DIR/denial-bin/openpenos-switch-openfalcon"
falcon_icon=$runtime/denial/usr/share/icons/hicolor/512x512/apps/org.denialwm.Settings.png
cat >"$XDG_DATA_HOME/applications/openpenos.openfalcon.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=OpenFalcon Desktop
Name[zh_CN]=OpenFalcon 桌面
Comment=Switch back to OpenPenOS OpenFalcon PureBlack desktop
Exec=$XDG_RUNTIME_DIR/denial-bin/openpenos-switch-openfalcon
TryExec=$XDG_RUNTIME_DIR/denial-bin/openpenos-switch-openfalcon
Icon=$falcon_icon
Categories=System;
EOF

# Re-assert Mesa 25.0 Panfrost environment for deniald after setup_desktop_apps
if [ -d "$panfrost_libs/dri" ]; then
    export GBM_BACKENDS_PATH=$panfrost_libs/gbm
    export LIBGL_DRIVERS_PATH=$panfrost_libs/dri
    export __EGL_VENDOR_LIBRARY_FILENAMES=$panfrost_dir/50_mesa.json
else
    export LIBGL_DRIVERS_PATH=$libs/dri
    export __EGL_VENDOR_LIBRARY_FILENAMES=$system/usr/share/glvnd/egl_vendor.d/50_mesa.json
fi
unset LD_LIBRARY_PATH LD_PRELOAD LIBGL_ALWAYS_SOFTWARE

: >"$DENIAL_SESSION_READY"
while [ ! -f "$DENIAL_SESSION_RELEASED" ]; do sleep 0.05; done

clients=/sys/kernel/debug/dri/${card##*/card}/clients
waited=0
while [ -r "$clients" ] && awk '$4 == "y" { found = 1 } END { exit !found }' "$clients"; do
    if [ "$waited" -ge 40 ]; then
        echo 'DRM master 未释放，无法接管显示' >&2
        exit 1
    fi
    sleep 0.1
    waited=$((waited + 1))
done

set --
if [ -n "${output_config:-}" ]; then
    set -- --output-config "$output_config"
fi

start_session_bus
start_audio

render_arg=
for rnode in /sys/class/drm/renderD*; do
    [ -e "$rnode/device/driver" ] || continue
    rdrv="$(basename "$(readlink "$rnode/device/driver" 2>/dev/null || true)")"
    if [ "$rdrv" = "panfrost" ] || [ "$rdrv" = "panthor" ]; then
        rdev="/dev/dri/$(basename "$rnode")"
        if [ -c "$rdev" ]; then
            render_arg="--render-device $rdev"
            break
        fi
    fi
done
if [ -z "$render_arg" ]; then
    render_arg="--render-device $card"
fi

# shellcheck disable=SC2086
"$loader" --inhibit-cache --library-path "$library_path" \
    "$denial" --device "$card" $render_arg --wayland --no-xwayland --no-polkit-agent \
    --flutter-bundle "$bundle" "$@"
