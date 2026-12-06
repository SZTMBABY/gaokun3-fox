#!/usr/bin/env bash
#
# 把 OrangeFox ramdisk 铺到华为 MateBook E Go（gaokun3）的 ESP，并写一个由 gk3boot 加载的
# systemd-boot 条目。铺完不会重启，也不改 loader.conf 的 default。
#
#   bash deploy.sh              先探状态，探完再给菜单（安装 / 卸载）
#   bash deploy.sh --install    安装（先列清单并等确认；--yes 跳过）
#   bash deploy.sh --remove     卸载
#   bash deploy.sh --status     只读：把状态打一遍，不写任何东西
#   bash deploy.sh --boot       把【下一次】启动设为 OrangeFox（写 EFI 变量，不重启）
#   bash deploy.sh --unboot     撤销上一次 --boot
#   bash deploy.sh --dry-run    演练：全部走一遍但不写 ESP
#
# ★ 条目走 gk3boot 的 gk3.initrd，而不是「同一个内核 + 换一个 initrd」的普通条目。
#   普通条目要把内核命令行抄进自己条目里，而 androidboot.slot_suffix 是个字面常量：
#   OTA 换槽之后没有任何环节会更新它，recovery 于是按过时的槽去读 super 元数据，
#   非活跃槽的元数据停在补齐之前，dm 设备比 ext4 声明的短，内核回 bad geometry，四卷全挂不上。
#   gk3.initrd 把槽的决定收回入口：gk3boot 用 BCAB 算出当前槽，注入 slot_suffix，
#   内核与 DTB 取当前槽的 boot_x（跟着 OTA 走），只有 initrd 换成 ESP 上这一份。
#   所以本条目里不写 androidboot.*，也不写 linux/devicetree —— 它 chainload gk3boot.efi。
#
# ★ gk3boot 是硬依赖：0.3.0 才有 gk3.initrd。本仓库内嵌 0.3.0 的 gk3boot.efi
#   （144,499 B，来自 gaokun3-dev/gk3boot 的 release，sha256 已核对）。
#
# ★ 顺序：连上 adb → 确认拿到 root（拿不到直接报错）→ 把整机状态探完 → 才给选项。
#   探的内容包括 adb 路径、机型与槽位、ESP 容量、安卓是否可用、已装未装、gk3boot 三种状态。
#
# ★ 只有一条落点，就是 2026-12-06 手工部署走的那条：
#       EFI/gk3boot/<仓库里的版本>/gk3boot.efi
#   只让本仓库的条目指它；Android 正在用的那份（另一个版本目录）一个字节都不动。
#   没有第二落点、也不覆盖：
#     不存在 → 新建目录写入
#     已一致 → 跳过
#     不一致 → 停下来报错，什么都不写，先人工处理再重跑
set -uo pipefail

# MSYS（Git for Windows 的 bash）会把看起来像 Unix 绝对路径的参数改写成 Windows 路径，
# 于是 `adb push 本地 /data/local/tmp/x` 会被改成 `本地 C:/Program Files/Git/data/...`。
# 设备侧路径必须原样传给 adb，所以关掉这层改写。
export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL='*'

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RAMDISK_LOCAL="$REPO/ramdisk/orangefox-gaokun3.ramdisk.img"
RAMDISK_SHA_LOCAL="$RAMDISK_LOCAL.sha256"
GK3_LOCAL="$REPO/gk3boot/gk3boot.efi"
GK3_VER_FILE="$REPO/gk3boot/VERSION"

# ESP 上的路径（一律 ESP 根相对，不带前导斜杠；条目里的 efi/options 才带）
RAMDISK_ESP=fox/ramdisk.img
ENTRY_ESP=loader/entries/gk3boot-fox.conf
ENTRY_ID=gk3boot-fox
# GK3_ESP 依赖 GK3_VER，等读完 gk3boot/VERSION 再拼（见下面的参数解析之后）

# 旧版（2026-11-30 那版）铺过的东西，卸载时一并清理
LEGACY_ENTRY_PREFIX=gaokun3-fox
LEGACY_IMG=orangefox-gaokun3.ramdisk.img
LEGACY_GK3_ESP=fox/gk3boot.efi

ESP_DIR=/mnt/gaokun3_fox                 # 设备上的临时挂载点
TMP_DIR=/data/local/tmp/gaokun3-fox
EFI_DIR=$TMP_DIR/efivars
GUID=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f   # systemd-boot 的厂商 GUID
VAR=LoaderEntryOneShot-$GUID

ACTION=""
ASSUME_YES=0
DRY_RUN=0
GK3_VER=""
for a in "$@"; do
    case "$a" in
    --install|--deploy) ACTION=--install ;;
    --status|--remove|--boot|--unboot) ACTION=$a ;;
    --yes|-y) ASSUME_YES=1 ;;
    --dry-run) DRY_RUN=1 ASSUME_YES=1 ;;
    -h|--help) sed -n '3,/^set -uo pipefail/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \?//'; exit 0 ;;
    *) echo "✗ 不认识的参数：$a（--help 看用法）" >&2; exit 2 ;;
    esac
done
[ -f "$GK3_VER_FILE" ] && GK3_VER=$(tr -d ' \r\n' < "$GK3_VER_FILE")

