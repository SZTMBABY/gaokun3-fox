#!/usr/bin/env bash
#
# 把 OrangeFox ramdisk 铺到华为 MateBook E Go（gaokun3）的 ESP，并写一个由 gk3boot 加载的
# systemd-boot 条目。铺完不会重启，也不改 loader.conf 的 default。
#
#   bash deploy.sh              菜单：安装 / 卸载 / 看现状
#   bash deploy.sh --install    安装（先列清单并等确认；--yes 跳过）
#   bash deploy.sh --remove     卸载
#   bash deploy.sh --status     只读：装了什么、剩多少空间、下一次启动走哪
#   bash deploy.sh --boot       把【下一次】启动设为 OrangeFox（写 EFI 变量，不重启）
#   bash deploy.sh --unboot     撤销上一次 --boot
#   bash deploy.sh --dry-run    演练：全部走一遍但不写 ESP
#   bash deploy.sh --overwrite-gk3boot / --keep-gk3boot
#                               遇到 ESP 上的 gk3boot 与仓库这份不一致时，预先表态（见下）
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
#   安装位置与 2026-12-06 手工部署的方式一致：放进 EFI/gk3boot/<版本>/，只让本仓库的条目指它，
#   Android 条目与 Android 正在用的那份 gk3boot 一个字节都不动。
#
# ★ ESP 上那一份与仓库这份不一致时（版本不同、或同版本但字节不同），不自己选路：
#   停下来给两个选项（覆盖 / 另放一份），交互输入或 --overwrite-gk3boot / --keep-gk3boot 表态。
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
GK3_OWN_ESP=fox/gk3boot.efi
ENTRY_ESP=loader/entries/gk3boot-fox.conf
ENTRY_ID=gk3boot-fox

# 旧版（2026-11-30 那版）铺过的东西
LEGACY_ENTRY_PREFIX=gaokun3-fox
LEGACY_IMG=orangefox-gaokun3.ramdisk.img

ESP_DIR=/mnt/gaokun3_fox                 # 设备上的临时挂载点
TMP_DIR=/data/local/tmp/gaokun3-fox
EFI_DIR=$TMP_DIR/efivars
GUID=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f   # systemd-boot 的厂商 GUID
VAR=LoaderEntryOneShot-$GUID

ACTION=""
ASSUME_YES=0
DRY_RUN=0
GK3_DECISION=""
GK3_VER=""
GK3_PICK=""
for a in "$@"; do
    case "$a" in
    --install|--deploy) ACTION=--install ;;
    --status|--remove|--boot|--unboot) ACTION=$a ;;
    --overwrite-gk3boot) GK3_DECISION=overwrite ;;
    --keep-gk3boot) GK3_DECISION=keep ;;
    --yes|-y) ASSUME_YES=1 ;;
    --dry-run) DRY_RUN=1 ASSUME_YES=1 ;;
    -h|--help) sed -n '3,/^set -uo pipefail/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \?//'; exit 0 ;;
    *) echo "✗ 不认识的参数：$a（--help 看用法）" >&2; exit 2 ;;
    esac
done
[ -f "$GK3_VER_FILE" ] && GK3_VER=$(tr -d ' \r\n' < "$GK3_VER_FILE")
GK3_ESP=EFI/gk3boot/$GK3_VER/gk3boot.efi

say()  { echo "  $*"; }
step() { echo; echo "── $* ──"; }
die()  { echo "✗ $*" >&2; exit 1; }

