#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# OpenPenOS Panfrost/Mesa adaptation of denial-port desktop-app.sh
set -eu

app=${0##*/}
if [ "$app" = "openpenos-switch-openfalcon" ]; then
    exec /usr/local/sbin/openpenos-desktop switch openfalcon
fi

runtime=$DENIAL_PORT_RUNTIME
desktop=$DENIAL_PORT_DESKTOP
case "$app" in
    localsend_app|yetease-music|piliplus|denial-app-fluffychat)
        desktop=$(cd "$desktop" && pwd -P)
        if [ -d "${desktop%/*}/runtime" ]; then runtime=${desktop%/*}/runtime; fi
        export DENIAL_PORT_DESKTOP=$desktop DENIAL_PORT_RUNTIME=$runtime ;;
esac
panfrost_dir=${DENIAL_PANFROST_DIR:-/mnt/userdisk/denial/gpu-panfrost}
panfrost_libs=$panfrost_dir/usr/lib/aarch64-linux-gnu
if [ -d "$panfrost_libs/dri" ]; then
    libs=$panfrost_libs:$desktop/usr/lib/aarch64-linux-gnu:$desktop/lib/aarch64-linux-gnu
    export GBM_BACKENDS_PATH=$panfrost_libs/gbm
    export LIBGL_DRIVERS_PATH=$panfrost_libs/dri:$desktop/usr/lib/aarch64-linux-gnu/dri:$runtime/system/usr/lib/aarch64-linux-gnu/dri
    export __EGL_VENDOR_LIBRARY_FILENAMES=$panfrost_dir/50_mesa.json
else
    libs=$desktop/usr/lib/aarch64-linux-gnu:$desktop/lib/aarch64-linux-gnu
    export LIBGL_DRIVERS_PATH=$desktop/usr/lib/aarch64-linux-gnu/dri:$runtime/system/usr/lib/aarch64-linux-gnu/dri
    export __EGL_VENDOR_LIBRARY_FILENAMES=$XDG_RUNTIME_DIR/denial-mesa-egl.json
fi
export XDG_DATA_DIRS=$desktop/usr/share:$runtime/denial/usr/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}
export GDK_BACKEND=wayland
export XKB_CONFIG_ROOT=$runtime/system/usr/share/X11/xkb
export XLOCALEDIR=$desktop/usr/share/X11/locale
if [ -r "$XDG_RUNTIME_DIR/denial-fonts.conf" ]; then
    export FONTCONFIG_FILE=$XDG_RUNTIME_DIR/denial-fonts.conf
fi
export GSETTINGS_SCHEMA_DIR=$desktop/usr/share/glib-2.0/schemas
if [ -r "$XDG_RUNTIME_DIR/denial-pixbuf-loaders.cache" ]; then
    export GDK_PIXBUF_MODULE_FILE=$XDG_RUNTIME_DIR/denial-pixbuf-loaders.cache
fi

case "$app" in
    localsend_app|yetease-music|piliplus|denial-app-fluffychat) exec >>"$XDG_RUNTIME_DIR/$app.log" 2>&1 ;;
esac
codec_path=
gpu_requested=1
case "$app" in
    localsend_app|yetease-music|denial-app-fluffychat|pen-hardware)
        query=$desktop/usr/lib/aarch64-linux-gnu/libgtk-3-0/gtk-query-immodules-3.0
        module=$desktop/usr/lib/aarch64-linux-gnu/gtk-3.0/3.0.0/immodules/im-wayland.so
        if [ -x "$query" ] && [ -r "$module" ]; then
            cache=$(mktemp "$XDG_RUNTIME_DIR/pen-immodules.XXXXXX")
            if LD_LIBRARY_PATH=$libs "$query" "$module" >"$cache"; then
                mv "$cache" "$XDG_RUNTIME_DIR/pen-immodules.cache"
                export GTK_IM_MODULE_FILE=$XDG_RUNTIME_DIR/pen-immodules.cache GTK_IM_MODULE=wayland
            else
                rm -f "$cache"
            fi
        fi ;;
esac
case "$app" in
    denial-settings)
        if [ "${DENIAL_DEFER_WELCOME:-0}" = 1 ] && [ "$#" -eq 2 ] &&
           [ "$1" = --welcome ] && [ "$2" = --autostart ]; then
            echo 'DENIAL_WELCOME deferred because the output is smaller than the Welcome window'
            exit 0
        fi
        system_libs=$runtime/system/usr/lib/aarch64-linux-gnu
        loader=$system_libs/ld-linux-aarch64.so.1
        settings=$runtime/denial/usr/lib/denial-apps/settings
        settings_libs=$desktop/usr/lib/aarch64-linux-gnu:$desktop/lib/aarch64-linux-gnu:$system_libs:$runtime/system/lib/aarch64-linux-gnu
        export DENIAL_SETTINGS_LOG=$XDG_RUNTIME_DIR/settings-wgpu.log
        : >"$DENIAL_SETTINGS_LOG"
        if [ "${DENIAL_SETTINGS_SOFTWARE:-0}" != 1 ] &&
           [ -f "$panfrost_libs/dri/panfrost_dri.so" ] &&
           [ -f "$panfrost_libs/libwayland-egl.so.1" ]; then
            unset LIBGL_ALWAYS_SOFTWARE VK_DRIVER_FILES VK_ICD_FILENAMES
            hw_libs=$panfrost_libs:$settings_libs
            export WGPU_BACKEND=gl
            export GBM_BACKENDS_PATH=$panfrost_libs/gbm
            export LIBGL_DRIVERS_PATH=$panfrost_libs/dri:$desktop/usr/lib/aarch64-linux-gnu/dri:$system_libs/dri
            export __EGL_VENDOR_LIBRARY_FILENAMES=$panfrost_dir/50_mesa.json
            echo 'hardware=panfrost-gles' >"$XDG_RUNTIME_DIR/settings-renderer"
            set +e
            "$loader" --inhibit-cache --library-path "$hw_libs" "$settings" "$@"
            rc=$?
            set -e
            if [ "$rc" -eq 0 ] || [ "$rc" -eq 130 ] || [ "$rc" -eq 143 ]; then
                exit "$rc"
            fi
            unset WGPU_BACKEND
            echo "Panfrost GLES renderer exited with $rc; falling back to lavapipe" >>"$DENIAL_SETTINGS_LOG"
        fi
        export LIBGL_ALWAYS_SOFTWARE=1
        export LIBGL_DRIVERS_PATH=$desktop/usr/lib/aarch64-linux-gnu/dri:$runtime/system/usr/lib/aarch64-linux-gnu/dri
        export __EGL_VENDOR_LIBRARY_FILENAMES=$XDG_RUNTIME_DIR/denial-mesa-egl.json
        export VK_DRIVER_FILES="$XDG_RUNTIME_DIR/denial-lavapipe.json"
        export VK_ICD_FILENAMES=$VK_DRIVER_FILES
        export LP_NUM_THREADS=${DENIAL_SOFTWARE_RENDER_THREADS:-$(awk '/^MemTotal:/ { if ($2 < 1500000) print 1; else print 2; exit }' /proc/meminfo 2>/dev/null || echo 1)}
        echo 'software=lavapipe' >"$XDG_RUNTIME_DIR/settings-renderer"
        exec "$loader" --inhibit-cache --library-path "$settings_libs" "$settings" "$@"
        ;;
    denial-app-fluffychat)
        app=fluffychat
        bundle=$desktop/opt/fluffychat
        export PATH=$bundle/bin:$PATH
        libs=$libs:${desktop%/*}/components/mpv-2/lib:${desktop%/*}/components/webkitgtk-4.1/lib
        export WEBKIT_EXEC_PATH=${desktop%/*}/components/webkitgtk-4.1/webkit2gtk-4.1
        export GTK_CSD=0
        export GTK_USE_PORTAL=0
        case ${LANG:-C} in C|C.*|POSIX) export LANG=zh_CN.UTF-8 LANGUAGE=zh_CN ;; esac
        mkdir -p "$HOME/Documents" "$HOME/Downloads"
        ;;
    localsend_app)
        bundle=$desktop/opt/localsend_app
        ;;
    yetease-music)
        bundle=$desktop/opt/yeteasemusic
        if [ -d "$bundle/alsa-lib" ]; then export ALSA_PLUGIN_DIR=$bundle/alsa-lib; fi
        export YETEASE_DATA_DIR=${YETEASE_DATA_DIR:-$XDG_DATA_HOME/yeteasemusic}
        mkdir -p "$YETEASE_DATA_DIR"
        ;;
    piliplus)
        bundle=$desktop/opt/piliplus
        codec_path=$bundle/rk-codecs:
        gpu_requested=${PILIPLUS_GPU:-1}
        export PILIPLUS_PEN=1
        export PATH=$bundle/bin:$PATH
        query=$desktop/usr/lib/aarch64-linux-gnu/libgtk-3-0/gtk-query-immodules-3.0
        module=$desktop/usr/lib/aarch64-linux-gnu/gtk-3.0/3.0.0/immodules/im-wayland.so
        if [ -x "$query" ] && [ -r "$module" ]; then
            LD_LIBRARY_PATH=$codec_path$bundle/lib:$libs "$query" "$module" >"$XDG_RUNTIME_DIR/piliplus-immodules.cache"
            export GTK_IM_MODULE_FILE=$XDG_RUNTIME_DIR/piliplus-immodules.cache
            export GTK_IM_MODULE=wayland
        fi
        mkdir -p "$HOME/Documents" "$HOME/Downloads"
        if [ ! -e "$XDG_CONFIG_HOME/user-dirs.dirs" ]; then
            printf 'XDG_DOCUMENTS_DIR="%s/Documents"\nXDG_DOWNLOAD_DIR="%s/Downloads"\n' "$HOME" "$HOME" \
                >"$XDG_CONFIG_HOME/user-dirs.dirs"
        fi
        [ ! -d "$bundle/alsa-lib" ] || export ALSA_PLUGIN_DIR=$bundle/alsa-lib
        ;;
    pen-hardware)
        export LIBGL_ALWAYS_SOFTWARE=1
        exec /bin/sh "$DENIAL_PORT_HARDWARE" "$@"
        ;;
    *) exit 2 ;;
esac

common=${desktop%/*}/components/linux-arm64-libs/lib
if [ -d "$common" ]; then libs=$libs:$common; fi
export LD_LIBRARY_PATH=$codec_path$bundle/lib:$libs
if [ "$app" = fluffychat ]; then "$bundle/bin/start-keyring"; fi

if [ "$gpu_requested" = 1 ] && [ "${FLUTTER_LINUX_RENDERER:-}" != software ]; then
    unset LIBGL_ALWAYS_SOFTWARE LD_PRELOAD
    export GDK_GL=gles
    echo "DENIAL_FLUTTER app=$app selected=panfrost-mesa-gles"
    exec "$bundle/$app" "$@"
fi

if [ "$app" != piliplus ]; then
    export LIBGL_ALWAYS_SOFTWARE=1
    export FLUTTER_LINUX_RENDERER=software
    export LP_NUM_THREADS=${DENIAL_SOFTWARE_RENDER_THREADS:-$(awk '/^MemTotal:/ { if ($2 < 1500000) print 1; else print 2; exit }' /proc/meminfo 2>/dev/null || echo 1)}
    echo "DENIAL_FLUTTER app=$app selected=flutter-software"
fi
exec "$bundle/$app" "$@"
