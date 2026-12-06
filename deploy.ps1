#Requires -Version 5.1
<#
  OrangeFox for gaokun3 —— Windows 原生 PowerShell 版（不需要 Git for Windows）

    deploy.ps1                先探状态，探完再给菜单（安装 / 卸载）
    deploy.ps1 --install      安装（先列清单并等确认；--yes 跳过）
    deploy.ps1 --remove       卸载
    deploy.ps1 --status       只读：把状态打一遍，不写任何东西
    deploy.ps1 --boot         把【下一次】启动设为 OrangeFox（写 EFI 变量，不重启）
    deploy.ps1 --unboot       撤销上一次 --boot
    deploy.ps1 --dry-run      演练：全部走一遍但不写 ESP / 不写 EFI 变量

  条目走 gk3boot 的 gk3.initrd，而不是「同一个内核 + 换一个 initrd」的普通条目。
  普通条目要把内核命令行抄进自己条目里，而 androidboot.slot_suffix 是个字面常量：
  OTA 换槽之后没有任何环节会更新它，recovery 于是按过时的槽去读 super 元数据，
  dm 设备比 ext4 声明的短，内核回 bad geometry，四卷全挂不上。
  gk3.initrd 把槽的决定收回入口：gk3boot 用 BCAB 算出当前槽，注入 slot_suffix，
  内核与 DTB 取当前槽的 boot_x（跟着 OTA 走），只有 initrd 换成 ESP 上这一份。

  顺序：连上 adb → 确认拿到 root（拿不到直接报错）→ 把整机状态探完 → 才给选项。

  只有一条落点，就是 2026-12-06 手工部署走的那条：
      EFI/gk3boot/<仓库里的版本>/gk3boot.efi
  只让本仓库的条目指它；Android 正在用的那份（另一个版本目录）一个字节都不动。
  不存在 → 新建目录写入；已一致 → 跳过；不一致 → 停下报错，什么都不写。
#>

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ── 常量 ──────────────────────────────────────────────────────────────────
$Repo = $PSScriptRoot
$RamdiskLocal = Join-Path $Repo 'ramdisk\orangefox-gaokun3.ramdisk.img'
$RamdiskShaLocal = "$RamdiskLocal.sha256"
$Gk3Local = Join-Path $Repo 'gk3boot\gk3boot.efi'
$Gk3VerFile = Join-Path $Repo 'gk3boot\VERSION'

$RamdiskEsp = 'fox/ramdisk.img'
$EntryEsp = 'loader/entries/gk3boot-fox.conf'
$EntryId = 'gk3boot-fox'

$LegacyEntryPrefix = 'gaokun3-fox'
$LegacyImg = 'orangefox-gaokun3.ramdisk.img'
$LegacyGk3Esp = 'fox/gk3boot.efi'

$EspDir = '/mnt/gaokun3_fox'
$TmpDir = '/data/local/tmp/gaokun3-fox'
$EfiDir = "$TmpDir/efivars"
$Guid = '4a67b082-0a4c-41cf-b6c7-440b29bb8c4f'
$Var = "LoaderEntryOneShot-$Guid"

$Script:Action = ''
$Script:AssumeYes = $false
$Script:DryRun = $false
$Script:Gk3Ver = ''

# ── 参数 ──────────────────────────────────────────────────────────────────
function Show-Help {
    @'
把 OrangeFox ramdisk 铺到华为 MateBook E Go（gaokun3）的 ESP，并写一个由 gk3boot 加载的
systemd-boot 条目。铺完不会重启，也不改 loader.conf 的 default。

  deploy.ps1              先探状态，探完再给菜单（安装 / 卸载）
  deploy.ps1 --install    安装（先列清单并等确认；--yes 跳过）
  deploy.ps1 --remove     卸载
  deploy.ps1 --status     只读：把状态打一遍，不写任何东西
  deploy.ps1 --boot       把【下一次】启动设为 OrangeFox（写 EFI 变量，不重启）
  deploy.ps1 --unboot     撤销上一次 --boot
  deploy.ps1 --dry-run    演练：全部走一遍但不写 ESP / 不写 EFI 变量
'@ | Write-Host
}

foreach ($a in $args) {
    switch ($a) {
        '--install' { $Script:Action = 'install' }
        '--deploy' { $Script:Action = 'install' }
        '--remove' { $Script:Action = 'remove' }
        '--status' { $Script:Action = 'status' }
        '--boot' { $Script:Action = 'boot' }
        '--unboot' { $Script:Action = 'unboot' }
        '--yes' { $Script:AssumeYes = $true }
        '-y' { $Script:AssumeYes = $true }
        '--dry-run' { $Script:DryRun = $true; $Script:AssumeYes = $true }
        '-h' { Show-Help; exit 0 }
        '--help' { Show-Help; exit 0 }
        default { Write-Host "✗ 不认识的参数：$a（--help 看用法）" -ForegroundColor Red; exit 2 }
    }
}