# ── 找 adb ────────────────────────────────────────────────────────────────
# 不假设 adb 在 PATH 里：Windows 上 platform-tools 通常没加 PATH，而双击运行时
# 的环境变量跟交互式终端也不一样。顺序：PATH → ANDROID_SDK_ROOT/HOME → 常见位置。
find_adb() {
    command -v adb >/dev/null 2>&1 && { command -v adb; return 0; }
    local root cand
    for root in "${ANDROID_SDK_ROOT:-}" "${ANDROID_HOME:-}" \
                "${LOCALAPPDATA:-}/Android/Sdk" \
                "$HOME/AppData/Local/Android/Sdk" \
                "$HOME/Library/Android/sdk" \
                "$HOME/Android/Sdk"; do
        [ -n "$root" ] || continue
        for cand in "$root/platform-tools/adb.exe" "$root/platform-tools/adb"; do
            [ -x "$cand" ] && { echo "$cand"; return 0; }
        done
    done
    return 1
}
ADB=$(find_adb) || die "找不到 adb。装了 Android SDK platform-tools 的话，把它加进 PATH，或设 ANDROID_SDK_ROOT。"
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
[ -n "$SER" ] || die "adb 里看不到 gaokun3（先连 USB，并在设备上允许 USB 调试）"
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

# ── 前置检查 ──────────────────────────────────────────────────────────────
[ "$(S 'echo ok')" = ok ] || die "adb 连不上 $SER（adb devices 看看）"
[ "$(S 'id -u')" = 0 ] || die "需要 root。本机 adb shell 默认就是 root；如果降成 shell 用户了，先在设备上授权 su。"
SLOT=$(S 'getprop ro.boot.slot_suffix')
case "$SLOT" in _a|_b) ;; *) die "读不到 ro.boot.slot_suffix（拿到 '$SLOT'）" ;; esac
ROM_VER=$(S 'getprop ro.vendor.gaokun3.version')
[ -n "$ROM_VER" ] || ROM_VER="读不到"

ESP_DEV=/dev/block/by-name/EFI_system_partition
[ "$(S "test -b $ESP_DEV && echo yes")" = yes ] \
    || die "找不到 $ESP_DEV（本机 ESP 的 PARTLABEL 叫 EFI_system_partition，不叫 esp）"

