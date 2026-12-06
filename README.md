# OrangeFox for Huawei MateBook E Go（gaokun3）

把 OrangeFox Recovery 装到 **华为 MateBook E Go**（`gaokun3`，骁龙 8cx Gen 3 / SC8280XP，
UEFI + systemd-boot + 主线内核）上的一键部署包。

Windows 上双击 `deploy.cmd` 就行。装完之后，下次开机仍然进安卓；什么时候进 recovery 由你决定。

---

## 这台机器为什么需要「一键部署」

这台机器没有 recovery 分区，也没有 fastboot。

安卓手机的 recovery 是刷进一个独立分区的，按住音量键开机就进去。这台机器三者都没有：
分区表里压根没有 recovery 这一项，装系统时安装器把剩余空间全给了 `userdata`，
引导链是 UEFI → systemd-boot → 内核，完全不经过 fastboot。

所以 recovery 只能这么做：**内核不变，只换 ramdisk**——同一个内核、同一份 DTB，
加载安卓的 ramdisk 就是安卓，加载 OrangeFox 的 ramdisk 就是 recovery。

这个「换 ramdisk」的动作就是在 ESP（EFI 系统分区）上写一个 systemd-boot 条目。
手工做要十几步，其中几步错了会**静默**失败——这就是本仓库存在的原因。

---

## 它是怎么启动的

```
UEFI → systemd-boot → gk3boot.efi（条目里 efi 行指定的那一个）
                              ├── 内核与 DTB：取自当前槽的 boot_x
                              └── initrd：ESP 上的 fox/ramdisk.img
```

gk3boot 在这一步做三件事：按 BCAB 选出当前槽、把 `androidboot.slot_suffix` 注入内核命令行、
把 initrd 换成 ESP 上那份。内核跟着 OTA 走，槽位也跟着换槽走。

### 为什么必须经过 gk3boot

recovery 读哪个槽的动态分区元数据，只由 `ro.boot.slot_suffix` 决定
（`fs_mgr_dm_linear.cpp` 的 `CreateLogicalPartitions()` 按 `fs_mgr_get_slot_suffix()` 选
metadata slot，传进去的 super 设备名不参与这个决定）。

而「自己写一个 systemd-boot 条目、把内核命令行抄进去」的做法里，`androidboot.slot_suffix`
是个**字面常量**：OTA 换槽之后没有任何环节会更新它。于是 recovery 按过时的槽去读元数据，
而 Virtual A/B 只有一份动态分区空间，非活跃槽的元数据停在补齐之前的状态，按它建出来的
dm 设备比 ext4 超级块声明的块数短，内核回 `bad geometry: block count X exceeds size of device`，
四个动态分区一个都挂不上。

`gk3.initrd` 把槽的决定收回入口，条目里不再写任何 `androidboot.*`，换槽后自动跟随。
**这个能力是 gk3boot v0.3.0 才有的**，所以本仓库内嵌了 v0.3.0 的 `gk3boot.efi`
（见 [`gk3boot/README.md`](gk3boot/README.md)）。

> 顺带一个结论：**「能不能挂载」不是有效的验收标准**。非活跃槽在两种情况下都挂不上，
> 挂上了也不代表它是旧系统。真正的判据是「换槽之后 recovery 仍然按当前槽挂载」。

---

## 用法

### 需要什么

- **这台机器上已经装着安卓系统**——本仓库只给装了安卓的机器用（见下一节，装之前会先检查，没装直接拒绝）
- 一台能连它的电脑：
  - Windows：**不用装任何东西**，系统自带的 Windows PowerShell 5.1 就够（有 PowerShell 7 会优先用它）
  - Linux / macOS：用 `bash deploy.sh`（逻辑与 Windows 版一致）
- Android SDK 的 `platform-tools`（提供 `adb`）。脚本**不写死路径**，会按名字自动找：
  `ADB` 环境变量 → PATH 里的 `adb`/`adb.exe` → `ANDROID_SDK_ROOT`/`ANDROID_HOME`/`ANDROID_SDK_HOME` →
  各家默认位置（Android Studio、scoop、brew、发行版包、chocolatey）→ 最后在常见目录下按文件名搜一遍