# ── 输出 ──────────────────────────────────────────────────────────────────
function Say([string]$s) { Write-Host "  $s" }
function Step([string]$s) { Write-Host ''; Write-Host "── $s ──" }
function Die([string]$s) { Cleanup; Write-Host "✗ $s" -ForegroundColor Red; exit 1 }

# 版本号缺失时先停：否则 GK3_ESP 会拼成 EFI/gk3boot//gk3boot.efi 这种怪路径
if (Test-Path -LiteralPath $Gk3VerFile) {
    $Script:Gk3Ver = (Get-Content -LiteralPath $Gk3VerFile -Raw).Trim()
}
if ([string]::IsNullOrWhiteSpace($Script:Gk3Ver)) {
    Die "$Gk3VerFile 不存在或是空的（里面应是版本号，如 0.3.0）—— 仓库不完整"
}
$Script:Gk3Esp = "EFI/gk3boot/$($Script:Gk3Ver)/gk3boot.efi"

# ── 找 adb ────────────────────────────────────────────────────────────────
# 不写死路径：ADB 环境变量 → PATH → SDK 环境变量 → 各家默认位置 → 按文件名有界搜索
function Find-Adb {
    if ($env:ADB -and (Test-Path -LiteralPath $env:ADB)) { return $env:ADB }
    $onPath = Get-Command adb -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }

    $roots = @(
        $env:ANDROID_SDK_ROOT, $env:ANDROID_HOME, $env:ANDROID_SDK_HOME,
        (Join-Path $env:LOCALAPPDATA 'Android\Sdk'),
        (Join-Path $env:USERPROFILE 'AppData\Local\Android\Sdk'),
        (Join-Path $env:USERPROFILE 'scoop\apps\adb\current'),
        (Join-Path $env:USERPROFILE 'scoop\apps\platform-tools\current')
    ) | Where-Object { $_ -and $_.Trim() }

    foreach ($root in $roots) {
        foreach ($rel in @('platform-tools\adb.exe', 'adb.exe')) {
            $cand = Join-Path $root $rel
            if (Test-Path -LiteralPath $cand) { return $cand }
        }
    }
    foreach ($cand in @(
            "$env:ProgramData\chocolatey\bin\adb.exe",
            "$env:LOCALAPPDATA\Microsoft\WinGet\Links\adb.exe"
        )) {
        if (Test-Path -LiteralPath $cand) { return $cand }
    }
    # 兜底：按文件名在几个常见根下找（限深度，不扫整盘）
    foreach ($root in @($env:USERPROFILE, 'C:\Program Files', 'C:\Program Files (x86)', 'C:\Android')) {
        if (-not $root -or -not (Test-Path -LiteralPath $root)) { continue }
        $hit = Get-ChildItem -LiteralPath $root -Filter adb.exe -Recurse -Depth 3 -File -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $null
}

$Adb = Find-Adb
if (-not $Adb) {
    Die '找不到 adb。装 Android SDK platform-tools（或把 adb 加进 PATH），也可以设环境变量 ADB 指过去。'
}

& $Adb start-server 2>&1 | Out-Null

# ── 找设备 ────────────────────────────────────────────────────────────────
function Invoke-Adb([string[]]$AdbArgs) {
    $out = & $Adb @AdbArgs 2>&1 | Out-String
    return $out
}

$Ser = $env:SER
if (-not $Ser) {
    $lines = (Invoke-Adb @('devices')) -split "`r?`n"
    foreach ($line in $lines) {
        if ($line -match '^\s*(\S+)\s+device\s*$') {
            $cand = $Matches[1]
            $dev = ((Invoke-Adb @('-s', $cand, 'shell', 'getprop ro.product.device'))).Trim()
            if ($dev -eq 'gaokun3') { $Ser = $cand; break }
        }
    }
}
if (-not $Ser) {
    Die 'adb 里看不到 gaokun3。三种可能：没连 USB、设备上没允许 USB 调试、或者这台机器根本没装安卓系统（本仓库只给装了安卓的机器用）。'
}

# 设备侧执行：返回输出（去掉 CR），不关心退出码
function Sh([string]$cmd) {
    $out = & $Adb -s $Ser shell $cmd 2>&1 | Out-String
    return ($out -replace "`r", '')
}
function ShTrim([string]$cmd) { return (Sh $cmd).Trim() }
# 只回传退出码
function Sex([string]$cmd) {
    & $Adb -s $Ser shell $cmd 2>&1 | Out-Null
    return ($LASTEXITCODE -eq 0)
}