mount_esp() {   # $1 = ro|rw；成功回 OK
    S "mkdir -p $ESP_DIR
       mountpoint -q $ESP_DIR && umount $ESP_DIR
       mount -t vfat -o ${1:-ro} $ESP_DEV $ESP_DIR || { echo NOMOUNT; exit 1; }
       ls $ESP_DIR/loader/entries/*.conf >/dev/null 2>&1 || { umount $ESP_DIR 2>/dev/null; echo NOENTRIES; exit 1; }
       echo OK"
}
umount_esp() { S "mountpoint -q $ESP_DIR && umount $ESP_DIR; rmdir $ESP_DIR 2>/dev/null" >/dev/null 2>&1; }
trap umount_esp EXIT
need_mounted() {   # $1 = ro|rw
    local r; r=$(mount_esp "${1:-ro}")
    [ "$r" = OK ] || die "挂不上 ESP，或它上面没有 loader/entries/*.conf（返回：$r）"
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
    [ -f "$RAMDISK_LOCAL" ] || die "没有 $RAMDISK_LOCAL —— 按 README「先取成品」一节从 Releases 取回来放进 ramdisk/"
    [ -f "$GK3_LOCAL" ] || die "没有 $GK3_LOCAL —— 这个文件本该随仓库一起，检查 clone 是否完整"
    [ -n "$GK3_VER" ] || die "$GK3_VER_FILE 是空的（里面应是 gk3boot 版本号，如 0.3.0）"
}

# ── 条目的唯一生成点 ──────────────────────────────────────────────────────
# 生成到本地文件，再推送覆盖 —— 演练与实写走同一段逻辑，演练因此也能验出写错。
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

# ── 交互菜单（不带任何参数启动时）─────────────────────────────────────────
if [ $# -eq 0 ]; then
    echo
    echo "=== OrangeFox for gaokun3 ==="
    echo
    echo "  1) 安装 / 重新安装"
    echo "  2) 卸载"
    echo "  3) 只看现状（不写任何东西）"
    echo "  q) 退出"
    echo
    printf '选择 [1]：'
    ans=""
    read -r ans || exit 0
    ans=${ans%$'\r'}
    case "${ans:-1}" in
    1) ACTION=--install ;;
    2) ACTION=--remove ;;
    3) ACTION=--status ;;
    q|Q) echo "什么都没写，退出。"; exit 0 ;;
    *) echo "✗ 没有这个选项：$ans" >&2; exit 2 ;;
    esac
fi
ACTION=${ACTION:---install}

# ── gk3boot 的落点与「不一致时怎么办」─────────────────────────────────────
# 目标路径固定 EFI/gk3boot/<仓库里的版本>/gk3boot.efi —— 与 2026-12-06 手工部署一致，
# 也是 gk3boot 自己生态里的位置。Android 正在用的那份（可能是别的版本目录）永不触碰。
# 判定 ESP 上这一份的状态：new（不存在）/ reuse（字节一致）/ mismatch（存在但不同）。
# 只回显判定结果；调用方若要在提示里用 sha256，自己先取一次放到 gk3_esp_sha
# （函数里的赋值进不了父 shell —— 它总是被 $(...) 包着调用）。
gk3_state() {
    local cur
    cur=$(sha_dev "$ESP_DIR/$GK3_ESP")
    if [ -z "$cur" ]; then echo new
    elif [ "$(sha_local "$GK3_LOCAL")" = "$cur" ]; then echo reuse
    else echo mismatch
    fi
}

# 不一致时把两个选项摆出来，结果放进 GK3_PICK（overwrite / keep）。
# 不用 $(...) 包它：那会把 read 与 die 关进子 shell，取消就变成静默继续了。
ask_gk3() {
    local esp_bytes
    esp_bytes=$(bytes "$ESP_DIR/$GK3_ESP")
    step "ESP 上的 gk3boot 与仓库这份不一致"
    say "ESP ： $GK3_ESP"
    say "       ${esp_bytes:-?} 字节  sha256 $gk3_esp_sha"
    say "仓库： gk3boot $GK3_VER"
    say "       $(wc -c < "$GK3_LOCAL" | tr -d ' \n') 字节  sha256 $(sha_local "$GK3_LOCAL")"
    echo
    echo "  1) 覆盖 —— 用仓库这份替换 ESP 上的，旧的备份为 gk3boot.efi.bak-$(printf '%s' "$gk3_esp_sha" | cut -c1-8)"
    echo "     注意：覆盖只支持最新的 1.0 版安卓（本机 ro.vendor.gaokun3.version=$ROM_VER）；"
    echo "           更早的系统请选第 2 项。"
    echo "  2) 不动它 —— 另放一份 fox/gk3boot.efi，只有 OrangeFox 用它"
    echo "  3) 取消"
    echo
    if [ -n "$GK3_DECISION" ]; then
        GK3_PICK=$GK3_DECISION
        say "按参数表态：$GK3_PICK"
        return 0
    fi
    if [ ! -t 0 ]; then
        die "遇到不一致但当前不是交互终端。请加 --overwrite-gk3boot 或 --keep-gk3boot 明确表态。"
    fi
    printf '选择 [2]：'
    local ans; ans=""
    read -r ans || ans=""
    ans=${ans%$'\r'}
    case "${ans:-2}" in
    1) GK3_PICK=overwrite ;;
    2) GK3_PICK=keep ;;
    3|q|Q) die "已取消，什么都没写" ;;
    *) die "没有这个选项：$ans" ;;
    esac
}

# ── --status ──────────────────────────────────────────────────────────────
if [ "$ACTION" = --status ]; then
    step "设备"
    say "序列号 $SER　槽 $SLOT　内核 $(S 'uname -r')"
    say "系统版本 ro.vendor.gaokun3.version=$ROM_VER"
    need_mounted ro
    step "ESP 空间"
    S "df -k $ESP_DIR | tail -1 | awk '{printf \"  共 %d MiB，已用 %d MiB，剩 %d MiB（%s）\\n\", \$2/1024, \$3/1024, \$4/1024, \$5}'"
    step "条目"
    if Sex "test -f '$ESP_DIR/$ENTRY_ESP'"; then
        say "$ENTRY_ESP（$(bytes "$ESP_DIR/$ENTRY_ESP") 字节，sha256 $(sha_dev "$ESP_DIR/$ENTRY_ESP")）"
        S "sed 's/^/    /' $ESP_DIR/$ENTRY_ESP"
        cur_efi=$(S "awk '/^efi[ \\t]/{print \$2}' $ESP_DIR/$ENTRY_ESP")
        if [ -n "$cur_efi" ]; then
            say "gk3boot：$cur_efi"
            if [ -f "$GK3_LOCAL" ] && [ -n "$GK3_VER" ]; then
                if [ "$(sha_dev "$ESP_DIR$cur_efi")" = "$(sha_local "$GK3_LOCAL")" ]; then
                    say "  与仓库内嵌的 $GK3_VER 字节一致"
                else
                    say "  与仓库内嵌的 $GK3_VER 不一致"
                fi
            fi
        fi
    else
        say "没有 $ENTRY_ESP —— 还没装过，或已经被卸载"
    fi
    step "本仓库铺的文件"
    for p in "$RAMDISK_ESP" "$GK3_OWN_ESP"; do
        if Sex "test -f '$ESP_DIR/$p'"; then
            say "$p  $(bytes "$ESP_DIR/$p") 字节  sha256 $(sha_dev "$ESP_DIR/$p")"
        else
            say "$p  不存在"
        fi
    done
    step "ESP 上的 gk3boot 版本目录"
    S "for f in $ESP_DIR/EFI/gk3boot/*/gk3boot.efi; do
         [ -f \"\$f\" ] || continue
         d=\$(dirname \"\$f\"); v=\$(basename \"\$d\")
         printf '  %-28s %8s  %s\\n' \"\$v\" \"\$(wc -c < \"\$f\" | tr -d ' ')\" \"\$(sha256sum \"\$f\" | cut -c1-16)\"
       done; true"
    if Sex "test -f '$ESP_DIR/$GK3_ESP'"; then
        case "$(gk3_state)" in
        reuse) say "本仓库要用的 $GK3_VER：已就位，字节一致（无需写入）" ;;
        mismatch) say "本仓库要用的 $GK3_VER：已存在但字节不同（安装时会问覆盖还是另放）" ;;
        esac
    else
        say "本仓库要用的 $GK3_VER：还没有（安装时按手工部署的方式新建）"
    fi
    S "ls $ESP_DIR/EFI/gk3boot/*/gk3boot.efi.bak-* 2>/dev/null | sed 's|.*/|  旧版备份：|'; true"
    step "Android 正在用的那份"
    S "for f in $ESP_DIR/loader/entries/gk3boot-android-*.conf; do
         [ -f \"\$f\" ] || continue
         printf '  %s → %s\\n' \"\$(basename \"\$f\")\" \"\$(awk '/^efi[ \\t]/{print \$2}' \"\$f\")\"
       done; true"
    step "旧版残留"
    old=$(S "ls $ESP_DIR/loader/entries/${LEGACY_ENTRY_PREFIX}-*.conf 2>/dev/null | sed 's|.*/|  |'; ls $ESP_DIR/*/android/slot*/$LEGACY_IMG 2>/dev/null | sed 's|.*/|  |'; true")
    [ -n "$old" ] && echo "$old" || say "（无）"
    step "下一次启动"
    S "mkdir -p $EFI_DIR; mountpoint -q $EFI_DIR || mount -t efivarfs none $EFI_DIR 2>/dev/null
       if [ -f $EFI_DIR/$VAR ]; then
         printf '  OneShot = '; dd if=$EFI_DIR/$VAR bs=1 skip=4 2>/dev/null | tr -d '\\0'; echo
       else
         echo '  OneShot 未设置（下一次启动走 loader.conf 的 default）'
       fi"
    exit 0
fi

# ── --boot / --unboot ─────────────────────────────────────────────────────
if [ "$ACTION" = --boot ] || [ "$ACTION" = --unboot ]; then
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
    say "删 loader/entries/$ENTRY_ESP"
    say "删 fox/ramdisk.img、fox/gk3boot.efi（存在才删）"
    say "若 EFI/gk3boot/*/ 下有本脚本留下的 .bak 备份，还原成 gk3boot.efi"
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
    S "for f in $ESP_DIR/$ENTRY_ESP $ESP_DIR/$RAMDISK_ESP $ESP_DIR/$GK3_OWN_ESP; do
         [ -f \$f ] && { rm -f \$f; echo \"  删 \$f\"; }
       done
       for f in $ESP_DIR/loader/entries/${LEGACY_ENTRY_PREFIX}-*.conf $ESP_DIR/*/android/slot*/$LEGACY_IMG; do
         [ -f \$f ] && { rm -f \$f; echo \"  删（旧版）\$f\"; }
       done
       for b in $ESP_DIR/EFI/gk3boot/*/gk3boot.efi.bak-*; do
         [ -f \"\$b\" ] || continue
         d=\$(dirname \"\$b\")
         cp -f \"\$b\" \"\$d/gk3boot.efi\" && rm -f \"\$b\" && echo \"  还原 \$(dirname \"\$b\" | sed 's|.*/||')/gk3boot.efi（来自备份）\"
       done
       rmdir $ESP_DIR/fox 2>/dev/null && echo \"  删空目录 $ESP_DIR/fox\"
       sync; true"
    step "复核"
    S "n=0; [ -f $ESP_DIR/$ENTRY_ESP ] && n=1; echo \"  条目还在吗：\$n（0 = 已删）\"
       df -k $ESP_DIR | tail -1 | awk '{printf \"  剩 %d MiB\\n\", \$4/1024}'"
    echo "✓ 已卸载（loader.conf、Android 条目、EFI/gk3boot/ 里的引导器都没动）"
    exit 0
fi

# ── --install ─────────────────────────────────────────────────────────────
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

step "设备"
say "序列号 $SER　槽 $SLOT　内核 $(S 'uname -r')"
say "系统版本 ro.vendor.gaokun3.version=$ROM_VER"

need_mounted ro
free_kb=$(S "df -k $ESP_DIR | tail -1 | awk '{print \$4}'")
already=$(sha_dev "$ESP_DIR/$RAMDISK_ESP")

# 决定 gk3boot 怎么落：
#   new      ESP 上没有这一版 → 新建目录写入（= 手工部署的做法，不问）
#   reuse    已有且字节一致   → 直接用，不写
#   mismatch 已有但不一样     → 问：覆盖（备份旧文件）/ 另放一份 fox/gk3boot.efi
gk3_esp_sha=$(sha_dev "$ESP_DIR/$GK3_ESP")
GK3_MODE=$(gk3_state)
if [ "$GK3_MODE" = mismatch ]; then
    ask_gk3
    if [ "$GK3_PICK" = overwrite ]; then GK3_MODE=overwrite; else GK3_MODE=own; fi
fi
case "$GK3_MODE" in
own) EFI_PATH="/$GK3_OWN_ESP" ;;
*)   EFI_PATH="/$GK3_ESP" ;;
esac
make_entry "$REPO/.entry-preview.conf" "$EFI_PATH"
entry_sha=$(sha_local "$REPO/.entry-preview.conf")

step "将要做的事"
if [ "$already" = "$want" ]; then
    say "1. $RAMDISK_ESP 已是最新（sha256 一致），跳过写入"
else
    say "1. 写 $RAMDISK_ESP（$(human "$size")）"
fi
case "$GK3_MODE" in
new)       say "2. 新建 EFI/gk3boot/$GK3_VER/ 并写入 gk3boot.efi（Android 用的那份不动，条目仍指它）" ;;
reuse)     say "2. EFI/gk3boot/$GK3_VER/gk3boot.efi 已就位且字节一致，跳过" ;;
overwrite) say "2. 覆盖 EFI/gk3boot/$GK3_VER/gk3boot.efi（旧文件备份为 .bak-$(printf '%s' "$gk3_esp_sha" | cut -c1-8)）" ;;
own)       say "2. 另放一份 $GK3_OWN_ESP（EFI/gk3boot/ 里那份不动）" ;;
esac
say "3. 写 $ENTRY_ESP（$(wc -c < "$REPO/.entry-preview.conf" | tr -d ' \n') 字节）"
say "4. 不改 loader.conf 的 default —— 平时开机仍然进 Android"
say "5. Android 条目（gk3boot-android-*.conf）与它正在用的 gk3boot 一个字节都不动"

