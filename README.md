# OrangeFox for Huawei MateBook E Go（gaokun3）

把 OrangeFox Recovery 装到 **华为 MateBook E Go**（`gaokun3`，骁龙 8cx Gen 3 / SC8280XP，
UEFI + systemd-boot + 主线内核）上的一键部署包。

Windows 上双击 `deploy.cmd` 就行。装完之后，下次开机仍然进安卓；什么时候进 recovery 由你决定。

---

## 这东西为什么需要「一键部署」

这台机器没有 recovery 分区，也没有 fastboot。

安卓手机的 recovery 是刷进一个独立分区的，按住音量键开机就进去。这台机器三者都没有：
分区表里压根没有 recovery 这一项，装系统时安装器把剩余空间全给了 `userdata`，
引导链是 UEFI → systemd-boot → 内核，完全不经过 fastboot。

所以 recovery 只能这么做：**内核不变，只换 ramdisk**。同一个 `Image`、同一份
`gaokun3.dtb`、同一串内核命令行，唯一不同的是加载哪个 ramdisk。加载安卓的 ramdisk
就是安卓，加载 OrangeFox 的 ramdisk 就是 recovery。

这个「换 ramdisk」的动作，就是在 ESP（EFI 系统分区）上写一个 systemd-boot 启动条目。
手工做要十几步，其中三步错了会静默失败——这就是本仓库存在的原因。

---

## 用法

### 需要什么

- 一台 Windows（或在 Linux/macOS 上用 `bash deploy.sh`）
- **Git for Windows**（提供 bash；Windows 10/11 自带的那个不算）
- Android SDK 的 `platform-tools`（提供 `adb`）。没有的话装一个，或设 `ANDROID_SDK_ROOT`
- 设备已 root（本机是 KernelSU，`adb shell` 默认就是 root）

### 先取成品

ramdisk 有 23.6 MiB，没有放进 git（每次 clone 都拉一遍不值）。第一次用要先下载：