# ── 前置检查 ──────────────────────────────────────────────────────────────
if ((ShTrim 'echo ok') -ne 'ok') { Die "adb 连不上 $Ser（adb devices 看看）" }

$RootUid = ShTrim 'id -u'
if ($RootUid -ne '0') {
    Die "adb 拿不到 root（id -u = $RootUid）。挂 ESP 需要 root：先试 adb root，或在设备上给 adb shell 授权 su，再重跑。"
}

$Slot = ShTrim 'getprop ro.boot.slot_suffix'
if ($Slot -notin @('_a', '_b')) { Die "读不到 ro.boot.slot_suffix（拿到 '$Slot'）" }
$RomVer = ShTrim 'getprop ro.vendor.gaokun3.version'
if (-not $RomVer) { $RomVer = '读不到' }

$EspDev = '/dev/block/by-name/EFI_system_partition'
if ((ShTrim "test -b $EspDev && echo yes") -ne 'yes') {
    Die "找不到 $EspDev（本机 ESP 的 PARTLABEL 叫 EFI_system_partition，不叫 esp）"
}

# ── 挂载 ──────────────────────────────────────────────────────────────────
# 判据是「这个分区上有 loader/ 目录」：防挂错分区，但不要求里面有条目——
# 否则条目一旦被清空，连卸载和看现状都会被同一个检查拦住。
function Mount-Esp([string]$mode = 'ro') {
    $r = ShTrim @"
mkdir -p $EspDir
mountpoint -q $EspDir && umount $EspDir
mount -t vfat -o $mode $EspDev $EspDir || { echo NOMOUNT; exit 1; }
test -d $EspDir/loader || { umount $EspDir 2>/dev/null; echo NOESP; exit 1; }
echo OK
"@
    return $r
}
function Umount-Esp { Sh "mountpoint -q $EspDir && umount $EspDir; rmdir $EspDir 2>/dev/null" | Out-Null }
function Umount-Efivars { Sh "mountpoint -q $EfiDir && umount $EfiDir" | Out-Null }
function Need-Mounted([string]$mode = 'ro') {
    $r = Mount-Esp $mode
    if ($r -ne 'OK') { Die "挂不上 ESP，或这个分区上没有 loader/ 目录（返回：$r）" }
}

# 退出时把两个挂载点都收干净（Die 里调用，正常路径自己也会卸）
function Cleanup { try { Umount-Esp; Umount-Efivars; Sh "rm -rf $TmpDir" | Out-Null } catch { } }

# ── 哈希与工具 ────────────────────────────────────────────────────────────
function Sha-Dev([string]$path) { return (Sh "sha256sum '$path' 2>/dev/null | cut -d' ' -f1").Trim() }
function Sha-Local([string]$path) { return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLower() }
function Bytes-Dev([string]$path) { return (Sh "wc -c < '$path' 2>/dev/null").Trim() }
function Human([long]$n) { return ('{0:N2} MiB' -f ($n / 1MB)) }

# 写 ESP 上的文件：先写同目录的 .new，回读 sha256 确认，再改名覆盖。
# FAT 上改名是原子的，中途失败只会留下 .new，正在用的那份不会被写坏。
function Install-File([string]$src, [string]$dst, [string]$want, [string]$name) {
    $tmp = "$dst.new"
    if (-not (Sex "cp '$src' '$tmp'")) { Die "写 $name 失败（$tmp）" }
    Sh 'sync' | Out-Null
    $got = Sha-Dev $tmp
    if ($got -ne $want) {
        Sex "rm -f '$tmp'" | Out-Null
        Die "$name 落盘后 sha256 是 $got，期望 $want —— 已放弃，原文件没被动过"
    }
    if (-not (Sex "mv -f '$tmp' '$dst'")) {
        Sex "rm -f '$tmp'" | Out-Null
        Die "把 $name 换到位失败（$dst）"
    }
    Sh 'sync' | Out-Null
}

function Push-File([string]$local, [string]$remote) {
    $out = & $Adb -s $Ser push $local $remote 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Die "adb push 到 $remote 失败：$(($out -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))"
    }
}

function Check-Local {
    if (-not (Test-Path -LiteralPath $RamdiskLocal)) {
        Die "没有 $RamdiskLocal —— 用发布页那个 zip 解压后的目录（zip 里自带），或按 README 把它放回 ramdisk/"
    }
    if (-not (Test-Path -LiteralPath $Gk3Local)) {
        Die "没有 $Gk3Local —— 这个文件本该随仓库一起，检查解压是否完整"
    }
}

