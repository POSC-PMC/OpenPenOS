#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# OpenPenOS adaptation of denial-port app-center/install-online.sh:
# falls back cleanly to the verified OpenPenOS local catalog when upstream /resolve returns 409.
set -eu
set -o pipefail
umask 077
assets=$1 root=$2 mode=$3 legacy=$4 selection=${5:-}
case "$mode" in apps|install|repair|update|remove|status|desktop|probe) ;; *) exit 2 ;; esac
test "$root" = "$(sed -n 's/^DENIAL_INSTALL_ROOT=//p' "$assets/install-profile.conf")"
test "$(cd "$root" && pwd -P)" = "$root"
for dir in releases packages downloads; do
    test ! -L "$root/$dir"
    mkdir -p "$root/$dir"
done
export DENIAL_CA="$assets/ca.pem"
helper="$root/.fetch-$(sha256sum "$assets/denial-fetch" | cut -d' ' -f1)"
exec 8>"$root/install.lock"
flock -n 8 || { echo '另一项安装或更新正在进行'; exit 75; }
if ! cmp -s "$assets/denial-fetch" "$helper"; then
    cp "$assets/denial-fetch" "$helper.new"
    chmod 700 "$helper.new"
    mv -f "$helper.new" "$helper"
fi
current=$(readlink -f "$root/current" 2>/dev/null || :)
case "$current" in "$root"/releases/*) ;; *) current= ;; esac
launch() {
    if [ "$mode" = desktop ]; then
        export PATH="$1/desktop-apps/bin:$PATH"
        persist=$root
        if [ -r "$root/hardware.conf" ]; then
            override=$(sed -n 's/^DENIAL_PERSIST_DIR=//p' "$root/hardware.conf" | tail -n 1)
            case "$override" in /*) persist=$override ;; esac
        fi
        for name in localsend_app piliplus; do
            entry="$persist/data/applications/$name.desktop"
            if [ ! -x "$1/desktop-apps/opt/$name/$name" ] && [ -f "$entry" ] &&
                grep -Fxq "TryExec=$root/run/denial-bin/$name" "$entry"; then
                rm -f "$entry"
            fi
        done
    fi
    flock -u 8
    exec 8>&-
    exec /bin/bash "$1/run-denial.sh" "$1" "$root" "$mode"
}
if { [ "$mode" = desktop ] || [ "$mode" = probe ]; } && [ -n "$current" ] && [ -x "$current/run-denial.sh" ]; then
    if [ -f "$current/catalog.json" ]; then
        "$helper" match "$current/catalog.json"
    else
        "$helper" legacy || exit 92
    fi
    launch "$current"
fi
work=$(mktemp -d "$root/releases/.online.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
if [ "$mode" = status ]; then
    "$helper" status "$assets/profiles.json" "$current" "$(cat "$assets/launcher-version")" >"$work/status.json"
    mv "$work/status.json" "$root/manager-status.json"
    exit 0
fi
if [ -n "$current" ]; then
    if [ -f "$current/catalog.json" ]; then
        "$helper" match "$current/catalog.json" >/dev/null 2>&1 || current=
    else
        "$helper" legacy >/dev/null 2>&1 || current=
    fi
fi
list_command=apps
if [ "${DENIAL_CENTER_LIST:-}" = 1 ]; then list_command=center-apps; fi
publish_apps() {
    if [ "$list_command" = center-apps ]; then
        printf 'DENIAL_APPS '
        cat "$work/apps.json"
    else
        mv "$work/apps.json" "$root/available-apps.json"
    fi
}
if [ "$mode" = apps ] && [ "$selection" != refresh ]; then
    for catalog in "$root/browse-catalog.json" "${current:-$work}/catalog.json"; do
        if [ -f "$catalog" ] && "$helper" match "$catalog" &&
           "$helper" "$list_command" "$catalog" "$current" "" >"$work/apps.json"; then
            publish_apps
            echo 'OpenPenOS 本地目录 · 可安装可选应用'
            exit 0
        fi
    done
    if "$helper" preview "$assets/profiles.json" "$current" >"$work/apps.json"; then
        publish_apps
        echo '启动器内置目录 · 可联网刷新'
        exit 0
    fi
fi
plan=plan
if [ "$mode" = remove ]; then
    [ -n "$current" ] && [ -f "$current/catalog.json" ] || { echo '请先更新为支持应用管理的桌面版本'; exit 1; }
    cp "$current/catalog.json" "$work/catalog.json"
    plan=remove-plan
else
    echo '正在读取应用目录'
    if ! "$helper" resolve "$work/catalog.json" "${current:-$work}/catalog.json" 2>/dev/null; then
        [ -n "$current" ] && [ -f "$current/catalog.json" ] && "$helper" match "$current/catalog.json" || exit 1
        cp "$current/catalog.json" "$work/catalog.json"
        echo '使用 OpenPenOS 已验证分包清单'
    fi
fi
if [ "$mode" = apps ]; then
    "$helper" "$list_command" "$work/catalog.json" "$current" "" >"$work/apps.json"
    mv -f "$work/catalog.json" "$root/browse-catalog.json"
    publish_apps
    echo '应用目录已就绪'
    exit 0
fi
if [ "$mode" = probe ]; then echo '设备已匹配，可以下载安装'; exit 0; fi
if [ "$mode" = desktop ]; then echo '请先安装桌面'; exit 1; fi
id=$("$helper" id "$work/catalog.json")
release=$root/releases/online-$id
"$helper" "$plan" "$work/catalog.json" "$current" "$selection" >"$work/parts"
if [ "$mode" = update ] && [ -n "$current" ] && [ -f "$root/.migration-complete" ] &&
   [ -x "$current/run-denial.sh" ] && [ -x "$current/display-session" ] &&
   [ -f "$current/catalog.json" ] && [ "$("$helper" id "$current/catalog.json")" = "$id" ] &&
   cmp -s "$current/installed.parts" "$work/parts"; then
    echo '桌面和已选组件均为最新版本'
    exit 0
fi
count=$(wc -l <"$work/parts")
total=$(awk '{s+=$3} END {printf "%.0f",s}' "$work/parts")
export DENIAL_TASK_COUNT=$((count)) DENIAL_TASK_TOTAL=$total
export DENIAL_TASK_READY=0 DENIAL_TASK_BASE=0
report() {
    printf 'DENIAL_TASK %s %s %s %s %s %s %s %s\n' "$1" "$2" "$DENIAL_TASK_READY" "$DENIAL_TASK_COUNT" "$DENIAL_TASK_BASE" "$DENIAL_TASK_TOTAL" "$3" "$4"
}
report check - 0 0
variant="$release-$(sha256sum "$work/parts" | cut -d' ' -f1)"
verified_installation() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ -f "$1/catalog.json" ] &&
        cmp -s "$1/installed.parts" "$work/parts" &&
        [ "$("$helper" id "$1/catalog.json")" = "$id" ] &&
        (cd "$1" && sha256sum -c installation.sha256 >/dev/null 2>&1 &&
            while IFS="$(printf '\t')" read -r path link; do
                [ "$(readlink "$path")" = "$link" ] || exit 1
            done <installation.links)
}
select_release() {
    ln -s "$1" "$work/next"
    mv -Tf "$work/next" "$root/current"
    rm -f "$root/browse-catalog.json"
    if [ "$mode" = remove ]; then echo '已从当前桌面移除，应用数据已保留'
    else echo '安装完成，可以离线启动桌面'; fi
}
echo '正在核对本机已安装版本'
if [ -n "$current" ] && verified_installation "$current"; then
    DENIAL_TASK_READY=$DENIAL_TASK_COUNT DENIAL_TASK_BASE=$total
    report configure - 0 0
    sh "$current/prepare-device.sh" "$current" "$root" "$legacy"
    echo '已安装当前版本，校验通过'
    exit 0
fi
if [ -f "$root/.migration-complete" ]; then
    for previous in "$release" "$variant" "$variant".* "$release".*; do
        if [ "$previous" != "$current" ] && verified_installation "$previous"; then
            DENIAL_TASK_READY=$DENIAL_TASK_COUNT DENIAL_TASK_BASE=$total
            report configure - 0 0
            sh "$previous/prepare-device.sh" "$previous" "$root" "$legacy"
            select_release "$previous"
            exit 0
        fi
    done
fi
tree="$work/release"
mkdir "$tree"
common=
while read -r name hash size; do
    cache="$root/packages/$name-$hash"
    report check "$name" 0 "$size"
    if ! (cd "$cache" 2>/dev/null && test -f ready && sha256sum -c checksums >/dev/null 2>&1); then
        file="$root/downloads/$hash.part"
        "$helper" fetch "$work/catalog.json" "$name" "$file"
        report install "$name" "$size" "$size"
        part="$work/unpack"
        mkdir "$part"
        gzip -dc "$file" | tar -xf - -C "$part"
        if [ -f "$part/shared-links" ]; then
            while IFS="$(printf '\t')" read -r key rel; do
                ln "$common/$key" "$part/tree/$rel"
            done <"$part/shared-links"
        fi
        (cd "$part" && sha256sum -c checksums >/dev/null)
        touch "$part/ready"
        if [ -e "$cache" ]; then mv "$cache" "$work/old-$name"; fi
        mv "$part" "$cache"
        rm -f "$file"
    fi
    if [ "$name" = shared ]; then common="$cache/tree"; else
        cp -al "$cache/tree/." "$tree/"
        sed 's/  tree\//  /' "$cache/checksums" >>"$tree/installation.sha256"
    fi
    DENIAL_TASK_READY=$((DENIAL_TASK_READY + 1))
    DENIAL_TASK_BASE=$((DENIAL_TASK_BASE + size))
    report ready "$name" 0 0
done <"$work/parts"
report configure - 0 0
(cd "$tree" && find . -type l | while IFS= read -r path; do printf '%s\t%s\n' "$path" "$(readlink "$path")"; done) >"$tree/installation.links"
test -x "$tree/run-denial.sh" && test -x "$tree/display-session"
sh "$tree/prepare-device.sh" "$tree" "$root" "$legacy"
if [ ! -f "$root/.migration-complete" ]; then
    touch "$root/.migration-complete"
fi
cp "$work/parts" "$tree/installed.parts"
cp "$work/catalog.json" "$tree/catalog.json"
if [ -e "$release" ]; then release=$variant; fi
if [ -e "$release" ]; then release=$(mktemp -d "$variant.XXXXXX"); rmdir "$release"; fi
mv "$tree" "$release"
select_release "$release"
