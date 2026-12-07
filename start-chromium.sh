#!/usr/bin/env bash
# 等待 X11 socket 就绪后再启动 Chromium
set -e

for i in $(seq 1 50); do
    [ -S "/tmp/.X11-unix/X${DISPLAY#:}" ] && break
    sleep 0.2
done

exec /usr/bin/chromium \
    --no-sandbox \
    --disable-dev-shm-usage \
    --disable-gpu \
    --disable-software-rasterizer \
    --disable-crash-reporter \
    --disk-cache-size=52428800 \
    --no-first-run \
    --disable-infobars \
    --disable-session-crashed-bubble \
    --lang=zh-CN \
    --window-position=0,0 \
    --window-size="${SCREEN_WIDTH:-1920},${SCREEN_HEIGHT:-1080}" \
    --start-maximized \
    --user-data-dir=/root/chromium-profile \
    --remote-debugging-port=9223 \
    about:blank