# ── 安卓判定 ──────────────────────────────────────────────────────────────
# 只判定不退出：结果放 $Script:AndroidOk / AndroidWhy。调用前 ESP 必须已挂载。
function Check-Android {
    $Script:AndroidOk = 0
    $Script:AndroidWhy = ''
    $Script:AndroidRel = ''
    $Script:AndroidGv = ''
    $Script:AndroidBoot = ''
    $Script:AndroidEntries = 0

    $dev = ShTrim 'getprop ro.product.device'
    if ($dev -ne 'gaokun3') { $Script:AndroidWhy = "ro.product.device=$dev，不是 gaokun3"; return }
    $rel = ShTrim 'getprop ro.build.version.release'
    if (-not $rel) { $Script:AndroidWhy = '读不到 ro.build.version.release'; return }
    $gv = ShTrim 'getprop ro.vendor.gaokun3.version'
    if (-not $gv) { $Script:AndroidWhy = '读不到 ro.vendor.gaokun3.version'; return }
    $sysdev = ShTrim "readlink -f /dev/block/by-name/boot$Slot 2>/dev/null"
    if (-not $sysdev) { $Script:AndroidWhy = "找不到当前槽的 boot$Slot 分区"; return }
    $base = ($sysdev -split '/')[-1]
    $szsec = ShTrim "cat /sys/class/block/$base/size 2>/dev/null"
    if (-not $szsec) { $Script:AndroidWhy = "读不到 boot$Slot 的大小"; return }
    if ([int64]$szsec -le 0) { $Script:AndroidWhy = "boot$Slot 是空的（0 扇区）"; return }
    $n = (ShTrim "ls $EspDir/loader/entries/*-android-*.conf 2>/dev/null | wc -l")
    if (-not $n) { $n = '0' }
    if ([int]$n -le 0) { $Script:AndroidWhy = 'ESP 上没有安卓启动条目（*-android-*.conf）'; return }

    $Script:AndroidOk = 1
    $Script:AndroidRel = $rel
    $Script:AndroidGv = $gv
    $Script:AndroidEntries = [int]$n
    $Script:AndroidBoot = "boot$Slot（$sysdev）$([math]::Floor([int64]$szsec * 512 / 1MB)) MiB"
}

