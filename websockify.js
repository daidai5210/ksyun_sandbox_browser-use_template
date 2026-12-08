/**
 * websockify.js — noVNC 静态文件 + WebSocket 转发（无 Nginx）
 *   1. 静态页: /usr/share/novnc (vnc.html 等)
 *   2. WebSocket -> TigerVNC(127.0.0.1:5900)，带背压限流 + 心跳
 *   直接监听 0.0.0.0:6080
 */
const net = require('net');
const http = require('http');
const fs = require('fs');
const path = require('path');
const { WebSocketServer } = require('/usr/local/lib/node_modules/ws');

const WS_PORT = parseInt(process.env.NOVNC_PORT || '6080', 10);
const VNC_HOST = '127.0.0.1';
const VNC_PORT = parseInt(process.env.VNC_PORT || '5900', 10);
const NOVNC_ROOT = '/usr/share/novnc';
const MAX_BUFFERED = 4 * 1024 * 1024;

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript',
  '.css': 'text/css',
  '.json': 'application/json',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
  '.ttf': 'font/ttf',
  '.woff': 'font/woff',
  '.woff2': 'font/woff2',
};

const httpServer = http.createServer((req, res) => {
  const rawUrl = req.url || '/';
  const qIdx = rawUrl.indexOf('?');
  const url = (qIdx >= 0 ? rawUrl.slice(0, qIdx) : rawUrl) || '/';
  const query = qIdx >= 0 ? rawUrl.slice(qIdx + 1) : '';

  // ---- noVNC 自动连接：访问 / 或 /vnc.html 时自动补 autoconnect=true ----
  const isVncPage = (url === '/' || url === '/index.html' || url === '/vnc.html');
  if (isVncPage && !query.includes('autoconnect=true')) {
    const target = (url === '/' ? '/vnc.html' : url) + '?' + (query ? query + '&' : '') + 'autoconnect=true';
    res.writeHead(302, { 'Location': target });
    return res.end();
  }

  let filePath = path.join(NOVNC_ROOT, url === '/' ? '/vnc.html' : url);
  if (!filePath.startsWith(NOVNC_ROOT)) { res.writeHead(403); return res.end('Forbidden'); }
  fs.readFile(filePath, (err, data) => {
    if (err) {
      fs.readFile(path.join(NOVNC_ROOT, 'vnc.html'), (e2, d2) => {
        if (e2) { res.writeHead(404); return res.end('Not Found'); }
        res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
        res.end(d2);
      });
      return;
    }
    res.writeHead(200, { 'Content-Type': MIME[path.extname(filePath)] || 'application/octet-stream' });
    res.end(data);
  });
});

const wss = new WebSocketServer({
  server: httpServer,
  handleProtocols: (protocols) => (protocols.has('binary') ? 'binary' : false),
});

wss.on('connection', (ws) => {
  ws.isAlive = true;
  ws.on('pong', () => { ws.isAlive = true; });

  const target = net.createConnection(VNC_PORT, VNC_HOST);

  target.on('data', (data) => {
    if (ws.readyState !== ws.OPEN) return;
    ws.send(data, { binary: true });
    if (ws.bufferedAmount > MAX_BUFFERED) {
      target.pause();
      const checkDrain = setInterval(() => {
        if (ws.readyState !== ws.OPEN || target.destroyed) {
          clearInterval(checkDrain);
          return;
        }
        if (ws.bufferedAmount < MAX_BUFFERED / 2) {
          clearInterval(checkDrain);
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

httpServer.listen(WS_PORT, '0.0.0.0', () => {
  console.log(`[websockify] http://0.0.0.0:${WS_PORT} (noVNC static + VNC ws -> ${VNC_HOST}:${VNC_PORT})`);
});