say()  { echo "  $*"; }
step() { echo; echo "── $* ──"; }
die()  { echo "✗ $*" >&2; exit 1; }

# 版本号缺失时先停：否则 GK3_ESP 会拼成 EFI/gk3boot//gk3boot.efi 这种怪路径，
# --status 会照着它去比对，报出来的结论没有意义。
[ -n "$GK3_VER" ] || die "$GK3_VER_FILE 不存在或是空的（里面应是版本号，如 0.3.0）—— 仓库不完整"
GK3_ESP=EFI/gk3boot/$GK3_VER/gk3boot.efi

# ── 找 adb ────────────────────────────────────────────────────────────────
# 不写死任何路径：每台机器的 adb 位置都不一样。顺序是
#   1) 环境变量 ADB 直接指定
#   2) PATH 里叫 adb / adb.exe 的
#   3) ANDROID_SDK_ROOT / ANDROID_HOME / ANDROID_SDK_HOME 下的 platform-tools
#   4) 各家默认安装位置（Android Studio、scoop、brew、发行版包、chocolatey）
#   5) 最后按文件名在几个常见根目录下有界搜一遍（限深度 4，不扫整盘）
find_adb() {
    command -v adb >/dev/null 2>&1 && { command -v adb; return 0; }
    local root cand
    for root in "${ANDROID_SDK_ROOT:-}" "${ANDROID_HOME:-}" "${ANDROID_SDK_HOME:-}" \
                "${LOCALAPPDATA:-}/Android/Sdk" \
                "$HOME/AppData/Local/Android/Sdk" \
                "$HOME/Library/Android/sdk" \
                "$HOME/Android/Sdk" \
                "$HOME/scoop/apps/adb/current" \
                "$HOME/scoop/apps/platform-tools/current" \
                "/usr/local/share/android-sdk" "/opt/android-sdk" "/usr/lib/android-sdk"; do
        [ -n "$root" ] || continue
        for cand in "$root/platform-tools/adb.exe" "$root/platform-tools/adb" "$root/adb.exe" "$root/adb"; do
            [ -x "$cand" ] && { printf '%s\n' "$cand"; return 0; }
        done
    done
    # 包管理器通常把可执行直接放进 bin
    for cand in "/c/ProgramData/chocolatey/bin/adb.exe" "/usr/local/bin/adb" "/usr/bin/adb" \
                "/opt/homebrew/bin/adb" "$HOME/bin/adb"; do
        [ -x "$cand" ] && { printf '%s\n' "$cand"; return 0; }
    done
    # 兜底：按文件名找（限深度，避免扫整盘）
    for root in "${USERPROFILE:-/c/Users/${USERNAME:-}}" "$HOME" "/usr/local" "/opt"; do
        [ -d "$root" ] || continue
        cand=$(find "$root" -maxdepth 4 -type f \( -name adb -o -name adb.exe \) 2>/dev/null | head -1)
        [ -n "$cand" ] && [ -x "$cand" ] && { printf '%s\n' "$cand"; return 0; }
    done
    return 1
}
if [ -n "${ADB:-}" ]; then
    [ -x "$ADB" ] || die "环境变量 ADB 指向的 $ADB 不可执行"
else
    ADB=$(find_adb) || die "找不到 adb。装 Android SDK platform-tools（或把 adb 加进 PATH），也可以设环境变量 ADB 指过去。"
fi
export ADB

# ★ adb 首次启动 server 时会 fork 一个 daemon，而那个 daemon 会继承当前进程的
#   stdout/stderr。若之后用 $(...) 或管道收集输出，管道写端被 daemon 一直持有，
#   命令替换就永远等不到 EOF —— 表现为「脚本卡死在第一步、一个字都不输出」。
#   所以第一件事就是把 server 起起来，并且让它的三个标准流全部指向 /dev/null。
"$ADB" start-server < /dev/null > /dev/null 2>&1

# ── 找设备 ────────────────────────────────────────────────────────────────
# 序列号会漂（换机、重装都可能变），而 `adb -s gaokun3` 是错的：gaokun3 是 product
# 名不是序列号，拿它当 -s 会 device not found。所以按 ro.product.device 认机。
SER=${SER:-}
if [ -z "$SER" ]; then
    for c in $("$ADB" devices 2>/dev/null < /dev/null | tr -d '\r' | awk 'NR>1 && $2=="device"{print $1}'); do
        if [ "$("$ADB" -s "$c" shell getprop ro.product.device 2>/dev/null < /dev/null | tr -d '\r')" = gaokun3 ]; then
            SER=$c
            break
        fi
    done
fi
[ -n "$SER" ] || die "adb 里看不到 gaokun3。三种可能：没连 USB、设备上没允许 USB 调试、或者这台机器根本没装安卓系统（本仓库只给装了安卓的机器用）。"
export SER

S() { "$ADB" -s "$SER" shell "$@" < /dev/null 2>&1 | tr -d '\r'; }
# S 的退出状态永远是 tr 的（0），只能用来取输出。需要设备端命令成败时用 Sex：
# 丢输出、只回传设备端 exit code。否则 `S "[ -f x ]" || die` 这类判断全部失效
# （该拦的不拦，而 `S "[ -f x ]" && die` 则会永远误报）。
Sex() { "$ADB" -s "$SER" shell "$@" < /dev/null > /dev/null 2>&1; }

