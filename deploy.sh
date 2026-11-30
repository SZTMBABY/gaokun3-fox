#!/usr/bin/env bash
#
# 把 OrangeFox ramdisk 铺到华为 MateBook E Go（gaokun3）的 ESP，并生成一个独立的
# systemd-boot 条目。铺完不会重启，也不改 loader.conf 的 default。
#
#   bash deploy.sh              铺设（会先列出要做什么并等确认；--yes 跳过）
#   bash deploy.sh --status     只读：现在铺了什么、还剩多少空间、下次启动走哪
#   bash deploy.sh --remove     撤掉本仓库铺的条目与 ramdisk
#   bash deploy.sh --boot       把【下一次】启动设为 OrangeFox（写 EFI 变量，不重启）
#   bash deploy.sh --unboot     撤销上一次 --boot
#   bash deploy.sh --dry-run    演练：全部走一遍但不写 ESP（条目内容照样生成并打印）
#
# 为什么要这么绕：本机是 UEFI + systemd-boot，没有 recovery 分区，也没有 fastboot。
# recovery 只能靠「同一个内核 + 换一个 ramdisk」实现，所以只能往 ESP 写一个 BLS 条目。
# 改 loader.conf 的 default 会让每次开机都进 recovery，误按一次就得跑回机器旁边按电源键；
# 因此默认只写条目、不动 default，临时切换靠 EFI 变量 LoaderEntryOneShot（一次性）。
#
# ★ 条目从【当前槽的 android 条目】派生，只替换 initrd/title/version/sort-key，
#   linux 与 devicetree 指向同一个内核与 dtb，options 逐字继承。这不是图省事——
#   本机 recovery 与 Android 共用内核，任何一处不继承，启动结果就不再说明问题。
#
# ★ 槽目录不是猜的，是从 android 条目的 linux 行反推出来的（dirname）。ESP 上的
#   目录名是构建机的随机 id，会随安装器重铺变化，写死必错。
#
# ★ ESP 与系统共享：脚本只碰自己的三个路径（ramdisk 文件、条目、可选 EFI 变量），
#   其余条目与 loader.conf 一律不写；写完逐项回读核对。
set -uo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
IMG_DIR="$REPO/ramdisk"
IMG_NAME=orangefox-gaokun3.ramdisk.img
SIDECAR_NAME=$IMG_NAME.sha256

# 条目名固定 `fox`，与上游 gaokun3-ota-postinstall.sh 自动铺的 `recovery-<slot>.conf`
# 不冲突：那边是 OTA 之后铺的 AOSP recovery，这边是手动铺的 OrangeFox，互不覆盖。
ENTRY_ID=gaokun3-fox

ESP_DIR=/mnt/gaokun3_fox                 # 设备上的临时挂载点
TMP_DIR=/data/local/tmp/gaokun3-fox
EFI_DIR=$TMP_DIR/efivars
GUID=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f   # systemd-boot 的厂商 GUID
VAR=LoaderEntryOneShot-$GUID

ACTION=--deploy
ASSUME_YES=0
DRY_RUN=0
for a in "$@"; do
    case "$a" in
    --status|--remove|--boot|--unboot) ACTION=$a ;;
    --yes|-y) ASSUME_YES=1 ;;
    --dry-run) DRY_RUN=1 ASSUME_YES=1 ;;
    -h|--help) sed -n '3,26p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'; exit 0 ;;
    *) echo "✗ 不认识的参数：$a（--help 看用法）" >&2; exit 2 ;;
    esac
done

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

# ── 前置检查 ──────────────────────────────────────────────────────────────
[ "$(S 'echo ok')" = ok ] || die "adb 连不上 $SER（adb devices 看看）"
[ "$(S 'id -u')" = 0 ] || die "需要 root。本机 adb shell 默认就是 root；如果降成 shell 用户了，先在设备上授权 su。"
SLOT=$(S 'getprop ro.boot.slot_suffix')
case "$SLOT" in _a|_b) ;; *) die "读不到 ro.boot.slot_suffix（拿到 '$SLOT'）" ;; esac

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