- 设备已 root（本机是 KernelSU，`adb shell` 默认就是 root）。脚本开工第一件事就是查
  `id -u`，不是 `0` 直接报错退出并提示「先试 `adb root`，或在设备上给 adb shell 授权 su」——
  挂 ESP、写引导文件都靠这个身份，拿不到就什么都做不了

### 开工第一件事：把整机状态探清楚

顺序固定为「连上 adb → 拿到 root → 探完状态 → 才给选项」，不会一上来就问你装不装。

探的内容包括：adb 走的是哪个可执行文件、root 身份、机型与槽位、ESP 容量、
系统版本与 `boot` 分区、已装/未装、`gk3boot` 三种状态、ESP 上的 gk3boot 版本目录、下一次启动走哪。

其中「是不是一台装了安卓的 gaokun3」查五项，缺一条就写在状态里（安装时据此拒绝）：

| 检查 | 不过时会说 |
|---|---|
| `ro.product.device` 是 `gaokun3` | `ro.product.device=…`，不是 gaokun3 |
| `ro.build.version.release` 有值 | 读不到 `ro.build.version.release` |
| `ro.vendor.gaokun3.version` 有值 | 读不到 `ro.vendor.gaokun3.version` |
| 当前槽的 `boot_a`/`boot_b` 存在且非空 | 找不到 boot 分区 / 它是空的（0 扇区） |
| ESP 上有 `*-android-*.conf` 条目 | ESP 上没有安卓启动条目 |

没有安卓时状态段会直说「没有检测到可用的安卓系统：<原因>」，菜单里的安装项标成不可用。

### 下载与解压