# ── 探状态 ────────────────────────────────────────────────────────────────
function Probe-State {
    Step '检测设备'
    Say "adb：$Adb"
    Say "身份 root（id -u = 0）　序列号 $Ser"
    Say "机型 $(ShTrim 'getprop ro.product.model')　槽 $Slot　内核 $(ShTrim 'uname -r')"

    Need-Mounted 'ro'

    $df = ShTrim "df -k $EspDir | tail -1"
    $parts = ($df -split '\s+') | Where-Object { $_ -ne '' }
    $Script:EspTotalKb = 0; $Script:EspUsedKb = 0; $Script:EspFreeKb = 0
    if ($parts.Count -ge 4) {
        $Script:EspTotalKb = [int64]$parts[1]
        $Script:EspUsedKb = [int64]$parts[2]
        $Script:EspFreeKb = [int64]$parts[3]
    }

    $Script:EntrySha = Sha-Dev "$EspDir/$EntryEsp"
    $Script:RamdiskEspSha = Sha-Dev "$EspDir/$RamdiskEsp"
    $Script:EntryEfi = ShTrim "awk '/^efi[ \t]/{print `$2}' $EspDir/$EntryEsp 2>/dev/null"
    $Script:Gk3EspSha = Sha-Dev "$EspDir/$Script:Gk3Esp"
    $Script:EntryText = Sh "sed 's/^/    /' $EspDir/$EntryEsp 2>/dev/null"
    $Script:Gk3Dirs = Sh @"
for f in $EspDir/EFI/gk3boot/*/gk3boot.efi; do
  [ -f "`$f" ] || continue
  d=`$(dirname "`$f")
  printf '  %-26s %8s  %s\n' "`$(basename "`$d")" "`$(wc -c < "`$f" | tr -d ' ')" "`$(sha256sum "`$f" | cut -c1-16)"
done; true
"@

    Check-Android

    $Script:OneShot = ''
    $oS = Sh @"
mkdir -p $EfiDir; mountpoint -q $EfiDir || mount -t efivarfs none $EfiDir 2>/dev/null
dd if=$EfiDir/$Var bs=1 skip=4 2>/dev/null | tr -d '\0'
"@
    $Script:OneShot = ($oS -replace "`n", '').Trim()
    Umount-Esp

    if (-not $Script:Gk3EspSha) { $Script:Gk3State = 'new' }
    elseif ((Test-Path -LiteralPath $Gk3Local) -and $Script:Gk3EspSha -eq (Sha-Local $Gk3Local)) { $Script:Gk3State = 'reuse' }
    else { $Script:Gk3State = 'mismatch' }

    Step 'ESP'
    Say ("共 {0} MiB　已用 {1} MiB　剩 {2} MiB" -f [math]::Floor($Script:EspTotalKb / 1024), [math]::Floor($Script:EspUsedKb / 1024), [math]::Floor($Script:EspFreeKb / 1024))

    Step '安卓'
    if ($Script:AndroidOk -eq 1) {
        Say "安卓 $($Script:AndroidRel)　系统版本 $($Script:AndroidGv)"
        Say "$($Script:AndroidBoot)　ESP 上的安卓条目 $($Script:AndroidEntries) 条"
    }
    else {
        Say "没有检测到可用的安卓系统：$($Script:AndroidWhy)"
        Say '这种机器不能装 —— OrangeFox 的内核与 DTB 要从安卓的 boot_x 取。'
    }

    Step 'OrangeFox'
    if ($Script:EntrySha) {
        Say "已安装：$EntryEsp"
        Say "  条目指向 $($Script:EntryEfi)"
        if ($Script:RamdiskEspSha) {
            Say ("  {0} 在（sha256 {1}…）" -f $RamdiskEsp, $Script:RamdiskEspSha.Substring(0, [Math]::Min(16, $Script:RamdiskEspSha.Length)))
        }
        else { Say "  $RamdiskEsp 不在（条目会起不来）" }
        if ($Script:EntryText.Trim()) { Write-Host $Script:EntryText.TrimEnd() }
    }
    else {
        Say "未安装：ESP 上没有 $EntryEsp"
    }
    switch ($Script:Gk3State) {
        'new' { Say "gk3boot：$($Script:Gk3Esp) 还没有（安装时新建）" }
        'reuse' { Say "gk3boot：$($Script:Gk3Esp) 已就位，与仓库内嵌的 $($Script:Gk3Ver) 字节一致" }
        'mismatch' { Say "gk3boot：$($Script:Gk3Esp) 已存在但内容不同（安装会停下报错）" }
    }

    Step 'ESP 上的 gk3boot 版本目录'
    if ($Script:Gk3Dirs.Trim()) { Write-Host $Script:Gk3Dirs.TrimEnd() } else { Say '（一个都没有）' }

    Step '下一次启动'
    if ($Script:OneShot) { Say "OneShot = $($Script:OneShot)（只有下一次）" }
    else { Say '走 loader.conf 的 default' }
}

# ── 条目生成 ──────────────────────────────────────────────────────────────
function New-EntryFile([string]$path, [string]$efiPath) {
    $text = "title      OrangeFox (gaokun3)`n" +
    "version    gk3boot-$($Script:Gk3Ver)`n" +
    "sort-key   0gk3fox`n" +
    "efi        $efiPath`n" +
    "options    gk3.dispatch=1 gk3.initrd=$RamdiskEsp`n"
    [IO.File]::WriteAllText($path, $text, [Text.Encoding]::ASCII)
}

# ── 先探状态，再给选项 ────────────────────────────────────────────────────
Probe-State

if ($Script:Action -eq 'status') { Cleanup; exit 0 }

if ($args.Count -eq 0) {
    Write-Host ''
    Write-Host '=== OrangeFox for gaokun3 ==='
    Write-Host ''
    if ($Script:AndroidOk -ne 1) { Write-Host '  1) 安装（不可用：没有检测到安卓系统）' }
    elseif ($Script:EntrySha) { Write-Host '  1) 重新安装' }
    else { Write-Host '  1) 安装' }
    Write-Host '  2) 卸载'
    Write-Host '  q) 退出'
    Write-Host ''
    $ans = Read-Host '选择 [1]'
    if ($null -eq $ans) { exit 0 }
    if ($ans.Trim() -eq '') { $ans = '1' }
    switch ($ans.Trim()) {
        '1' { $Script:Action = 'install' }
        '2' { $Script:Action = 'remove' }
        { $_ -in @('q', 'Q') } { Cleanup; Write-Host '什么都没写，退出。'; exit 0 }
        default { Write-Host "✗ 没有这个选项：$ans" -ForegroundColor Red; exit 2 }
    }
}
if (-not $Script:Action) { $Script:Action = 'install' }

# ── --boot / --unboot ─────────────────────────────────────────────────────
if ($Script:Action -in @('boot', 'unboot')) {
    if ($Script:DryRun) {
        Step '演练'
        if ($Script:Action -eq 'boot') { Say "会把 LoaderEntryOneShot 设成 $EntryId.conf（只有下一次启动走它）" }
        else { Say '会清掉 LoaderEntryOneShot' }
        Say '（演练模式：没有写 EFI 变量，也没有动 ESP）'
        Cleanup; exit 0
    }

    Sh "mkdir -p $EfiDir; mountpoint -q $EfiDir || mount -t efivarfs none $EfiDir" | Out-Null
    if (-not (Sex "test -d $EfiDir")) { Die '挂不上 efivarfs' }

    if ($Script:Action -eq 'unboot') {
        Sh "chattr -i $EfiDir/$Var 2>/dev/null; rm -f $EfiDir/$Var" | Out-Null
        if (Sex "test -f $EfiDir/$Var") { Die '没清掉' }
        Write-Host '✓ 已撤销 —— 下一次启动走 loader.conf 的 default'
        Cleanup; exit 0
    }

    $entry = "$EntryId.conf"
    Need-Mounted 'ro'
    if (-not (Sex "test -f '$EspDir/$EntryEsp'")) { Die "ESP 上没有 $EntryEsp —— 先跑一次 deploy.ps1 --install" }
    if (-not (Sex "test -f '$EspDir/$RamdiskEsp'")) { Die "$RamdiskEsp 不在了 —— 条目会起不来，先重新安装" }
    $ef = ShTrim "awk '/^efi[ \t]/{print `$2}' $EspDir/$EntryEsp"
    if (-not $ef) { Die '条目里没有 efi 行' }
    if (-not (Sex "test -f '$EspDir$ef'")) { Die "条目指向的 $ef 不存在 —— 先重新安装" }
    Umount-Esp

    # 4 字节属性（NV|BS|RT = 0x07）+ 条目名 UTF-16LE + 双字节 NUL
    Sh @"
chattr -i $EfiDir/$Var 2>/dev/null
printf '\x07\x00\x00\x00' > $TmpDir/.oneshot.bin
printf '%s' '$entry' | iconv -f UTF-8 -t UTF-16LE >> $TmpDir/.oneshot.bin 2>/dev/null || printf '%s' '$entry' | toybox iconv -f UTF-8 -t UTF-16LE >> $TmpDir/.oneshot.bin
printf '\x00\x00' >> $TmpDir/.oneshot.bin
cat $TmpDir/.oneshot.bin > $EfiDir/$Var
rm -f $TmpDir/.oneshot.bin
"@ | Out-Null
    $got = (Sh "dd if=$EfiDir/$Var bs=1 skip=4 2>/dev/null | tr -d '\0'").Trim()
    if ($got -ne $entry) { Die "回读是 '$got'，期望 '$entry' —— 没写对，别重启" }
    Write-Host "✓ 下一次启动 = $entry（回读一致），之后自动回到 default"
    Write-Host '  重启请自行确认现场有人能按电源键。'
    Cleanup; exit 0
}

# ── --remove ──────────────────────────────────────────────────────────────
if ($Script:Action -eq 'remove') {
    Step '将要做的事'
    Say "删 $EntryEsp"
    Say '删 fox/ramdisk.img（存在才删）'
    Say '顺手清理旧版留下的 fox/gk3boot.efi 与 gaokun3-fox-*'
    Say '不删 EFI/gk3boot/ 里的引导器本体 —— 那是系统的东西，没人引用时由系统自己回收'
    Say '不改 loader.conf、不动 Android 条目'
    if (-not $Script:AssumeYes -and -not $Script:DryRun) {
        $ans = Read-Host '继续？[y/N]'
        if ($ans -notmatch '^(y|Y|yes|YES)$') { Write-Host '已取消，什么都没写'; exit 1 }
    }
    if ($Script:DryRun) {
        Step '演练'
        Say '（演练模式：没有写 ESP）'
        Cleanup; exit 0
    }

    Need-Mounted 'rw'
    Step '删除'
    Sh @"
for f in $EspDir/$EntryEsp $EspDir/$RamdiskEsp $EspDir/$LegacyGk3Esp; do
  [ -f `$f ] && { rm -f `$f; echo "  删 `$f"; }
done
for f in $EspDir/loader/entries/$LegacyEntryPrefix-*.conf $EspDir/*/android/slot*/$LegacyImg; do
  [ -f `$f ] && { rm -f `$f; echo "  删（旧版）`$f"; }
done
rmdir $EspDir/fox 2>/dev/null && echo "  删空目录 $EspDir/fox"
sync; true
"@ | Write-Host
    Step '复核'
    Sh @"
n=0; [ -f $EspDir/$EntryEsp ] && n=1; echo "  条目还在吗：`$n（0 = 已删）"
df -k $EspDir | tail -1 | awk '{printf "  剩 %d MiB\n", `$4/1024}'
"@ | Write-Host
    # 条目已经删了，但 OneShot 可能还指着它：那样下次开机 systemd-boot 会静默回落到 default
    Sh @"
mkdir -p $EfiDir; mountpoint -q $EfiDir || mount -t efivarfs none $EfiDir 2>/dev/null
cur=`$(dd if=$EfiDir/$Var bs=1 skip=4 2>/dev/null | tr -d '\0')
if [ "`$cur" = "$EntryId.conf" ]; then
  chattr -i $EfiDir/$Var 2>/dev/null
  rm -f $EfiDir/$Var
  echo "  已清掉指向本仓库条目的 LoaderEntryOneShot"
fi
"@ | Write-Host
    Write-Host '✓ 已卸载（loader.conf、Android 条目、EFI/gk3boot/ 里的引导器都没动）'
    Cleanup; exit 0
}