# 推一个本地文件到设备。失败时把 adb 自己那一行带出来 —— 否则只看到
# 「推送失败」，不知道是路径不对、设备断线还是没权限。
push_to() {   # $1 = 本地文件，$2 = 设备路径
    local out
    out=$("$ADB" -s "$SER" push "$(win "$1")" "$2" 2>&1) || \
        die "adb push 到 $2 失败：$(printf '%s\n' "$out" | tail -1)"
}

# 写 ESP 上的文件：先写到同目录的 .new，回读 sha256 确认，再 mv 覆盖。
# FAT 上 rename 是原子的，所以中途断电或 cp 失败只会留下一个 .new，
# 不会把正在用的那份写坏 —— 否则 gk3boot.efi 写一半，下次安装会卡在「不一致」分支，
# 只能人工去 ESP 上删文件。
install_file() {   # $1 设备侧源、$2 目标路径、$3 期望 sha256、$4 显示名
    local src=$1 dst=$2 tmp=$2.new want=$3 name=$4 got
    Sex "cp '$src' '$tmp'" || die "写 $name 失败（$tmp）"
    S "sync"
    got=$(sha_dev "$tmp")
    [ "$got" = "$want" ] || { Sex "rm -f '$tmp'"; die "$name 落盘后 sha256 是 ${got:-空}，期望 $want —— 已放弃，原文件没被动过"; }
    Sex "mv -f '$tmp' '$dst'" || { Sex "rm -f '$tmp'"; die "把 $name 换到位失败（$dst）"; }
    S "sync"
}

# ── 前置检查 ──────────────────────────────────────────────────────────────
[ "$(S 'echo ok')" = ok ] || die "adb 连不上 $SER（adb devices 看看）"

# 挂 ESP、写引导文件全靠 adb shell 的 root 身份，拿不到 root 什么都做不了，
# 所以放在最前面，别等探到一半才失败。
ROOT_UID=$(S 'id -u')
[ "$ROOT_UID" = 0 ] \
    || die "adb 拿不到 root（id -u = ${ROOT_UID:-空}）。挂 ESP 需要 root：先试 adb root，或在设备上给 adb shell 授权 su，再重跑。"

SLOT=$(S 'getprop ro.boot.slot_suffix')
case "$SLOT" in _a|_b) ;; *) die "读不到 ro.boot.slot_suffix（拿到 '$SLOT'）" ;; esac
ROM_VER=$(S 'getprop ro.vendor.gaokun3.version')
[ -n "$ROM_VER" ] || ROM_VER="读不到"

ESP_DEV=/dev/block/by-name/EFI_system_partition
[ "$(S "test -b $ESP_DEV && echo yes")" = yes ] \
    || die "找不到 $ESP_DEV（本机 ESP 的 PARTLABEL 叫 EFI_system_partition，不叫 esp）"

# 挂 ESP。判据是「这个分区上有 loader/ 目录」，不是「里面有条目」：
#   - 有 loader/ 才像 ESP，防挂错分区（这条保险保留）
#   - 但不要求 loader/entries/*.conf 存在 —— 否则条目一旦被清空，
#     连卸载和看现状都会被同一个检查拦住，装不上也卸不掉
mount_esp() {   # $1 = ro|rw；成功回 OK
    S "mkdir -p $ESP_DIR
       mountpoint -q $ESP_DIR && umount $ESP_DIR
       mount -t vfat -o ${1:-ro} $ESP_DEV $ESP_DIR || { echo NOMOUNT; exit 1; }
       test -d $ESP_DIR/loader || { umount $ESP_DIR 2>/dev/null; echo NOESP; exit 1; }
       echo OK"
}
umount_esp() { S "mountpoint -q $ESP_DIR && umount $ESP_DIR; rmdir $ESP_DIR 2>/dev/null" >/dev/null 2>&1; }
umount_efivars() { S "mountpoint -q $EFI_DIR && umount $EFI_DIR" >/dev/null 2>&1; }
# 退出时两个挂载点都收干净：efivarfs 不收的话，最后那句 rm -rf $TMP_DIR 会因为它
# 还挂着而删不净，留下一个空目录加一个挂载点。
# 退出时收干净：两个挂载点先卸，再删临时目录 —— 否则挂载点还在时 rm -rf 删不掉，
# 会在 /data 上留下一个空目录加一个挂载点。
cleanup() { umount_esp; umount_efivars; S "rm -rf $TMP_DIR" >/dev/null 2>&1; }
trap cleanup EXIT
need_mounted() {   # $1 = ro|rw
    local r; r=$(mount_esp "${1:-ro}")
    [ "$r" = OK ] || die "挂不上 ESP，或这个分区上没有 loader/ 目录（返回：$r）"
}

# 设备侧 sha256（toybox 有 sha256sum；算不出就返回空，由调用方决定要不要紧）
sha_dev() { S "sha256sum '$1' 2>/dev/null | cut -d' ' -f1"; }
sha_local() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
    fi
}
# adb 是 Windows 程序，只认 Windows 路径；而 Git for Windows 的 bash 里 $PWD 是 /d/...
# 这种 MSYS 形式。上面的 MSYS_NO_PATHCONV 关掉了自动改写，所以推本地文件前自己转一次。
win() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s\n' "$1"; fi; }
human() { awk -v b="$1" 'BEGIN{printf "%.2f MiB", b/1048576}'; }
bytes() { S "wc -c < '$1' 2>/dev/null" | tr -d ' '; }