到 [Releases](https://github.com/SZTMBABY/gaokun3-fox/releases) 下载一个 **zip**，解压即可，不用再放任何文件：

```
gaokun3-fox-v0.3.2.zip
└─ gaokun3-fox/
   ├─ deploy.cmd        ← Windows 双击这个
   ├─ deploy.sh         ← Linux / macOS 用这个
   ├─ README.md
   ├─ gk3boot/
   │  ├─ gk3boot.efi        144,499 B
   │  ├─ VERSION           0.3.0
   │  └─ README.md
   └─ ramdisk/
      ├─ orangefox-gaokun3.ramdisk.img          24,683,770 B
      ├─ orangefox-gaokun3.ramdisk.img.sha256
      └─ README.md
```

两个镜像都在包里：`ramdisk/` 里是 OrangeFox 本体，`gk3boot/` 里是驱动它启动的那个 EFI。
解压后**就地运行**即可，不要单独把这些文件挪到别处。

> 从源码 clone 的人：仓库不跟踪 23.5 MiB 的 ramdisk，需要自己按
> [`ramdisk/README.md`](ramdisk/README.md) 把它放回 `ramdisk/`，否则安装会提示缺文件。

### 装

```
双击 deploy.cmd
```

双击后**先探一遍状态，探完才给菜单**：

```
── 检测设备 ──
  adb：…\platform-tools\adb.exe
  身份 root（id -u = 0）　序列号 …
  机型 MateBook E Go　槽 _b　内核 …

── ESP ──
  共 296 MiB　已用 189 MiB　剩 106 MiB

── 安卓 ──
  安卓 17　系统版本 1.0.0
  boot_b（/dev/block/nvme0n1p12）64 MiB　ESP 上的安卓条目 4 条

── OrangeFox ──
  已安装：loader/entries/gk3boot-fox.conf
    条目指向 /EFI/gk3boot/0.3.0/gk3boot.efi
    fox/ramdisk.img 在（sha256 141870d3…）
  gk3boot：EFI/gk3boot/0.3.0/gk3boot.efi 已就位，与仓库内嵌的 0.3.0 字节一致

── ESP 上的 gk3boot 版本目录 ──
  0.2.0-e5.g3d0cb032e81a       127710  74f683571293b2ed
  0.3.0                        144499  279b2a5484c89b2b

── 下一次启动 ──
  OneShot = *-android-b.conf（只有下一次）

=== OrangeFox for gaokun3 ===

  1) 重新安装
  2) 卸载
  q) 退出
```

菜单项跟着状态变：没装过是「安装」，装过是「重新安装」，没有安卓则直接标成
「安装（不可用：没有检测到安卓系统）」。

也可以直接用参数：

```
deploy.cmd --install  装（会先列清单等你确认）
deploy.cmd --status   只读，就打印上面那段状态，不写任何东西
deploy.cmd --dry-run  演练：只打印将要写的条目，不写 ESP、也不碰 EFI 变量
deploy.cmd --remove   卸载
deploy.cmd --boot     把「下一次」启动设为 OrangeFox（不重启）
deploy.cmd --unboot   撤销上面那个设置
```

Windows 上这些参数都由 `deploy.ps1` 处理；Linux / macOS 把命令换成 `bash deploy.sh`，参数一样。

### gk3boot 只有一条落点

就是 2026-12-06 手工部署走的那条：

```
EFI/gk3boot/0.3.0/gk3boot.efi
```

没有第二个位置，也不覆盖别人的文件。三种状态：

| ESP 上这一份 | 脚本行为 |
|---|---|
| 不存在 | 新建目录并写入 |
| 存在且 sha256 一致 | 跳过，不写 |
| 存在但不一样 | **停下报错，什么都不写** |

第三种会这样提示，然后退出：

```
── ESP 上的 gk3boot 与仓库这份不一致 ──
  ESP ： EFI/gk3boot/0.3.0/gk3boot.efi
         127710 字节  sha256 74f68357…
  仓库： gk3boot 0.3.0
         144499 字节  sha256 279b2a54…

  本仓库只有这一条落点，也不会覆盖别人的文件，所以先停下。
  要装的话先把 ESP 上那份移走或换成配套的 0.3.0，再重跑；
  如果那份其实是别的东西放的，先搞清楚它是谁放的。
✗ 什么都没写
```

这种情况只会在有人往同一个版本目录里放过别的二进制时出现，正常安装碰不到。

### 装完之后

开机默认还是进安卓。这个脚本**不改** `loader.conf` 的 `default`，理由见下一节。

想进 OrangeFox：

```
deploy.cmd --boot
```

然后重启。这一次开机走 recovery，之后自动回到安卓。也可以不设 OneShot，直接在开机菜单里
选 `OrangeFox (gaokun3)` 那一项——它一直排在菜单里。

**重启前请确认机器旁边有人能按电源键。** 如果 OrangeFox 在你的这版内核上起不来，
屏幕会黑着或卡住，只能长按电源 15 秒硬关机。

### 卸载

`deploy.cmd --remove` 删掉本仓库加的东西：`loader/entries/gk3boot-fox.conf`、
`fox/ramdisk.img`，以及旧版可能留下的 `fox/gk3boot.efi`、`gaokun3-fox-*`。

`EFI/gk3boot/` 里的引导器本体**不删**：那是系统的东西，卸载后没人引用时由 ROM 的 HAL
在下次开机自己回收。`loader.conf` 与 Android 条目一个字节都不动。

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

安装会：

1. 校验 `ramdisk/orangefox-gaokun3.ramdisk.img` 的 sha256（有伴随文件就比对）
2. 找到设备，读出当前槽（`_a` 或 `_b`）、系统版本与 ESP 剩余空间
3. 落 gk3boot：`EFI/gk3boot/<版本>/` 里没有就新建、一致就跳过、不一致就停下报错（不覆盖、没有第二落点）
4. 把 ramdisk 先推到 `/data`，复核 sha256，再拷进 ESP 的 `fox/`
5. 写 `loader/entries/gk3boot-fox.conf`（内容见下）：先写成同目录的 `.new`，回读核对 sha256，再改名覆盖
6. ramdisk、gk3boot、条目三个文件都按这个顺序写——FAT 上改名是原子的，所以中途断电或失败只会留下一个 `.new`，
   正在用的那份不会被写坏；内容没变时直接跳过，不重复写 ESP

条目长这样：

```
title      OrangeFox (gaokun3)
version    gk3boot-0.3.0
sort-key   0gk3fox
efi        /EFI/gk3boot/0.3.0/gk3boot.efi
options    gk3.dispatch=1 gk3.initrd=fox/ramdisk.img
```

`options` 里只有两个 `gk3.*`：`gk3.dispatch=1` 打开 BCB 分派，`gk3.initrd=` 指向 ESP 上的
initrd。没有 `linux` / `devicetree` / `androidboot.*`——那些由 gk3boot 按当前槽现取现拼。

### 只碰哪些路径

| 路径 | 何时写 |
|---|---|
| `fox/ramdisk.img` | 内容变了才写（sha 一致就跳过） |
| `EFI/gk3boot/<版本>/gk3boot.efi` | 不存在就新建；一致就跳过；不一致就停下报错，不写 |
| `loader/entries/gk3boot-fox.conf` | 每次安装 |
| `LoaderEntryOneShot`（EFI 变量） | 只有 `--boot` / `--unboot` 会碰 |

`EFI/gk3boot/<版本>/` 与 2026-12-06 手工部署的位置一致：放我们这份，**只让本仓库的条目指它**。
Android 正在用的那份（可能是另一个版本目录）永不触碰——`--status` 会把它单独列出来给你看。
`loader.conf`、Android 条目、`loader/entries/` 下 gk3boot 自己管理的条目一个字节都不动。

### 目录名不写死

ESP 上的内核副本放在安装器生成的随机十六进制目录里（重装系统会变）。本仓库的条目不需要
知道它在哪——那是 gk3boot 按当前槽自己找的。

---

## 成品是哪来的

### ramdisk

`ramdisk/orangefox-gaokun3.ramdisk.img` 是 OrangeFox 12.1 从源码构建出的
`ramdisk-recovery.img`，23.5 MiB，sha256：

```
141870d30030f5b127d69bcf7799aa5a488fa5e219b30790ef59ba3749b717e9
```

构建来源：[`gaokun3-dev/orangefox_device_huawei_gaokun3`](https://github.com/gaokun3-dev/orangefox_device_huawei_gaokun3)
的 release `v12.1-20261204`（CI 构建，head `37523b2`）。

**只有 ramdisk，没有内核段。** 整份 `recovery.img`（约 24 MB）里的内核和 DTB 是构建机上的
占位文件，不能刷，也不需要——本机 recovery 与安卓共用同一个内核。

### gk3boot

`gk3boot/gk3boot.efi` 是 [`gaokun3-dev/gk3boot`](https://github.com/gaokun3-dev/gk3boot)
release `v0.3.0` 的产物，144,499 字节，sha256：

```
279b2a5484c89b2b12e9bba2686bf72b2bb37530cf6e66e01c9da41a65791341
```

---

## 已验证 / 未验证

**已验证（2026-12-06 真机）**

- 上面这份 ramdisk 与 gk3boot 0.3.0，按这个条目内容在本机启动通过，进入 OrangeFox 主界面，触摸正常
- 做了一次**同版本 OTA**（`_a` → `_b`），fox 条目与 ramdisk 一个字节都没改，槽位自动跟到 `_b`，
  四个动态分区全部挂载成功、`bad geometry` 计数 0
- 反向再验一次（`_b` → `_a`）结果一致
- 本脚本 `--install` / `--status` / `--remove` 在真机上往返跑过：`--remove` 删掉条目与 ramdisk
  （ESP 剩 130 MiB），再装回去后 ramdisk 与条目的 sha256 与之前逐字节相同，
  ESP 剩余回到同一个值（109452 KiB）；重复安装会判定「已是最新」而跳过整块写入
- 菜单、`--dry-run`、三种 gk3boot 状态（不存在 / 一致 / 不一致）的提示路径都在真机上跑过：
  不一致用临时把 `gk3boot/VERSION` 指到 ESP 上那个 0.2.0 目录来造，确认它会报错退出、不写任何东西；
  「不存在」用临时改成 0.9.9 造，只跑到演练（没有真建目录）
- adb 的自动识别在真机验过三种：PATH 里没有 adb 时能从默认位置找到；设 `ADB` 环境变量可直接指定；
  指到不存在的文件会明确报错
- 「先探状态再给菜单」在真机跑过：状态段把 adb 路径、root 身份、机型/槽位、ESP 容量、
  安卓五项、已装未装、gk3boot 状态、版本目录、OneShot 全打出来，之后才出现菜单
- 「装之前检查安卓系统」只验了正例（本机五项全过）；「没装安卓 → 拒绝」这条在真机上造不出来，
  只按代码路径确认
- 「adb 拿不到 root → 报错退出」已经实测：非 root 时脚本直接报错退出，不会往下挂 ESP 或写任何东西
- **完整往返（2026-12-06 15:06）**：`--boot` 设完重启，真的进了 OrangeFox；在 recovery 里重启后回到安卓。
  回来之后条目仍是 170 B / `1918d1bd…`、`fox/ramdisk.img` 仍是 24,683,770 B / `141870d3…`，一个字节没动；
  当前开机走的是 `gk3boot-android-b.conf`（槽 `_b`），`OneShot` 已回到 gk3boot 每次开机预置的 `*-android-b.conf`

**未验证（如实列出）**

- `--unboot`（撤销 `--boot`）还没有在真机上跑过；`--boot` 本身已验
- 「落点不存在 → 新建目录写入」这条分支没有真写过 ESP，也没有用新建出来的那份启动过；
  本机走的是「已存在且字节一致 → 跳过」
- recovery 里的 ADB 没有枚举成功，原因未定位
- 在 OrangeFox 里刷 A/B OTA 包不可用（`update_engine` 起不来，属 HIDL/AIDL 代际不匹配，
  与槽位无关）；需要刷包时走系统自带的 AOSP recovery

如果安装跑出问题，`--remove` 会把它铺的东西全删掉（连旧版铺过的路径一起），`loader.conf`、Android 条目与 `EFI/gk3boot/` 里的引导器本体不受影响。

---

## 出问题怎么办

| 现象 | 原因 | 怎么办 |
| --- | --- | --- |
| 提示「deploy.ps1 not found」 | 只解压了部分文件 | 整个 zip 重新解压一次 |
| 提示找不到 adb | 没装 platform-tools，或装在脚本没搜到的位置 | 装一个，或设 `ADB` 环境变量直接指向 `adb.exe` |
| 提示「这台机器没装安卓」 | 设备上没有安卓系统 | 先装安卓系统；本仓库不负责装系统 |
| 提示「adb 拿不到 root」 | `adb shell` 不是 root | 先 `adb root`；不行就在设备上给 adb shell 授权 su |
| 提示「挂不上 ESP，或这个分区上没有 `loader/` 目录」 | 挂到的不是 ESP，或者 ESP 被整盘清过 | 手动 `adb shell` 挂 `/dev/block/by-name/EFI_system_partition` 看一眼 |
| 看不到设备 | 没允许 USB 调试 | 设备上点允许；`adb devices` 检查 |
| 提示需要 root | `adb shell` 降成了 shell 用户 | 在设备上给 adb 授权 su |
| 提示没有 ramdisk | 用了 clone 的源码而不是发布包 | 按「下载与解压」用整个 zip，或把 ramdisk 放回 `ramdisk/` |
| 提示「ESP 上的 gk3boot 与仓库这份不一致」 | 同一个版本目录里被放过别的二进制 | 先弄清是谁放的；确认可弃后再手工移走，重跑安装 |
| 选了 OrangeFox 开机黑屏 | gk3boot 或 ramdisk 有问题 | 长按电源 15 秒硬关机，正常开机；然后 `--remove` |
| 开机菜单里没有这一项 | 条目没写成功 | `--status` 看条目在不在；不在就重跑 `--install` |
| 想彻底清掉 | | `deploy.cmd --remove` |

ESP 共 296 MiB，跟系统共用。脚本会先算空间再写，不够就停，不会写半个文件。
装完占 23.5 MiB（外加可能的 144 KB 自己那份 gk3boot）。

---

## 旧版（2026-11-30）铺过的东西

最早那版用的是「从安卓条目派生、只换 initrd」的做法，铺的是
`<槽目录>/orangefox-gaokun3.ramdisk.img` 与 `loader/entries/gaokun3-fox-<slot>.conf`。
那套做法在 OTA 换槽后会挂不上分区，已作废。

`--remove` 会把这些旧路径一并删掉，`--status` 也会列出来。升级时直接跑一次 `--install` 即可，
新条目与旧条目名字不同，不会互相覆盖。

---

## 许可

脚本部分随本仓库；OrangeFox 本体遵循其自身许可（GPLv3），gk3boot 遵循其仓库的许可。
`ramdisk` 内的组件版权归各自作者所有。
