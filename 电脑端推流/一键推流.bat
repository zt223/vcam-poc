@echo off
chcp 936 >nul 2>&1
cd /d "%~dp0"
title 虚拟摄像头 POC - HLS 推流服务

set "FFMPEG=E:\无人直播工具包\StreamCap_0.0.1_Win_x64\ffmpeg\ffmpeg.exe"
set "PYTHON=C:\Users\Administrator\.workbuddy\binaries\python\versions\3.13.12\python.exe"
set "PORT=8080"
set "SRC=%~dp0素材.mp4"

echo.
echo  ============================================================
echo   自研虚拟摄像头 - 电脑端推流
echo  ============================================================
echo.

if not exist "%FFMPEG%" (
  echo  [错误] 找不到 FFmpeg: %FFMPEG%
  echo  请编辑本脚本顶部 FFMPEG 路径, 指向你的 ffmpeg.exe
  pause ^& exit /b 1
)
if not exist "%PYTHON%" (
  echo  [错误] 找不到 Python: %PYTHON%
  echo  请编辑本脚本顶部 PYTHON 路径
  pause ^& exit /b 1
)
if not exist "%SRC%" (
  echo  [错误] 找不到素材视频: %SRC%
  echo  请把要循环播放的视频改名为 素材.mp4 放到本目录
  pause ^& exit /b 1
)

if not exist "%~dp0hls" mkdir "%~dp0hls"

:: 取本机局域网 IP
set "IP=192.168.1.8"
for /f "tokens=2 delims=:" %%a in ('ipconfig ^| findstr /c:"IPv4"') do (
  set "TMPIP=%%a"
)
set "TMPIP=%TMPIP: =%"
if not "%TMPIP%"=="" set "IP=%TMPIP%"

echo  本机局域网 IP : %IP%
echo  推流地址      : http://%IP%:%PORT%/live.m3u8
echo.
echo  【下一步】把这个地址填进手机 vcam_config.plist 的 stream_url
echo  手机和电脑要在同一个 WiFi 下
echo.
echo  按 Ctrl+C 或关闭窗口停止。两个窗口都要保持打开。
echo.

:: 启动 HTTP 服务(独立窗口)
start "HLS服务-勿关" "%PYTHON%" "%~dp0serve_hls.py"

:: 当前窗口跑 FFmpeg 循环推 HLS 分片
set "VCAM_PORT=%PORT%"
"%FFMPEG%" -y -re -stream_loop -1 -i "%SRC%" ^
  -c:v libx264 -preset veryfast -b:v 1500k -g 30 -keyint_min 30 ^
  -vf "scale=720:1280:force_original_aspect_ratio=decrease,pad=720:1280:(ow-iw)/2:(oh-ih)/2,format=yuv420p" ^
  -c:a aac -b:a 64k ^
  -f hls -hls_time 2 -hls_list_size 3 -hls_flags delete_segments ^
  "%~dp0hls\live.m3u8"

echo.
echo  [推流已停止]
taskkill /FI "WINDOWTITLE eq HLS服务-勿关" /F >nul 2>&1
pause