# 本地成品是否就位。--status / --remove 不要求它们存在。
check_local() {
    [ -f "$RAMDISK_LOCAL" ] || die "没有 $(win "$RAMDISK_LOCAL") —— 用发布页那个 zip 解压后的目录（zip 里自带），或按 README 把它放回 ramdisk/"
    [ -f "$GK3_LOCAL" ] || die "没有 $(win "$GK3_LOCAL") —— 这个文件本该随仓库一起，检查 clone 是否完整"
    [ -n "$GK3_VER" ] || die "$GK3_VER_FILE 是空的（里面应是 gk3boot 版本号，如 0.3.0）"
}

# ── 判定「这台机器是不是装了安卓的 gaokun3」──────────────────────────────
# 只判定，不退出：结果放 ANDROID_OK（1/0）与 ANDROID_WHY（不过的原因）。
# OrangeFox 的内核与 DTB 来自当前槽的 boot_x，动态分区来自安卓的 super；
# 没有安卓就没有可启动的内核，所以安装前必须过这一关，卸载不受限制。
# 调用前 ESP 必须已挂载（要数安卓条目）。
check_android() {
    local dev rel gv sysdev szsec n
    ANDROID_OK=0; ANDROID_WHY=""
    ANDROID_REL=""; ANDROID_GV=""; ANDROID_BOOT=""; ANDROID_ENTRIES=0
    dev=$(S 'getprop ro.product.device')
    [ "$dev" = gaokun3 ] || { ANDROID_WHY="ro.product.device=$dev，不是 gaokun3"; return; }
    rel=$(S 'getprop ro.build.version.release')
    [ -n "$rel" ] || { ANDROID_WHY="读不到 ro.build.version.release"; return; }
    gv=$(S 'getprop ro.vendor.gaokun3.version')
    [ -n "$gv" ] || { ANDROID_WHY="读不到 ro.vendor.gaokun3.version"; return; }
    sysdev=$(S "readlink -f /dev/block/by-name/boot$SLOT 2>/dev/null")
    [ -n "$sysdev" ] || { ANDROID_WHY="找不到当前槽的 boot$SLOT 分区"; return; }
    szsec=$(S "cat /sys/class/block/$(basename "$sysdev")/size 2>/dev/null")
    [ -n "$szsec" ] || { ANDROID_WHY="读不到 boot$SLOT 的大小"; return; }
    [ "$szsec" -gt 0 ] 2>/dev/null || { ANDROID_WHY="boot$SLOT 是空的（0 扇区）"; return; }
    n=$(S "ls $ESP_DIR/loader/entries/*-android-*.conf 2>/dev/null | wc -l" | tr -d ' ')
    [ "${n:-0}" -gt 0 ] || { ANDROID_WHY="ESP 上没有安卓启动条目（*-android-*.conf）"; return; }
    ANDROID_OK=1
    ANDROID_REL=$rel; ANDROID_GV=$gv; ANDROID_ENTRIES=$n
    ANDROID_BOOT="boot$SLOT（$sysdev）$(( szsec * 512 / 1048576 )) MiB"
}

