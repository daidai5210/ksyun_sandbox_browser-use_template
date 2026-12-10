/**
 * websockify.js — noVNC 静态页 + VNC WebSocket 转发（无 Nginx）
 *
 * 鉴权只有一种方式：URL 路径首段必须是 ACCESS_KEY
 *   入口  http://host:6080/<KEY>/          → 302 到 vnc.html，path 指向 /<KEY>/websockify
 *   WS    ws://host:6080/<KEY>/websockify  → 转发到 TigerVNC 127.0.0.1:5900
 *   其他任何 WS 路径                        → 403
 *
 * 静态文件（vnc.html / core/*.js / *.css）不含敏感信息，也不构成控制能力，
 * 免鉴权放行以保证页面能正常加载；真正的控制通道只有 VNC WebSocket，必须带 Key。
 */
const net = require('net');
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { WebSocketServer } = require('/usr/local/lib/node_modules/ws');

const LISTEN_PORT = parseInt(process.env.NOVNC_PORT || '6080', 10);
const VNC_HOST = '127.0.0.1';
const VNC_PORT = parseInt(process.env.VNC_PORT || '5900', 10);
const ACCESS_KEY = process.env.ACCESS_KEY || '';
const ROOT = path.resolve('/usr/share/novnc');
const KEY_PREFIX = `/${ACCESS_KEY}`;
const WS_PATH = '/websockify';
const MAX_BUFFERED = 4 * 1024 * 1024;

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
  '.ttf': 'font/ttf',
  '.woff': 'font/woff',
  '.woff2': 'font/woff2',
};

function safeEqual(a, b) {
  const ba = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  return ba.length === bb.length && crypto.timingSafeEqual(ba, bb);
}

function decodePath(rawPath) {
  try {
    return decodeURIComponent(rawPath);
  } catch {
    return null;
  }
}

function send(res, code, headers, body) {
  res.writeHead(code, { 'Cache-Control': 'no-store', 'Referrer-Policy': 'no-referrer', ...headers });
  res.end(body);
}

function isKeyedEntry(pathname) {
  if (!safeEqual(pathname.slice(0, KEY_PREFIX.length), KEY_PREFIX)) return false;
  const sub = pathname.slice(KEY_PREFIX.length);
  return sub === '' || sub === '/' || sub === '/vnc.html' || sub === '/index.html';
}

const httpServer = http.createServer((req, res) => {
  const rawUrl = req.url || '/';
  const qIdx = rawUrl.indexOf('?');
  const pathname = decodePath((qIdx >= 0 ? rawUrl.slice(0, qIdx) : rawUrl) || '/');
  if (pathname === null) return send(res, 400, {}, 'Bad Request');

  // ---- 带 Key 的入口：302 到 vnc.html，并把 WS 路径指向 /<KEY>/websockify ----
  if (isKeyedEntry(pathname)) {
    const loc = `/vnc.html?autoconnect=true&path=${encodeURIComponent(ACCESS_KEY + WS_PATH)}`;
    return send(res, 302, { Location: loc }, '');
  }

  // ---- 根路径：没有 Key 就没有控制能力，给出明确提示而不是让人对着报错猜 ----
  if (pathname === '/') {
    return send(res, 401, { 'Content-Type': 'text/plain; charset=utf-8' },
      '需要 Key：请访问 /<KEY>/ 打开 noVNC 桌面');
  }

  // ---- 静态文件（免鉴权）----
  // /index.html 直接映射到 vnc.html，不依赖镜像里的符号链接：
  // legacy builder 对 COPY --from=builder 的缓存失效判断不可靠，符号链接可能残留为断链。
  const rel = pathname === '/index.html' ? '/vnc.html' : pathname;
  const filePath = path.resolve(ROOT, '.' + (rel === '/' ? '/vnc.html' : rel));
  if (filePath !== ROOT && !filePath.startsWith(ROOT + path.sep)) {
    return send(res, 403, { 'Content-Type': 'text/plain; charset=utf-8' }, 'Forbidden');
  }
  fs.readFile(filePath, (err, data) => {
    if (err) return send(res, 404, { 'Content-Type': 'text/plain; charset=utf-8' }, 'Not Found');
    const type = MIME[path.extname(filePath).toLowerCase()] || 'application/octet-stream';
    send(res, 200, { 'Content-Type': type, 'Cache-Control': 'no-cache' }, data);
  });
});

const wss = new WebSocketServer({
  noServer: true,
  handleProtocols: (protocols) => (protocols.has('binary') ? 'binary' : false),
});

// ---- WS 升级：唯一控制通道，路径必须是 /<KEY>/websockify ----
httpServer.on('upgrade', (req, socket, head) => {
  const pathname = decodePath((req.url || '').split('?')[0]);
  if (pathname === null || !safeEqual(pathname, KEY_PREFIX + WS_PATH)) {
    socket.write('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
    return socket.destroy();
  }
  wss.handleUpgrade(req, socket, head, (ws) => wss.emit('connection', ws));
});

wss.on('connection', (ws) => {
  ws.isAlive = true;
  ws.on('pong', () => { ws.isAlive = true; });

  const target = net.createConnection(VNC_PORT, VNC_HOST);

  // 背压：客户端消费慢于 VNC 产出时暂停上游，防止大分辨率画面把内存吃爆
  target.on('data', (data) => {
    if (ws.readyState !== ws.OPEN) return;
    ws.send(data, { binary: true });
    if (ws.bufferedAmount > MAX_BUFFERED) {
      target.pause();
      const drain = setInterval(() => {
        if (ws.readyState !== ws.OPEN || target.destroyed) return clearInterval(drain);
        if (ws.bufferedAmount < MAX_BUFFERED / 2) {
          clearInterval(drain);
          target.resume();
        }
      }, 50);
    }
  });

  ws.on('message', (data) => {
    if (!target.destroyed) target.write(data);
  });

  const cleanup = () => {
    if (!target.destroyed) target.destroy();
    if (ws.readyState === ws.OPEN) ws.close();
  };
  target.on('end', cleanup);
  target.on('error', cleanup);
  ws.on('close', cleanup);
  ws.on('error', cleanup);
});

const heartbeat = setInterval(() => {
  wss.clients.forEach((ws) => {
    if (!ws.isAlive) return ws.terminate();
    ws.isAlive = false;
    ws.ping();
  });
}, 30000);
wss.on('close', () => clearInterval(heartbeat));

httpServer.listen(LISTEN_PORT, '0.0.0.0', () => {
  console.log(`[websockify] :${LISTEN_PORT} (noVNC static + VNC ws -> ${VNC_HOST}:${VNC_PORT}, `
    + 'ws 需 /<KEY>/websockify)');
});
