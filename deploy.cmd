@echo off
rem ===========================================================================
rem  OrangeFox for gaokun3 —— 一键部署（Windows 双击入口）
rem
rem  双击本文件即可。它只做一件事：找到 Git for Windows 自带的 bash，
rem  把真正的逻辑交给同目录的 deploy.sh。
rem  部署逻辑只有一份（deploy.sh），Linux / macOS 上直接 bash deploy.sh 也能用。
rem
rem  不带参数就是菜单：安装 / 卸载 / 看现状。
rem  也可以直接带参数跑：
rem    deploy.cmd --install     装（先列清单等你确认）
rem    deploy.cmd --status      看现在铺了什么（只读，不改设备）
rem    deploy.cmd --dry-run     演练，打印要写入的条目但不写 ESP
rem    deploy.cmd --remove      撤掉铺过的东西
rem    deploy.cmd --boot        下一次启动进 OrangeFox（不重启）
rem    deploy.cmd --unboot      撤销上一次 --boot
rem    deploy.cmd --overwrite-gk3boot / --keep-gk3boot
rem                              ESP 上的 gk3boot 与仓库不一致时预先表态
rem ===========================================================================
setlocal

set "HERE=%~dp0"
rem 去掉末尾反斜杠，否则后面拼路径会出现双斜杠，bash 也认，但不干净
if "%HERE:~-1%"=="\" set "HERE=%HERE:~0,-1%"

rem ── 找 bash ───────────────────────────────────────────────────────────────
rem 优先用 git 自带的 bash：它一定带 curl / sha256sum / sed / awk 这些，
rem 而 PATH 里可能还有别的 sh（比如 WSL 的、或者 busybox 的），行为不一样。
set "BASH="
for %%B in (
    "%ProgramFiles%\Git\bin\bash.exe"
    "%ProgramFiles%\Git\usr\bin\bash.exe"
    "%ProgramFiles(x86)%\Git\bin\bash.exe"
    "%LOCALAPPDATA%\Programs\Git\bin\bash.exe"
    "%USERPROFILE%\scoop\apps\git\current\bin\bash.exe"
) do (
    if exist %%B (
        set "BASH=%%~B"
        goto :found
    )
)

rem 退化：PATH 里的 bash（可能来自 Cygwin/MSYS2/WSL，不保证能跑，但比直接失败好）
for %%B in (bash.exe) do (
    if not "%%~$PATH:B"=="" set "BASH=%%~$PATH:B"
)
if defined BASH goto :found

echo.
echo   ✗ 找不到 bash。
echo.
echo   这个脚本靠 Git for Windows 自带的 bash 干活，但没在常见位置找到它。
echo   装一个 Git for Windows 就行：https://git-scm.com/download/win
echo   安装时保持默认选项即可，不需要改 PATH。
echo.
pause
exit /b 1

:found
echo.
echo   使用 bash: %BASH%
echo.

rem ── 交给 deploy.sh ────────────────────────────────────────────────────────
rem 不传参数时 deploy.sh 会自己进交互确认（列出要做什么，等你敲 y）。
rem 传 --status 之类的就直接执行对应动作。
"%BASH%" --noprofile --norc "%HERE%\deploy.sh" %*
set "RC=%ERRORLEVEL%"

echo.
if not "%RC%"=="0" (
    echo   脚本以 %RC% 退出。
) else (
    echo   完成。
)
rem 双击运行时窗口会立刻关掉，看不到输出；pause 让人有机会读完。
rem 从命令行带参数调用时也 pause 有点烦，但只在交互式控制台才等。
echo %CMDCMDLINE% | findstr /i /c:"%~nx0" >nul && pause

exit /b %RC%