# ── 开机第一件事：把整机状态探一遍（只读）───────────────────────────────
# 顺序是「连上 → 拿到 root → 探完 → 才给选项」，所以探测放在菜单之前。
# 结束后 ESP 是卸载状态，后面的动作为了写会自己再挂。
probe_state() {
    step "检测设备"
    say "adb：$ADB"
    say "身份 root（id -u = 0）　序列号 $SER"
    say "机型 $(S 'getprop ro.product.model')　槽 $SLOT　内核 $(S 'uname -r')"

    need_mounted ro
    ESP_TOTAL_KB=$(S "df -k $ESP_DIR | tail -1 | awk '{print \$2}'")
    ESP_USED_KB=$(S "df -k $ESP_DIR | tail -1 | awk '{print \$3}'")
    ESP_FREE_KB=$(S "df -k $ESP_DIR | tail -1 | awk '{print \$4}'")
    ENTRY_SHA=$(sha_dev "$ESP_DIR/$ENTRY_ESP")
    RAMDISK_ESP_SHA=$(sha_dev "$ESP_DIR/$RAMDISK_ESP")
    ENTRY_EFI=$(S "awk '/^efi[ \\t]/{print \$2}' $ESP_DIR/$ENTRY_ESP 2>/dev/null")
    gk3_esp_sha=$(sha_dev "$ESP_DIR/$GK3_ESP")
    ENTRY_TEXT=$(S "sed 's/^/    /' $ESP_DIR/$ENTRY_ESP 2>/dev/null")
    GK3_DIRS=$(S "for f in $ESP_DIR/EFI/gk3boot/*/gk3boot.efi; do
                   [ -f \"\$f\" ] || continue
                   d=\$(dirname \"\$f\")
                   printf '  %-26s %8s  %s\\n' \"\$(basename \"\$d\")\" \"\$(wc -c < \"\$f\" | tr -d ' ')\" \"\$(sha256sum \"\$f\" | cut -c1-16)\"
                 done; true")
    check_android
    ONESHOT=$(S "mkdir -p $EFI_DIR; mountpoint -q $EFI_DIR || mount -t efivarfs none $EFI_DIR 2>/dev/null
                 dd if=$EFI_DIR/$VAR bs=1 skip=4 2>/dev/null | tr -d '\\0'")
    umount_esp

    if [ -z "$gk3_esp_sha" ]; then
        GK3_STATE=new
    elif [ -f "$GK3_LOCAL" ] && [ "$gk3_esp_sha" = "$(sha_local "$GK3_LOCAL")" ]; then
        GK3_STATE=reuse
    else
        GK3_STATE=mismatch
    fi

    step "ESP"
    say "共 $(( ${ESP_TOTAL_KB:-0} / 1024 )) MiB　已用 $(( ${ESP_USED_KB:-0} / 1024 )) MiB　剩 $(( ${ESP_FREE_KB:-0} / 1024 )) MiB"

    step "安卓"
    if [ "$ANDROID_OK" = 1 ]; then
        say "安卓 $ANDROID_REL　系统版本 $ANDROID_GV"
        say "$ANDROID_BOOT　ESP 上的安卓条目 $ANDROID_ENTRIES 条"
    else
        say "没有检测到可用的安卓系统：$ANDROID_WHY"
        say "这种机器不能装 —— OrangeFox 的内核与 DTB 要从安卓的 boot_x 取。"
    fi

    step "OrangeFox"
    if [ -n "$ENTRY_SHA" ]; then
        say "已安装：$ENTRY_ESP"
        say "  条目指向 $ENTRY_EFI"
        if [ -n "$RAMDISK_ESP_SHA" ]; then
            say "  $RAMDISK_ESP 在（sha256 ${RAMDISK_ESP_SHA:0:16}…）"
        else
            say "  $RAMDISK_ESP 不在（条目会起不来）"
        fi
        [ -n "$ENTRY_TEXT" ] && echo "$ENTRY_TEXT"
    else
        say "未安装：ESP 上没有 $ENTRY_ESP"
    fi
    case "$GK3_STATE" in
    new)      say "gk3boot：$GK3_ESP 还没有（安装时新建）" ;;
    reuse)    say "gk3boot：$GK3_ESP 已就位，与仓库内嵌的 $GK3_VER 字节一致" ;;
    mismatch) say "gk3boot：$GK3_ESP 已存在但内容不同（安装会停下报错）" ;;
    esac

    step "ESP 上的 gk3boot 版本目录"
    if [ -n "$GK3_DIRS" ]; then echo "$GK3_DIRS"; else say "（一个都没有）"; fi

    step "下一次启动"
    if [ -n "$ONESHOT" ]; then
        say "OneShot = $ONESHOT（只有下一次）"
    else
        say "走 loader.conf 的 default"
    fi
}

# 条目的唯一生成点：生成到本地文件再推送覆盖，演练与实写走同一段逻辑。
# 字段顺序与 gk3boot 自己写的条目一致（title/version/sort-key/efi/options），
# options 只有 gk3.dispatch=1 与 gk3.initrd=，不含任何 androidboot.*。
make_entry() {   # $1 = 输出文件；$2 = efi 路径（带前导斜杠）
    {
        printf 'title      OrangeFox (gaokun3)\n'
        printf 'version    gk3boot-%s\n' "$GK3_VER"
        printf 'sort-key   0gk3fox\n'
        printf 'efi        %s\n' "$2"
        printf 'options    gk3.dispatch=1 gk3.initrd=%s\n' "$RAMDISK_ESP"
    } > "$1"
}

# ── 先探状态，再给选项 ────────────────────────────────────────────────────
# 不管走哪条路径，进来先把整机状态探一遍：连上 adb、拿到 root、ESP 上有什么、
# 安卓在不在、gk3boot 是哪种状态。探完才允许选动作。
probe_state

if [ "$ACTION" = --status ]; then
    exit 0
fi

if [ $# -eq 0 ]; then
    echo
    echo "=== OrangeFox for gaokun3 ==="
    echo
    if [ "$ANDROID_OK" != 1 ]; then
        echo "  1) 安装（不可用：没有检测到安卓系统）"
    elif [ -n "$ENTRY_SHA" ]; then
        echo "  1) 重新安装"
    else
        echo "  1) 安装"
    fi
    echo "  2) 卸载"
    echo "  q) 退出"
    echo
    printf '选择 [1]：'
    ans=""
    read -r ans || exit 0
    ans=${ans%$'\r'}
    case "${ans:-1}" in
    1) ACTION=--install ;;
    2) ACTION=--remove ;;
    q|Q) echo "什么都没写，退出。"; exit 0 ;;
    *) echo "✗ 没有这个选项：$ans" >&2; exit 2 ;;
    esac
