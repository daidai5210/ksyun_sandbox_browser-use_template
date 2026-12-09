#!/usr/bin/env bash
# XFCE 会话启动包装脚本（由 supervisord 托管）
# 解决间歇性 "Unable to contact settings server" 弹窗与黑屏：
#   1) 等 Xvfb 真正就绪，避免启动顺序竞态
#   2) 清理上一次会话残留的 D-Bus 总线地址（覆盖 autorestart 场景）
#   3) 启动后健康检查：总线未存活或设置服务未就绪则退出非零，
#      由 supervisord autorestart 自动重试，直到会话完整就绪
set -u

DISPLAY="${DISPLAY:-:99}"
export DISPLAY

# 1) 等待 X server 可连接（最多 15 秒）
for _ in $(seq 1 30); do
    xdpyinfo -display "${DISPLAY}" >/dev/null 2>&1 && break
    sleep 0.5
done

# 2) 清理残留的会话总线状态，确保组件只能拿到本次新建的有效地址
unset DBUS_SESSION_BUS_ADDRESS
rm -rf /root/.dbus/session-bus
rm -f /tmp/dbus-*

# 3) 启动 XFCE 会话（dbus-launch 创建全新会话总线）
/usr/bin/dbus-launch --exit-with-session /usr/bin/startxfce4 &
SESSION_PID=$!

# 4) 健康检查（最多 30 秒）：总线 socket 存活 + dbus-daemon 存活 + xfsettingsd 运行
READY=0
for _ in $(seq 1 30); do
    sleep 1
    # 会话进程意外退出：直接交给 supervisord 重试
    if ! kill -0 "${SESSION_PID}" 2>/dev/null; then
        exit 1
    fi
    if ls /tmp/dbus-* >/dev/null 2>&1 \
        && pgrep -x dbus-daemon >/dev/null \
        && pgrep -x xfsettingsd >/dev/null; then
        READY=1
        break
    fi
done

if [ "${READY}" != "1" ]; then
    echo "[start-xfce-session] 健康检查失败：D-Bus 总线或 xfsettingsd 未就绪，终止本次会话并交由 supervisord 重试" >&2
    kill "${SESSION_PID}" 2>/dev/null || true
    pkill -x xfce4-session 2>/dev/null || true
    sleep 1
    exit 1
fi

# 5) 就绪后再稳定观察 3 秒，防止总线"昙花一现"
sleep 3
if ! ls /tmp/dbus-* >/dev/null 2>&1 || ! pgrep -x dbus-daemon >/dev/null; then
    echo "[start-xfce-session] 总线在就绪后消失，终止并交由 supervisord 重试" >&2
    kill "${SESSION_PID}" 2>/dev/null || true
    pkill -x xfce4-session 2>/dev/null || true
    sleep 1
    exit 1
fi

echo "[start-xfce-session] XFCE 会话已就绪（D-Bus 与 xfsettingsd 正常）"
# 主进程等待会话结束，保持与 supervisord 的生命周期绑定
wait "${SESSION_PID}"
