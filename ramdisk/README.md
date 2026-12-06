# 成品 ramdisk 不入库

这个目录只放两份文件（`.gitignore` 之外的东西都不跟踪）：

```
orangefox-gaokun3.ramdisk.img         23.5 MiB  OrangeFox 12.1 的 ramdisk
orangefox-gaokun3.ramdisk.img.sha256  校验用
```

当前这一份来自 release `v0.2.0`，sha256
`141870d30030f5b127d69bcf7799aa5a488fa5e219b30790ef59ba3749b717e9`，
由 [`gaokun3-dev/orangefox_device_huawei_gaokun3`](https://github.com/gaokun3-dev/orangefox_device_huawei_gaokun3)
的 CI 构建（release `v12.1-20261204`，head `37523b2`）。

`gk3boot.efi` 不在这里——它随仓库放在 [`gk3boot/`](../gk3boot/README.md)。

## 为什么不让 git 管它

仓库里多一个 23.6 MiB 的二进制，每次 clone 都要拉一遍，而它只在「要装的时候」
有用。所以成品放在 [Releases](https://github.com/SZTMBABY/gaokun3-fox/releases) 里，需要时下载放到这个目录。

## 取回来

从 Releases 下载两个文件，放进 `ramdisk/`，文件名保持原样：

```
ramdisk/orangefox-gaokun3.ramdisk.img
ramdisk/orangefox-gaokun3.ramdisk.img.sha256
```

然后 `deploy.cmd --status` 能正常识别（`--status` 不需要这两个文件；
`--install` 需要，并且会先验 sha256）。

## 手里已经有一份的时候

如果手里已经有构建产物，直接改名复制进来即可：

```sh
cp <构建产物>/ramdisk-recovery.img ramdisk/orangefox-gaokun3.ramdisk.img
sha256sum ramdisk/orangefox-gaokun3.ramdisk.img > ramdisk/orangefox-gaokun3.ramdisk.img.sha256
```

注意 `.sha256` 里第一列是哈希、第二列必须是 `orangefox-gaokun3.ramdisk.img`——
部署脚本按这个顺序取第一列做比对，文件名不参与判断，但保持一致省得以后困惑。

## 这个 ramdisk 是什么

OrangeFox 12.1 从源码构建出的 `recovery.img`，剥掉内核与 DTB 之后剩下的 ramdisk 段。
23.5 MiB 的 gzip 压缩 cpio。

**只有 ramdisk。** 整份 `recovery.img`（约 24 MB）里的内核和 DTB 是构建机上的占位文件
（一个是从别的平板抓来的内核，一个是 5 字节的假文件），既不能刷也不该刷——这台机器
的 recovery 与安卓共用同一个内核，本来就不需要 recovery 自带内核。

所以本仓库只发 ramdisk，不发整镜像。