fi
ACTION=${ACTION:---install}
# ── --boot / --unboot ─────────────────────────────────────────────────────
if [ "$ACTION" = --boot ] || [ "$ACTION" = --unboot ]; then
    if [ "$DRY_RUN" = 1 ]; then
        step "演练"
        if [ "$ACTION" = --boot ]; then
            say "会把 LoaderEntryOneShot 设成 $ENTRY_ID.conf（只有下一次启动走它）"
        else
            say "会清掉 LoaderEntryOneShot"
        fi
        say "（演练模式：没有写 EFI 变量，也没有动 ESP）"
        exit 0
    fi
    S "mkdir -p $EFI_DIR; mountpoint -q $EFI_DIR || mount -t efivarfs none $EFI_DIR" >/dev/null 2>&1
    Sex "test -d $EFI_DIR" || die "挂不上 efivarfs"

    if [ "$ACTION" = --unboot ]; then
        S "chattr -i $EFI_DIR/$VAR 2>/dev/null; rm -f $EFI_DIR/$VAR" >/dev/null 2>&1
        Sex "test -f $EFI_DIR/$VAR" && die "没清掉" || echo "✓ 已撤销 —— 下一次启动走 loader.conf 的 default"
        exit 0
    fi

    # 条目必须已存在，且它要加载的文件也要在：OneShot 指向不存在的条目时 systemd-boot 会
    # 静默回落成 default，表现成「设了没生效」，比直接报错难查得多。
    entry="$ENTRY_ID.conf"
    need_mounted ro
    Sex "test -f '$ESP_DIR/$ENTRY_ESP'" || die "ESP 上没有 $ENTRY_ESP —— 先跑一次 bash deploy.sh --install"
    Sex "test -f '$ESP_DIR/$RAMDISK_ESP'" || die "$RAMDISK_ESP 不在了 —— 条目会起不来，先重新安装"
    ef=$(S "awk '/^efi[ \\t]/{print \$2}' $ESP_DIR/$ENTRY_ESP")
    [ -n "$ef" ] || die "条目里没有 efi 行"
    Sex "test -f '$ESP_DIR$ef'" || die "条目指向的 $ef 不存在 —— 先重新安装"
    umount_esp

    # 格式 = 4 字节属性（NV|BS|RT = 0x07，小端）+ 条目名的 UTF-16LE + 双字节 NUL。
    # 覆盖已存在的变量前要 chattr -i，否则 write 直接 EPERM。
    S "chattr -i $EFI_DIR/$VAR 2>/dev/null
       printf '\\x07\\x00\\x00\\x00' > $TMP_DIR/.oneshot.bin
       printf '%s' '$entry' | iconv -f UTF-8 -t UTF-16LE >> $TMP_DIR/.oneshot.bin 2>/dev/null \
         || printf '%s' '$entry' | toybox iconv -f UTF-8 -t UTF-16LE >> $TMP_DIR/.oneshot.bin
       printf '\\x00\\x00' >> $TMP_DIR/.oneshot.bin
       cat $TMP_DIR/.oneshot.bin > $EFI_DIR/$VAR
       rm -f $TMP_DIR/.oneshot.bin" >/dev/null 2>&1
    got=$(S "dd if=$EFI_DIR/$VAR bs=1 skip=4 2>/dev/null | tr -d '\\0'")
    [ "$got" = "$entry" ] || die "回读是 '$got'，期望 '$entry' —— 没写对，别重启"
    echo "✓ 下一次启动 = $entry（回读一致），之后自动回到 default"
    echo "  重启请自行确认现场有人能按电源键。"
    exit 0
fi

