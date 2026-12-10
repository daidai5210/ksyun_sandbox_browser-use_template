/**
 * mcp-auth.js — Playwright MCP 鉴权代理
 * URL 路径带 Key 鉴权: http://host:8931/<KEY>/mcp
 * 无 Key 或 Key 错误返回 403，Key 正确则转发到 127.0.0.1:8932
 * 支持 SSE / streamable HTTP 长连接
 */
const http = require('http');

const LISTEN_PORT = parseInt(process.env.MCP_LISTEN_PORT || '8931', 10);
const TARGET_HOST = '127.0.0.1';
const TARGET_PORT = parseInt(process.env.MCP_TARGET_PORT || '8932', 10);
const ACCESS_KEY = process.env.ACCESS_KEY || '';

function checkKey(url) {
  // 方式 A: /<KEY>/mcp
  const pathMatch = url.match(/^\/([^/?]+)(\/.*)?(\?.*)?$/);
  if (pathMatch && pathMatch[1] === ACCESS_KEY) {
    return (pathMatch[2] || '/') + (pathMatch[3] || '');
  }
  // 方式 B: /mcp?key=<KEY>（正确处理多查询参数）
  const qIdx = url.indexOf('?');
  if (qIdx >= 0) {
    const pathPart = url.slice(0, qIdx);
    const queryPart = url.slice(qIdx + 1);
    const params = new URLSearchParams(queryPart);
    if (params.get('key') === ACCESS_KEY) {
      params.delete('key');
      const qs = params.toString();
      return qs ? `${pathPart}?${qs}` : (pathPart || '/');
    }
  }
  return null;
}

const server = http.createServer((req, res) => {
  const path = checkKey(req.url);
  if (path === null) {
    res.writeHead(403, { 'Content-Type': 'text/plain' });
    return res.end('Forbidden: invalid key');
  }

  const proxyReq = http.request({
    host: TARGET_HOST, port: TARGET_PORT,
    method: req.method, path: path,
    headers: { ...req.headers, host: `${TARGET_HOST}:${TARGET_PORT}` },
  }, (proxyRes) => {
    res.writeHead(proxyRes.statusCode, proxyRes.headers);
    proxyRes.pipe(res);
  });
  proxyReq.on('error', () => { res.writeHead(502); res.end('Bad Gateway'); });
  req.pipe(proxyReq);
});

// WebSocket 升级（streamable HTTP 可能用到）
server.on('upgrade', (req, socket, head) => {
  const path = checkKey(req.url);
  if (path === null) {
    socket.write('HTTP/1.1 403 Forbidden\r\n\r\n');
    return socket.destroy();
  }
  const net = require('net');
  const target = net.createConnection(TARGET_PORT, TARGET_HOST, () => {
    const headers = Object.entries(req.headers)
      .map(([k, v]) => `${k}: ${v}`).join('\r\n');
    target.write(`${req.method} ${path} HTTP/1.1\r\n${headers}\r\n\r\n`);
    if (head && head.length) target.write(head);
    socket.pipe(target);
    target.pipe(socket);
  });
  target.on('error', () => socket.destroy());
  socket.on('error', () => target.destroy());
  socket.on('close', () => target.destroy());
});

server.listen(LISTEN_PORT, '0.0.0.0', () => {
  console.log(`[mcp-auth] 0.0.0.0:${LISTEN_PORT} -> ${TARGET_HOST}:${TARGET_PORT} (URL key auth)`);
});