# ── --install ─────────────────────────────────────────────────────────────
if ($Script:AndroidOk -ne 1) {
    Die "这台机器没有可用的安卓系统（$($Script:AndroidWhy)），不装。OrangeFox 的内核与 DTB 要从安卓的 boot_x 取。"
}
Check-Local
$size = (Get-Item -LiteralPath $RamdiskLocal).Length
$want = Sha-Local $RamdiskLocal

Step '校验仓库里的成品'
if (Test-Path -LiteralPath $RamdiskShaLocal) {
    $side = (Get-Content -LiteralPath $RamdiskShaLocal -Raw).Trim().Split(' ')[0]
    if ($side -ne $want) { Die "ramdisk 的 sha256 与伴随文件不符：期望 $side，实际 $want —— 文件损坏或没下全" }
    Say "ramdisk  sha256 $want（与伴随文件一致）"
}
else { Say "ramdisk  sha256 $want（没有伴随文件，跳过比对）" }
Say "ramdisk  $(Human $size)（$size 字节）"
$gk3Want = Sha-Local $Gk3Local
Say "gk3boot  $($Script:Gk3Ver)  $((Get-Item -LiteralPath $Gk3Local).Length) 字节  sha256 $gk3Want"

Need-Mounted 'ro'
$freeKb = 0
$dfLine = ShTrim "df -k $EspDir | tail -1"
$p2 = ($dfLine -split '\s+') | Where-Object { $_ -ne '' }
if ($p2.Count -ge 4) { $freeKb = [int64]$p2[3] }
$already = Sha-Dev "$EspDir/$RamdiskEsp"
$gk3EspSha = Sha-Dev "$EspDir/$($Script:Gk3Esp)"
$entryNow = Sha-Dev "$EspDir/$EntryEsp"