1. 打开 [Releases](https://github.com/SZTMBABY/gaokun3-fox/releases)，下载 `orangefox-gaokun3.ramdisk.img` 和
   `orangefox-gaokun3.ramdisk.img.sha256` 这两个文件
2. 放进本仓库的 `ramdisk/` 目录，文件名保持原样

检测是否就位：`deploy.cmd --status` 不需要这两个文件，`deploy.cmd --dry-run` 会顺手校验 sha256，
校验不过就不往下走。

细节见 [`ramdisk/README.md`](ramdisk/README.md)。

### 装

```
双击 deploy.cmd
```

或者：

```
deploy.cmd            装（会先列清单等你确认）
deploy.cmd --status   只读，看现在装了什么、还剩多少空间
deploy.cmd --remove   卸载
deploy.cmd --boot     把「下一次」启动设为 OrangeFox（不重启）
deploy.cmd --unboot   撤销上面那个设置
```

Linux / macOS / Git Bash 里把 `deploy.cmd` 换成 `bash deploy.sh`，参数一样。

### 装完之后

开机默认还是进安卓。这个脚本**不改** `loader.conf` 的 `default`，理由见下一节。

想进 OrangeFox：

```
deploy.cmd --boot
```

然后重启。这一次开机走 recovery，之后自动回到安卓。

**重启前请确认机器旁边有人能按电源键。** 如果 OrangeFox 在你的这版内核上起不来，
屏幕会黑着或卡住，只能长按电源 15 秒硬关机。

---

## 为什么默认不改 `default`

因为改了之后每次开机都会进 recovery。

这台机器没有物理音量键组合能绕过启动菜单，一旦 `default` 指向 recovery，而 recovery
又起不来，你就得跑回机器旁边按电源键。开机菜单的等待时间只有 5 秒，误选一次就是一次
「跑到机器旁」。

所以本仓库的默认行为是：**只写条目，不动默认项**。临时切换靠 EFI 变量
`LoaderEntryOneShot`——它让**下一次且仅下一次**启动走指定条目，之后自动失效。
这个变量存在 ESP 之外的 EFI 变量区，不占分区空间，也不会被系统更新覆盖。

---

## 脚本做了什么

`--deploy` 会：

1. 校验 `ramdisk/orangefox-gaokun3.ramdisk.img` 的 sha256
2. 找到设备、读出当前槽（`_a` 或 `_b`）
3. 挂上 ESP，检查剩余空间够不够（不够就停，不写半个文件）
4. 把 ramdisk 先推到 `/data`，复核 sha256，再拷进 ESP 的槽目录
5. 从**当前槽的 `-android-<slot>.conf` 派生**一个新条目，只替换四行
   `initrd` / `title` / `version` / `sort-key`，并把 `options` 里的
   `androidboot.selinux` 改成 `permissive`
6. 回读核对：新条目还指着同一个内核、`initrd` 指向刚写的文件、`options` 没丢、行数没变

只碰三个路径：`<槽目录>/orangefox-gaokun3.ramdisk.img`、`loader/entries/gaokun3-fox-<slot>.conf`、
以及可选的 EFI 变量。其它条目与 `loader.conf` 一个字都不写。

### 为什么条目要从安卓条目派生

不是图省事。本机 recovery 与安卓共用同一个内核，所以两边的 `linux`、`devicetree`
必须指向同一份文件，`options` 必须一致——否则「换了 ramdisk 之后起不来」这个结论
就说明不了任何问题，因为你同时还改动了别的变量。

`options` 里有几项是这台机器特有的（`fbcon=rotate:1`、`himax_hx83121a_spi.disable_pressure=0`、
`efi_pstore.pstore_disable=1`、`snd_usb_audio.index=-2,-2,-2,-2`），漏一个屏幕方向就不对，
或者触摸参数就变了。

### 唯一必须偏离安卓条目的一项：selinux

安卓条目是 `androidboot.selinux=enforcing`，这里要改成 `permissive`。
OrangeFox 的 `bootable/recovery` 自带一套 sepolicy，与 `system/sepolicy` 不是同一组域，
enforcing 下 recovery 起不来。安卓侧之所以能用 enforcing，是因为那边策略是齐的。
这一项如果漏改，表现就是「黑屏或者卡住」，而不是报错——所以派生逻辑里显式覆盖它。


### 为什么目录名不写死

ESP 上的槽目录长这样：

```
/<一串十六进制>/android/slot_a/
/<一串十六进制>/android/slot_b/
```

那串十六进制是安装器生成的，重装系统会变。所以脚本不拼路径，而是从安卓条目的
`linux` 行（形如 `/<十六进制>/android/slot_b/Image`）反推目录，取它的父目录。
换机器、重装、换槽都不用改脚本。

---

## 成品是哪来的

`ramdisk/orangefox-gaokun3.ramdisk.img` 是 OrangeFox 12.1 从源码构建出来的
`ramdisk-recovery.img`，23.6 MiB，sha256：

```
7de2744e29b9910ee691cedefb056f93b6b00bf6e40f49ef7e0848428b77a8b7
```

**只有 ramdisk，没有内核段。** 整份 `recovery.img`（56 MB）里的内核和 DTB 是构建机上的
占位文件，不能刷，也不需要——本机本来就不用 recovery 自己的内核。

想自己重建（需要 Linux 和几十 GB 磁盘）：

1. 同步 OrangeFox 12.1 源码树（`orangefox_sync.sh --branch 12.1`）
2. 把设备树复制成 `device/huawei/gaokun3`
3. 打 `patches/orangefox/` 里的补丁
4. `lunch twrp_gaokun3-eng && mka recoveryimage`
5. 从产物里取出 ramdisk 段

设备树与构建接线在上游项目的 PR
[vahiru/gaokun-android#244](https://github.com/vahiru/gaokun-android/pull/244) 里，
本仓库只负责部署，不含构建。

---

## 已验证 / 未验证

**已验证**

- 这份 ramdisk 在本机真机启动通过，进入 OrangeFox 主界面，**触摸正常**（2026-11-30）
- 部署脚本的 `--status` 在真机上跑通（设备 `gaokun3`、槽 `_b`、ESP 64% 已用）

**未验证（如实列出）**

- 部署脚本的 `--deploy` / `--boot` 尚未在本机真机完整跑过一遍
- 完整的 OTA 路径（构建期把 ramdisk 塞进 `vendor`、OTA 后自动铺条目）没跑过
- recovery 里的 ADB 没有枚举成功，原因未定位
- 分区挂载、`/super`、备份、刷写、`/data` 写入都还没逐项验证

如果 `--deploy` 跑出问题，`--remove` 会把它铺的东西全删掉，`loader.conf` 不受影响。

---

## 出问题怎么办

| 现象 | 原因 | 怎么办 |
| --- | --- | --- |
| 提示找不到 bash | 没装 Git for Windows | 装一个，默认选项即可 |
| 提示找不到 adb | platform-tools 没加 PATH | 设 `ANDROID_SDK_ROOT` 指向 SDK 目录 |
| 看不到设备 | 没允许 USB 调试 | 设备上点允许；`adb devices` 检查 |
| 提示需要 root | `adb shell` 降成了 shell 用户 | 在设备上给 adb 授权 su |
| 选了 OrangeFox 开机黑屏 | ramdisk 在这版内核上起不来 | 长按电源 15 秒硬关机，正常开机；然后 `--remove` |
| 想彻底清掉 | | `deploy.cmd --remove` |

ESP 只有 296 MiB，跟系统共用。脚本会先算空间再写，不够就停。
装完这个占 23.6 MiB，剩余空间从 108 MiB 降到约 85 MiB。

---

## 许可

脚本部分随本仓库；OrangeFox 本体遵循其自身许可（GPLv3）。
`ramdisk` 内的组件版权归各自作者所有。