# ── --remove ──────────────────────────────────────────────────────────────
if [ "$ACTION" = --remove ]; then
    step "将要做的事"
    say "删 $ENTRY_ESP"
    say "删 fox/ramdisk.img（存在才删）"
    say "顺手清理旧版留下的 fox/gk3boot.efi 与 gaokun3-fox-*"
    say "不删 EFI/gk3boot/ 里的引导器本体 —— 那是系统的东西，没人引用时由系统自己回收"
    say "不改 loader.conf、不动 Android 条目"
    if [ "$ASSUME_YES" = 0 ] && [ "$DRY_RUN" = 0 ]; then
        printf '\n继续？[y/N] '
        ans=""; read -r ans || ans=""
        ans=${ans%$'\r'}
        case "$ans" in y|Y|yes|YES) ;; *) echo "已取消，什么都没写"; exit 1 ;; esac
    fi

    if [ "$DRY_RUN" = 1 ]; then
        step "演练"
        say "（演练模式：没有写 ESP）"
        exit 0
    fi
    need_mounted rw
    step "删除"
    S "for f in $ESP_DIR/$ENTRY_ESP $ESP_DIR/$RAMDISK_ESP $ESP_DIR/$LEGACY_GK3_ESP; do
         [ -f \$f ] && { rm -f \$f; echo \"  删 \$f\"; }
       done
       for f in $ESP_DIR/loader/entries/${LEGACY_ENTRY_PREFIX}-*.conf $ESP_DIR/*/android/slot*/$LEGACY_IMG; do
         [ -f \$f ] && { rm -f \$f; echo \"  删（旧版）\$f\"; }
       done
       rmdir $ESP_DIR/fox 2>/dev/null && echo \"  删空目录 $ESP_DIR/fox\"
       sync; true"
    step "复核"
    S "n=0; [ -f $ESP_DIR/$ENTRY_ESP ] && n=1; echo \"  条目还在吗：\$n（0 = 已删）\"
       df -k $ESP_DIR | tail -1 | awk '{printf \"  剩 %d MiB\\n\", \$4/1024}'"
    # 条目已经删了，但 OneShot 可能还指着它：那样下次开机 systemd-boot 会静默回落到 default，
    # 变量一直挂着没人清。这里顺手处理掉。
    S "mkdir -p $EFI_DIR; mountpoint -q $EFI_DIR || mount -t efivarfs none $EFI_DIR 2>/dev/null
       cur=\$(dd if=$EFI_DIR/$VAR bs=1 skip=4 2>/dev/null | tr -d '\\0')
       if [ \"\$cur\" = \"$ENTRY_ID.conf\" ]; then
         chattr -i $EFI_DIR/$VAR 2>/dev/null
         rm -f $EFI_DIR/$VAR
         echo \"  已清掉指向本仓库条目的 LoaderEntryOneShot\"
       fi"
    echo "✓ 已卸载（loader.conf、Android 条目、EFI/gk3boot/ 里的引导器都没动）"
    exit 0
fi

# ── --install ─────────────────────────────────────────────────────────────
# 没有安卓就不装：证书链、内核、DTB 全在安卓那边。
[ "$ANDROID_OK" = 1 ] \
    || die "这台机器没有可用的安卓系统（$ANDROID_WHY），不装。OrangeFox 的内核与 DTB 要从安卓的 boot_x 取。"
check_local
size=$(wc -c < "$RAMDISK_LOCAL" | tr -d ' \n')
want=$(sha_local "$RAMDISK_LOCAL")
[ -n "$want" ] || die "本机没有 sha256sum/shasum，算不出校验值（Git for Windows 自带）"

step "校验仓库里的成品"
if [ -f "$RAMDISK_SHA_LOCAL" ]; then
    side=$(awk 'NR==1{print $1}' "$RAMDISK_SHA_LOCAL")
    [ "$side" = "$want" ] || die "ramdisk 的 sha256 与伴随文件不符：期望 $side，实际 $want —— 文件损坏或没下全"
    say "ramdisk  sha256 $want（与伴随文件一致）"
else
    say "ramdisk  sha256 $want（没有伴随文件，跳过比对）"
fi
say "ramdisk  $(human "$size")（$size 字节）"
gk3_want=$(sha_local "$GK3_LOCAL")
say "gk3boot  $GK3_VER  $(wc -c < "$GK3_LOCAL" | tr -d ' \n') 字节  sha256 $gk3_want"

need_mounted ro
free_kb=$(S "df -k $ESP_DIR | tail -1 | awk '{print \$4}'")
already=$(sha_dev "$ESP_DIR/$RAMDISK_ESP")
gk3_esp_sha=$(sha_dev "$ESP_DIR/$GK3_ESP")
entry_now=$(sha_dev "$ESP_DIR/$ENTRY_ESP")

# 只有一条落点，三种状态：
#   new     不存在 → 新建目录写入
#   reuse   字节一致 → 跳过
#   other   存在但不一致 → 报错退出，什么都不写（不覆盖、也没有第二落点）
if [ -z "$gk3_esp_sha" ]; then
    GK3_MODE=new
elif [ "$gk3_esp_sha" = "$gk3_want" ]; then
    GK3_MODE=reuse
else
    step "ESP 上的 gk3boot 与仓库这份不一致"
    say "ESP ： $GK3_ESP"
    say "       $(bytes "$ESP_DIR/$GK3_ESP") 字节  sha256 $gk3_esp_sha"
    say "仓库： gk3boot $GK3_VER"
    say "       $(wc -c < "$GK3_LOCAL" | tr -d ' \n') 字节  sha256 $gk3_want"
    echo
    say "本仓库只有这一条落点，也不会覆盖别人的文件，所以先停下。"
    say "要装的话先把 ESP 上那份移走或换成配套的 $GK3_VER，再重跑；"
    say "如果那份其实是别的东西放的，先搞清楚它是谁放的。"
    die "什么都没写"
fi
make_entry "$REPO/.entry-preview.conf" "/$GK3_ESP"
entry_sha=$(sha_local "$REPO/.entry-preview.conf")

step "将要做的事"
if [ "$already" = "$want" ]; then
    say "1. $RAMDISK_ESP 已是最新（sha256 一致），跳过写入"
else
    say "1. 写 $RAMDISK_ESP（$(human "$size")）"
fi
case "$GK3_MODE" in
new)   say "2. 新建 EFI/gk3boot/$GK3_VER/ 并写入 gk3boot.efi（Android 用的那份不动，条目仍指它）" ;;
reuse) say "2. EFI/gk3boot/$GK3_VER/gk3boot.efi 已就位且字节一致，跳过" ;;
esac
if [ "$entry_now" = "$entry_sha" ]; then
    say "3. $ENTRY_ESP 已是同样的内容（sha256 一致），跳过"
else
    say "3. 写 $ENTRY_ESP（$(wc -c < "$REPO/.entry-preview.conf" | tr -d ' \n') 字节）"
fi
say "4. 不改 loader.conf 的 default —— 平时开机仍然进 Android"
say "5. Android 条目（gk3boot-android-*.conf）与它正在用的 gk3boot 一个字节都不动"

# 余量 = ramdisk（若需重写）+ gk3boot（若需新建）+ 条目。ESP 只有 303104 KiB 且与系统共享，
# 写一半比拒绝写更糟。
need_kb=64
if [ "$already" != "$want" ]; then
    if [ -n "$already" ]; then
        # 换已有文件：先写 .new 再改名，峰值需要能同时装下新旧两份
        need_kb=$(( (2 * size + 1023) / 1024 + 64 ))
    else
        need_kb=$(( (size + 1023) / 1024 + 64 ))
    fi
fi
[ "$GK3_MODE" = new ] && need_kb=$(( need_kb + 160 ))
step "ESP 空间"
say "需要 ${need_kb} KiB，剩余 ${free_kb:-0} KiB"
[ "${free_kb:-0}" -ge "$need_kb" ] || die "ESP 空间不够：需要 ${need_kb} KiB，只剩 ${free_kb} KiB"

step "将要写入的条目"
say "sha256 $entry_sha"
sed 's/^/  /' "$REPO/.entry-preview.conf"

if [ "$ASSUME_YES" = 0 ]; then
    printf '\n继续？这是对设备 ESP 的持久改动。[y/N] '
    ans=""
    read -r ans 2>/dev/null || ans=""
    ans=${ans%$'\r'}
    case "$ans" in y|Y|yes|YES) ;; *) echo "已取消，什么都没写"; rm -f "$REPO/.entry-preview.conf"; exit 1 ;; esac