if (-not $gk3EspSha) { $gk3Mode = 'new' }
elseif ($gk3EspSha -eq $gk3Want) { $gk3Mode = 'reuse' }
else {
    Step 'ESP 上的 gk3boot 与仓库这份不一致'
    Say "ESP ： $($Script:Gk3Esp)"
    Say "       $(Bytes-Dev "$EspDir/$($Script:Gk3Esp)") 字节  sha256 $gk3EspSha"
    Say "仓库： gk3boot $($Script:Gk3Ver)"
    Say "       $((Get-Item -LiteralPath $Gk3Local).Length) 字节  sha256 $gk3Want"
    Write-Host ''
    Say '本仓库只有这一条落点，也不会覆盖别人的文件，所以先停下。'
    Say "要装的话先把 ESP 上那份移走或换成配套的 $($Script:Gk3Ver)，再重跑；"
    Say '如果那份其实是别的东西放的，先搞清楚它是谁放的。'
    Die '什么都没写'
}

$tmpEntry = Join-Path $env:TEMP "gaokun3-fox-entry-$PID.conf"
New-EntryFile $tmpEntry "/$($Script:Gk3Esp)"
$entrySha = Sha-Local $tmpEntry

Step '将要做的事'
if ($already -eq $want) { Say "1. $RamdiskEsp 已是最新（sha256 一致），跳过写入" }
else { Say "1. 写 $RamdiskEsp（$(Human $size)）" }
switch ($gk3Mode) {
    'new' { Say "2. 新建 EFI/gk3boot/$($Script:Gk3Ver)/ 并写入 gk3boot.efi（Android 用的那份不动，条目仍指它）" }
    'reuse' { Say "2. EFI/gk3boot/$($Script:Gk3Ver)/gk3boot.efi 已就位且字节一致，跳过" }
}
if ($entryNow -eq $entrySha) { Say "3. $EntryEsp 已是同样的内容（sha256 一致），跳过" }
else { Say "3. 写 $EntryEsp（$((Get-Item -LiteralPath $tmpEntry).Length) 字节）" }
Say '4. 不改 loader.conf 的 default —— 平时开机仍然进 Android'
Say '5. Android 条目（gk3boot-android-*.conf）与它正在用的 gk3boot 一个字节都不动'

