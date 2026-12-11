@echo off
setlocal EnableExtensions
chcp 65001 >nul

title [Colab Tunnel] 8080/18080 ^| 启动中

rem 清理环境变量中的代理与 BUNDLE_* 干扰，避免 colab.exe 被本地代理拦截返回 403
set "HTTP_PROXY="
set "HTTPS_PROXY="
set "ALL_PROXY="
set "WS_PROXY="
set "WSS_PROXY="
set "http_proxy="
set "https_proxy="
set "all_proxy="
set "ws_proxy="
set "wss_proxy="
for /f "tokens=1 delims==" %%V in ('set BUNDLE_ 2^>nul') do set "%%V="
set "NO_PROXY=*"
set "no_proxy=*"
set "COLAB_CLI_REQUEST_TIMEOUT=180"

set "SCRIPT_PATH=%~dp0tunnel-colab-llm.ps1"
if not exist "%SCRIPT_PATH%" (
    echo [错误] 未找到隧道脚本: "%SCRIPT_PATH%"
    pause
    exit /b 1
)

echo ================================================================
echo   Colab 双端口自愈 SSH 隧道（独立终端模式，已脱离 IDE 进程树）
echo   本地端口: 127.0.0.1:8080 ^(llama^) / 127.0.0.1:18080 ^(infernix^)
echo ================================================================
echo.

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT_PATH%" %*
set "EXIT_CODE=%ERRORLEVEL%"

if not "%EXIT_CODE%"=="0" (
    echo.
    echo ================================================================
    echo [异常退出] 隧道脚本已停止，退出码: %EXIT_CODE%
    echo 如提示云端实例已回收，请运行 start-colab-llm.ps1 重新拉起实例。
    echo ================================================================
    pause
)

exit /b %EXIT_CODE%