fi

do_write() { [ "$DRY_RUN" = 1 ] && return 1; return 0; }

if do_write; then
    Sex "mkdir -p $TMP_DIR" || die "建不出 $TMP_DIR"

    # ── ramdisk ──
    if [ "$already" = "$want" ]; then
        step "ramdisk"
        say "已是最新，跳过"
    else
        step "ramdisk"
        # 先推到 /data 再写 ESP：ESP 是 FAT，直接 push 期间设备若重启会留下半个文件；
        # /data 上留残片无害，复核过再往 ESP 拷。
        push_to "$RAMDISK_LOCAL" "$TMP_DIR/ramdisk.img"
        dev_got=$(sha_dev "$TMP_DIR/ramdisk.img")
        [ -n "$dev_got" ] || die "设备上算不出 sha256，无法复核传输"
        [ "$dev_got" = "$want" ] || die "推到设备后 sha256 变了（$dev_got）—— 传输有问题，别继续"
        say "设备侧 sha256 一致"
        need_mounted rw
        Sex "mkdir -p $ESP_DIR/fox" || die "建不出 $ESP_DIR/fox"
        install_file "$TMP_DIR/ramdisk.img" "$ESP_DIR/$RAMDISK_ESP" "$want" "$RAMDISK_ESP"
        say "已写入（先写 .new 再换名），回读 sha256 一致"
    fi

    # ── gk3boot ──
    if [ "$GK3_MODE" = reuse ]; then
        step "gk3boot"
        say "已就位且字节一致，跳过"
    else
        step "gk3boot"
        need_mounted rw
        push_to "$GK3_LOCAL" "$TMP_DIR/gk3boot.efi"
        got=$(sha_dev "$TMP_DIR/gk3boot.efi")
        [ "$got" = "$gk3_want" ] || die "gk3boot.efi 推到设备后 sha256 变了（$got）"
        Sex "mkdir -p '$ESP_DIR/EFI/gk3boot/$GK3_VER'" || die "建不出 EFI/gk3boot/$GK3_VER"
        install_file "$TMP_DIR/gk3boot.efi" "$ESP_DIR/$GK3_ESP" "$gk3_want" "EFI/gk3boot/$GK3_VER/gk3boot.efi"
        say "已写入（先写 .new 再换名），回读 sha256 一致"
    fi

    # ── 条目 ──
    step "条目"
    if [ "$entry_now" = "$entry_sha" ]; then
        say "内容没变（sha256 一致），跳过"
    else
        push_to "$REPO/.entry-preview.conf" "$TMP_DIR/new.conf"
        need_mounted rw
        install_file "$TMP_DIR/new.conf" "$ESP_DIR/$ENTRY_ESP" "$entry_sha" "$ENTRY_ESP"
        say "已写入（先写 .new 再换名），回读 sha256 一致"
    fi

    step "ESP 上现在的状态"
    S "sed 's/^/  /' $ESP_DIR/$ENTRY_ESP
       for f in $ESP_DIR/$RAMDISK_ESP $ESP_DIR/$GK3_ESP; do
         [ -f \$f ] && ls -l \$f | awk '{printf \"  %s  %s 字节\\n\", \$NF, \$5}'
       done; true"
    say "ESP 剩余 $(S "df -k $ESP_DIR | tail -1 | awk '{print \$4}'") KiB"
    umount_efivars
    S "rm -rf $TMP_DIR" >/dev/null 2>&1
fi

rm -f "$REPO/.entry-preview.conf"

echo
if do_write; then
    echo "✓ 装好了。loader.conf 没动 —— 平时开机仍然进 Android。"
else
    echo "✓ 演练完成，什么都没写。上面就是要写入的条目。"
fi
echo "  马上进 OrangeFox：bash deploy.sh --boot   然后自己重启（确认现场有人能按电源键）"
echo "  不想留了：        bash deploy.sh --remove"
