# 内嵌的 gk3boot

这个目录里的 `gk3boot.efi` 是 [gaokun3-dev/gk3boot](https://github.com/gaokun3-dev/gk3boot)
的 **v0.3.0** 发布产物，144,499 字节，sha256：

```
279b2a5484c89b2b12e9bba2686bf72b2bb37530cf6e66e01c9da41a65791341
```

`VERSION` 里是同一个版本号，部署脚本用它拼条目的 `version` 行与 `EFI/gk3boot/<ver>/` 路径。

## 为什么这个二进制要随仓库

OrangeFox 在这台机器上不能靠「同一个内核 + 换一个 ramdisk」的普通条目启动。普通条目要把
内核命令行抄进自己条目里，而 `androidboot.slot_suffix` 是个字面常量：OTA 换槽之后没有任何
环节会更新它，recovery 于是按过时的槽去读 `super` 元数据，四卷全部 `bad geometry`。

`gk3.initrd` 把槽的决定收回入口：由 gk3boot 按 BCAB 算出当前槽并注入 `slot_suffix`，内核与
DTB 取当前槽的 `boot_x`，只有 initrd 换成 ESP 上这一份。**这个能力是 v0.3.0 才有的**，所以
gk3boot 不是可选的附件，而是一起发布的依赖。

它是 144 KB，为此让用户再去第二个仓库下载一份没有意义，所以直接内嵌。

## 部署脚本怎么用它

- ESP 上已经有 ROM 装的同一版本、且字节与这里一致 → 直接复用，**不写** `EFI/gk3boot/`
- 否则写一份自己的 `fox/gk3boot.efi`，条目指向它 —— ROM 管理的引导器一个字节都不动

两种情况下条目里的 `efi` 行不同，但加载的都是这份同样的二进制。

## 升级

1. 取新版本 release 里的 `gk3boot.efi` 覆盖本目录同名文件
2. 把 `VERSION` 改成新版本号
3. 提交；部署脚本会按新版本拼条目路径

升级后不需要重新下载 ramdisk。