# 从当前槽的 android 条目里取 linux 路径，再取 dirname 作为槽目录。
# 这样目录名（构建机的随机 id）与槽都不写死。
# ★ 条目里的 linux 是【ESP 根】的相对绝对路径（以 / 开头），不是设备上的绝对路径；
#   要拼到挂载点下面才能用，直接 ${p%/*} 会得到 /73190ec.../... 这种设备上不存在的路径。
resolve_layout() {
    need_mounted ro
    entry_src=$(S "ls $ESP_DIR/loader/entries/ 2>/dev/null | grep -m1 -- '-android-${SLOT#_}\.conf\$'")
    [ -n "$entry_src" ] || die "ESP 上找不到当前槽的 android 条目（*-android-${SLOT#_}.conf）"
    linux_path=$(S "awk '/^linux[ \\t]/{print \$2}' $ESP_DIR/loader/entries/$entry_src")
    [ -n "$linux_path" ] || die "条目 $entry_src 里没有 linux 行"
    # linux_path 形如 /<id>/android/slot_b/Image → 槽目录 = $ESP_DIR/<id>/android/slot_b
    slot_rel=${linux_path%/*}          # /<id>/android/slot_b
    slot_rel=${slot_rel#/}             # <id>/android/slot_b
    slot_dir=$ESP_DIR/$slot_rel
    Sex "test -d '$slot_dir'" || die "条目指向的槽目录 $slot_dir 不存在（ESP 挂载点 $ESP_DIR）"
}

# ── --status ──────────────────────────────────────────────────────────────
if [ "$ACTION" = --status ]; then
    step "设备"
    say "序列号 $SER　槽 $SLOT　内核 $(S 'uname -r')"
    resolve_layout
    say "槽目录 $slot_dir"
    say "派生源 $entry_src"
    step "ESP 空间"
    S "df -k $ESP_DIR | tail -1 | awk '{printf \"  共 %d MiB，已用 %d MiB，剩 %d MiB（%s）\\n\", \$2/1024, \$3/1024, \$4/1024, \$5}'"
    step "本仓库铺的东西"
    S "for f in $ESP_DIR/loader/entries/$ENTRY_ID-*.conf; do [ -f \"\$f\" ] && { echo \"  \$f\"; sed 's/^/    /' \"\$f\"; }; done
       for f in $ESP_DIR/*/android/slot*/$IMG_NAME; do [ -f \"\$f\" ] && ls -l \"\$f\" | sed 's/^/  /'; done
       true"
    Sex "test -f '$slot_dir/$IMG_NAME'" || say "（当前槽还没有 $IMG_NAME）"
    step "所有条目"
    S "ls $ESP_DIR/loader/entries/ | sed 's/^/  /'
       echo; echo '  ── loader.conf ──'; sed 's/^/  /' $ESP_DIR/loader/loader.conf"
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

    # 条目必须已存在：OneShot 指向不存在的条目时 systemd-boot 会忽略它并静默回落到
    # default，表现成「设了没生效」，比直接报错难查得多。
    entry="$ENTRY_ID-${SLOT#_}.conf"
    resolve_layout
    Sex "test -f '$ESP_DIR/loader/entries/$entry'" || die "ESP 上没有 $entry —— 先跑一次 bash deploy.sh"
    Sex "test -f '$slot_dir/$IMG_NAME'" || die "文件 $slot_dir/$IMG_NAME 不在了 —— 条目会起不来，先重新跑 deploy.sh"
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
    resolve_layout
    S "mountpoint -q $ESP_DIR && umount $ESP_DIR; mount -t vfat -o rw $ESP_DEV $ESP_DIR" >/dev/null 2>&1
    step "删除"
    S "for s in a b; do f=$ESP_DIR/loader/entries/$ENTRY_ID-\$s.conf; [ -f \$f ] && { rm -f \$f; echo \"  删 \$f\"; }; done
       for f in $ESP_DIR/*/android/slot*/$IMG_NAME; do [ -f \"\$f\" ] && { rm -f \"\$f\"; echo \"  删 \$f\"; }; done
       sync; true"
    step "复核"
    S "n=\$(ls $ESP_DIR/loader/entries/$ENTRY_ID-*.conf 2>/dev/null | wc -l); echo \"  剩余 $ENTRY_ID 条目：\$n\"
       df -k $ESP_DIR | tail -1 | awk '{printf \"  剩 %d MiB\\n\", \$4/1024}'"
    echo "✓ 已撤销（loader.conf 与其它条目都没动）"
    exit 0
fi

# ── --deploy ──────────────────────────────────────────────────────────────
IMG=$IMG_DIR/$IMG_NAME
SIDECAR=$IMG_DIR/$SIDECAR_NAME
[ -f "$IMG" ] || die "没有 $IMG —— 按 README「先取成品」一节从 Releases 取回来放到 ramdisk/"
[ -f "$SIDECAR" ] || die "没有 $SIDECAR（校验用）"

step "校验成品"
# 先验 sha256 再动 ESP：铺错东西的代价是重启后进不去系统，而这时机器是黑盒。
want=$(awk 'NR==1{print $1}' "$SIDECAR")
got=""
if command -v sha256sum >/dev/null 2>&1; then
    got=$(sha256sum "$IMG" | awk '{print $1}')
elif command -v shasum >/dev/null 2>&1; then
    got=$(shasum -a 256 "$IMG" | awk '{print $1}')
fi
if [ -n "$got" ]; then
    [ "$want" = "$got" ] || die "sha256 不符：期望 $want，实际 $got —— 文件损坏或没下全，别铺"
    say "sha256 与伴随文件一致"
else
    say "本机没有 sha256sum/shasum，跳过校验（Git for Windows 自带）"
fi
size=$(wc -c < "$IMG" | tr -d ' \n')
say "大小 $(awk -v b="$size" 'BEGIN{printf "%.2f MiB", b/1048576}')（$size 字节）"

step "设备"
say "序列号 $SER　槽 $SLOT　内核 $(S 'uname -r')"

resolve_layout
say "槽目录 $slot_dir"
say "派生源 loader/entries/$entry_src"

step "ESP 空间"
# 余量 = ramdisk + 一个条目的空间。ESP 只有 303104 KiB 且与系统共享，写一半比拒绝写更糟。
need_kb=$(( (size + 1023) / 1024 + 64 ))
free_kb=$(S "df -k $ESP_DIR | tail -1 | awk '{print \$4}'")
say "需要 ${need_kb} KiB，剩余 ${free_kb} KiB"
[ "${free_kb:-0}" -ge "$need_kb" ] || die "ESP 空间不够：需要 ${need_kb} KiB，只剩 ${free_kb} KiB"

step "将要做的事"
say "1. 写 $slot_dir/$IMG_NAME"
say "2. 写 loader/entries/$ENTRY_ID-${SLOT#_}.conf（从 $entry_src 派生，只换 initrd/title/version/sort-key，并把 selinux 改成 permissive）"
say "3. 不改 loader.conf 的 default —— 平时开机仍然进 Android"

if [ "$ASSUME_YES" = 0 ]; then
    printf '\n继续？这是对设备 ESP 的持久改动。[y/N] '
    ans=""
    read -r ans 2>/dev/null || ans=""
    case "$ans" in y|Y|yes|YES) ;; *) echo "已取消，什么都没写"; exit 1 ;; esac
fi

do_write() { [ "$DRY_RUN" = 1 ] && return 1; return 0; }

step "推送"
# 先推到 /data 再写 ESP：ESP 是 FAT，直接 push 期间设备若重启会留下半个文件；
# /data 上留残片无害，复核过再往 ESP 拷。
if do_write; then
    Sex "mkdir -p $TMP_DIR" || die "建不出 $TMP_DIR"
    "$ADB" -s "$SER" push "$IMG" "$TMP_DIR/$IMG_NAME" >/dev/null 2>&1 || die "adb push 失败"
    if [ -n "$got" ]; then
        dev_got=$(S "sha256sum $TMP_DIR/$IMG_NAME 2>/dev/null | awk '{print \$1}'")
        [ -n "$dev_got" ] || dev_got=$(S "toybox sha256sum $TMP_DIR/$IMG_NAME 2>/dev/null | awk '{print \$1}'")
        if [ -n "$dev_got" ]; then
            [ "$dev_got" = "$want" ] || die "推到设备后 sha256 变了（$dev_got）—— 传输有问题，别继续"
            say "设备侧 sha256 一致"
        else
            say "设备上没有 sha256sum，跳过这一次复核"
        fi
    fi

    need_mounted rw
    Sex "cp $TMP_DIR/$IMG_NAME '$slot_dir/$IMG_NAME'" || die "写 ESP 失败（空间？）"
    S "sync"
    say "已写入 ramdisk"
else
    say "（演练模式：跳过推送与写入）"
fi

step "生成条目"
# 逐行派生而不是全文替换：linux/devicetree/options 原样保留，只换 initrd 与三个
# 元数据字段。用 awk 是因为设备上跑的是 toybox 的 sed，正则方言与 GNU sed 有出入。
# ★ ESP 挂在【设备】上的 $ESP_DIR，本机看不到；所以先把源条目 cat 回来，本机派生，
#   再推回去覆盖。演练与实写走的是同一段派生逻辑，演练因此也能验出派生写错。
LOCAL_SRC="$REPO/.entry-src.conf"
LOCAL_CONF="$REPO/.entry-preview.conf"
S "cat '$ESP_DIR/loader/entries/$entry_src'" > "$LOCAL_SRC" || die "读不出源条目 $entry_src"
[ -s "$LOCAL_SRC" ] || die "源条目 $entry_src 是空的"

# ★ selinux 必须改 permissive：OrangeFox 的 bootable/recovery 自带一套 sepolicy，
#   与 system/sepolicy 不是同一组域，enforcing 下 recovery 起不来（Android 侧之所以
#   是 enforcing，是因为那边策略齐）。这一项是从 android 条目继承来的，必须覆盖。
# ★ title 用 ASCII：条目要经设备 toybox 转手，— 这类字符在 GBK 控制台会变成 ??
#   而且它只是给人看的菜单文字，没有功能含义。
awk -v fn="$IMG_NAME" -v slot="$SLOT" -v slotname="${SLOT#_}" '
     /^initrd[ \t]/   { print "initrd     " d "/" fn; next }
     /^title[ \t]/    { print "title      OrangeFox 12.1 (gaokun3, slot " slotname ")"; next }
     /^version[ \t]/  { print "version    gaokun3-fox-" slotname; next }
     /^sort-key[ \t]/ { print "sort-key   zfox-" slotname; next }
     /^options[ \t]/  {
         line = $0
         if (line ~ /androidboot\.selinux=/) sub(/androidboot\.selinux=[a-z]*/, "androidboot.selinux=permissive", line)
         else line = line " androidboot.selinux=permissive"
         print line; next
     }
     /^linux[ \t]/    { d=$2; sub(/\/[^\/]*$/, "", d); print; next }
     { print }
   ' "$LOCAL_SRC" > "$LOCAL_CONF" || die "生成条目失败"

# 回读核对四件事：还指着内核、initrd 指向刚写的文件、options 没丢、行数没变。
nl=$(grep -c '^linux' "$LOCAL_CONF")
ni=$(grep -c "^initrd.*$IMG_NAME$" "$LOCAL_CONF")
no=$(grep -c '^options' "$LOCAL_CONF")
ns=$(grep -c . "$LOCAL_SRC")
nn=$(grep -c . "$LOCAL_CONF")
[ "$nl" = 1 ] || die "生成出来的条目里 linux 行数不对（$nl）"
[ "$ni" = 1 ] || die "生成出来的条目 initrd 没指向 $IMG_NAME"
[ "$no" = 1 ] || die "生成出来的条目丢了 options 行"
[ "$ns" = "$nn" ] || die "生成条目时行数变了（$ns → $nn），有行被吞或重复"
say "派生完成，四项核对通过（$nn 行）"

if do_write; then
    "$ADB" -s "$SER" push "$LOCAL_CONF" "$TMP_DIR/new.conf" >/dev/null 2>&1 || die "推送条目失败"
    need_mounted rw
    Sex "cp $TMP_DIR/new.conf '$ESP_DIR/loader/entries/$ENTRY_ID-${SLOT#_}.conf'" || die "写条目失败"
    S "sync"
fi

step "回读"
say "将写入 loader/entries/$ENTRY_ID-${SLOT#_}.conf："
sed 's/^/  /' "$LOCAL_CONF"
if do_write; then
    say "ESP 上的实际内容："
    S "sed 's/^/  /' '$ESP_DIR/loader/entries/$ENTRY_ID-${SLOT#_}.conf'"
    S "ls -l '$slot_dir/$IMG_NAME' | sed 's/^/  /'"
fi
say "ESP 剩余 $(S "df -k $ESP_DIR | tail -1 | awk '{print \$4}'") KiB"

rm -f "$LOCAL_SRC" "$LOCAL_CONF"
S "rm -rf $TMP_DIR" >/dev/null 2>&1

echo
if do_write; then
    echo "✓ 铺好了。loader.conf 没动 —— 平时开机仍然进 Android。"
else
    echo "✓ 演练完成，什么都没写。上面就是要生成的条目内容。"
fi
echo "  马上进 OrangeFox：bash deploy.sh --boot   然后自己重启（确认现场有人能按电源键）"
echo "  不想留了：        bash deploy.sh --remove"