$needKb = 64
if ($already -ne $want) {
    if ($already) { $needKb = [int64][math]::Ceiling((2 * $size) / 1024) + 64 }
    else { $needKb = [int64][math]::Ceiling($size / 1024) + 64 }
}
if ($gk3Mode -eq 'new') { $needKb += 160 }
Step 'ESP 空间'
Say "需要 $needKb KiB，剩余 $freeKb KiB"
if ($freeKb -lt $needKb) { Remove-Item -LiteralPath $tmpEntry -Force -ErrorAction SilentlyContinue; Die "ESP 空间不够：需要 $needKb KiB，只剩 $freeKb KiB" }

Step '将要写入的条目'
Say "sha256 $entrySha"
Write-Host ((Get-Content -LiteralPath $tmpEntry -Raw).TrimEnd() -replace '(?m)^', '  ')

if (-not $Script:AssumeYes) {
    $ans = Read-Host '继续？这是对设备 ESP 的持久改动。[y/N]'
    if ($ans -notmatch '^(y|Y|yes|YES)$') {
        Remove-Item -LiteralPath $tmpEntry -Force -ErrorAction SilentlyContinue
        Cleanup; Write-Host '已取消，什么都没写'
        exit 1
    }
}

if (-not $Script:DryRun) {
    Sh "mkdir -p $TmpDir" | Out-Null

    # ── ramdisk ──
    if ($already -eq $want) {
        Step 'ramdisk'
        Say '已是最新，跳过'
    }
    else {
        Step 'ramdisk'
        Push-File $RamdiskLocal "$TmpDir/ramdisk.img"
        $devGot = Sha-Dev "$TmpDir/ramdisk.img"
        if (-not $devGot) { Die '设备上算不出 sha256，无法复核传输' }
        if ($devGot -ne $want) { Die "推到设备后 sha256 变了（$devGot）—— 传输有问题，别继续" }
        Say '设备侧 sha256 一致'
        Need-Mounted 'rw'
        Sh "mkdir -p $EspDir/fox" | Out-Null
        Install-File "$TmpDir/ramdisk.img" "$EspDir/$RamdiskEsp" $want $RamdiskEsp
        Say '已写入（先写 .new 再换名），回读 sha256 一致'
    }

    # ── gk3boot ──
    if ($gk3Mode -eq 'reuse') {
        Step 'gk3boot'
        Say '已就位且字节一致，跳过'
    }
    else {
        Step 'gk3boot'
        Need-Mounted 'rw'
        Push-File $Gk3Local "$TmpDir/gk3boot.efi"
        $got = Sha-Dev "$TmpDir/gk3boot.efi"
        if ($got -ne $gk3Want) { Die "gk3boot.efi 推到设备后 sha256 变了（$got）" }
        Sh "mkdir -p '$EspDir/EFI/gk3boot/$($Script:Gk3Ver)'" | Out-Null
        Install-File "$TmpDir/gk3boot.efi" "$EspDir/$($Script:Gk3Esp)" $gk3Want "EFI/gk3boot/$($Script:Gk3Ver)/gk3boot.efi"
        Say '已写入（先写 .new 再换名），回读 sha256 一致'
    }

    # ── 条目 ──
    Step '条目'
    if ($entryNow -eq $entrySha) {
        Say '内容没变（sha256 一致），跳过'
    }
    else {
        Push-File $tmpEntry "$TmpDir/new.conf"
        Need-Mounted 'rw'
        Install-File "$TmpDir/new.conf" "$EspDir/$EntryEsp" $entrySha $EntryEsp
        Say '已写入（先写 .new 再换名），回读 sha256 一致'
    }

    Step 'ESP 上现在的状态'
    Write-Host ((Sh "sed 's/^/  /' $EspDir/$EntryEsp").TrimEnd())
    Sh @"
for f in $EspDir/$RamdiskEsp $EspDir/$($Script:Gk3Esp); do
  [ -f `$f ] && ls -l `$f | awk '{printf "  %s  %s 字节\n", `$NF, `$5}'
done; true
"@ | Write-Host
    $left = ShTrim "df -k $EspDir | tail -1"
    $p3 = ($left -split '\s+') | Where-Object { $_ -ne '' }
    if ($p3.Count -ge 4) { Say "ESP 剩余 $($p3[3]) KiB" }
    Umount-Efivars
    Sh "rm -rf $TmpDir" | Out-Null
}

Remove-Item -LiteralPath $tmpEntry -Force -ErrorAction SilentlyContinue

Write-Host ''
if ($Script:DryRun) {
    Write-Host '✓ 演练完成，什么都没写。上面就是要写入的条目。'
}
else {
    Write-Host '✓ 装好了。loader.conf 没动 —— 平时开机仍然进 Android。'
}
Write-Host '  马上进 OrangeFox：deploy.ps1 --boot   然后自己重启（确认现场有人能按电源键）'
Write-Host '  不想留了：        deploy.ps1 --remove'
Cleanup
exit 0