# 余量 = ramdisk（若需重写）+ gk3boot（若需写）+ 条目。ESP 只有 303104 KiB 且与系统共享，写一半比拒绝写更糟。
need_kb=64
[ "$already" = "$want" ] || need_kb=$(( (size + 1023) / 1024 + 64 ))
case "$GK3_MODE" in new|overwrite|own) need_kb=$(( need_kb + 160 )) ;; esac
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
        Sex "cp $TMP_DIR/ramdisk.img '$ESP_DIR/$RAMDISK_ESP'" || die "写 ESP 失败（空间？）"
        S "sync"
        got=$(sha_dev "$ESP_DIR/$RAMDISK_ESP")
        [ "$got" = "$want" ] || die "写进 ESP 后 sha256 是 $got，期望 $want —— 没写对"
        say "已写入，回读 sha256 一致"
    fi

    # ── gk3boot ──
    case "$GK3_MODE" in
    reuse)
        step "gk3boot"
        say "已就位且字节一致，跳过"
        ;;
    new|overwrite|own)
        step "gk3boot"
        need_mounted rw
        if [ "$GK3_MODE" = overwrite ]; then
            bak="$ESP_DIR/EFI/gk3boot/$GK3_VER/gk3boot.efi.bak-$(printf '%s' "$gk3_esp_sha" | cut -c1-8)"
            Sex "cp -f '$ESP_DIR/$GK3_ESP' '$bak'" || die "备份旧 gk3boot 失败（$bak）"
            say "旧的已备份：$(basename "$bak")"
        fi
        push_to "$GK3_LOCAL" "$TMP_DIR/gk3boot.efi"
        got=$(sha_dev "$TMP_DIR/gk3boot.efi")
        [ "$got" = "$gk3_want" ] || die "gk3boot.efi 推到设备后 sha256 变了（$got）"
        if [ "$GK3_MODE" = own ]; then
            dst="$ESP_DIR/$GK3_OWN_ESP"
            Sex "mkdir -p $ESP_DIR/fox" || die "建不出 $ESP_DIR/fox"
        else
            dst="$ESP_DIR/$GK3_ESP"
            Sex "mkdir -p '$ESP_DIR/EFI/gk3boot/$GK3_VER'" || die "建不出 EFI/gk3boot/$GK3_VER"
        fi
        Sex "cp $TMP_DIR/gk3boot.efi '$dst'" || die "写 gk3boot.efi 失败"
        S "sync"
        got=$(sha_dev "$dst")
        [ "$got" = "$gk3_want" ] || die "写进 ESP 后 gk3boot.efi sha256 是 $got，期望 $gk3_want"
        say "已写入，回读 sha256 一致"
        ;;
    esac

    # ── 条目 ──
    step "条目"
    push_to "$REPO/.entry-preview.conf" "$TMP_DIR/new.conf"
    need_mounted rw
    Sex "cp $TMP_DIR/new.conf '$ESP_DIR/$ENTRY_ESP'" || die "写条目失败"
    S "sync"
    got=$(sha_dev "$ESP_DIR/$ENTRY_ESP")
    [ "$got" = "$entry_sha" ] || die "条目写进去后 sha256 是 $got，期望 $entry_sha"
    say "已写入，回读 sha256 一致"

    step "ESP 上现在的状态"
    S "sed 's/^/  /' $ESP_DIR/$ENTRY_ESP
       for f in $ESP_DIR/$RAMDISK_ESP $ESP_DIR/$GK3_OWN_ESP; do
         [ -f \$f ] && ls -l \$f | awk '{printf \"  %s  %s 字节\\n\", \$NF, \$5}'
       done; true"
    say "ESP 剩余 $(S "df -k $ESP_DIR | tail -1 | awk '{print \$4}'") KiB"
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
