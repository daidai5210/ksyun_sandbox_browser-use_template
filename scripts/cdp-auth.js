/**
 * cdp-auth.js — CDP 鉴权代理（无 Nginx）
 *
 * 鉴权方式：
 *   A. URL 路径带 Key: http://host:9222/<KEY>/json/version
 *   B. Query 带 Key:   http://host:9222/json/version?key=<KEY>
 *
 * 响应重写：
 *   将 JSON 中的 webSocketDebuggerUrl 从 127.0.0.1:9223 改写为
 *   <Host>:<port>/<KEY>/devtools/...，确保 Playwright 能正确连接。
 */
const net = require('net');
const http = require('http');

const LISTEN_PORT = parseInt(process.env.CDP_LISTEN_PORT || '9222', 10);
const TARGET_HOST = '127.0.0.1';
const TARGET_PORT = parseInt(process.env.CDP_TARGET_PORT || '9223', 10);
const ACCESS_KEY = process.env.ACCESS_KEY || '';

/**
 * 解析 URL，返回转发路径，或 null 表示鉴权失败
 */
function checkKey(url) {
  // 先尝试 query-key: ?key=<KEY>
  const qsMatch = url.match(/[?&]key=([^&]+)/);
  if (qsMatch && qsMatch[1] === ACCESS_KEY) {
    // 去掉 key 参数，保留完整路径
    return url.replace(/[?&]key=[^&]+/, '').replace(/\?$/, '') || '/';
  }
  // 再尝试 path-key: /<KEY>/...
  const pathMatch = url.match(/^\/([^/?]+)(\/.*)?(\?.*)?$/);
  if (pathMatch && pathMatch[1] === ACCESS_KEY) {
    return (pathMatch[2] || '/') + (pathMatch[3] || '');
  }
  return null;
}

/**
 * 重写 JSON 响应中的 webSocketDebuggerUrl
 * 将 ws://127.0.0.1:9223/devtools/... 改写为 ws://<Host>/<KEY>/devtools/...
 */
function rewriteWsUrl(body, hostHeader, key) {
  const internal = `ws://${TARGET_HOST}:${TARGET_PORT}/`;
  const external = `ws://${hostHeader}/${key}/`;
  return body.split(internal).join(external);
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
    const contentType = proxyRes.headers['content-type'] || '';

    // JSON 响应需要重写 webSocketDebuggerUrl
    if (contentType.includes('application/json')) {
      let body = '';
      proxyRes.on('data', (chunk) => { body += chunk; });
      proxyRes.on('end', () => {
        // 提取当前访问用的 Key（从原始 URL）
        const keyMatch = req.url.match(/^\/([^/?]+)/);
        const key = keyMatch && keyMatch[1] === ACCESS_KEY
          ? ACCESS_KEY
          : ACCESS_KEY;
        const hostHeader = req.headers.host || `${req.socket.remoteAddress}:${LISTEN_PORT}`;
        const rewritten = rewriteWsUrl(body, hostHeader, key);

        res.writeHead(proxyRes.statusCode, {
          ...proxyRes.headers,
          'content-length': Buffer.byteLength(rewritten),
        });
        res.end(rewritten);
      });
    } else {
      // 非 JSON 直接透传
      res.writeHead(proxyRes.statusCode, proxyRes.headers);
      proxyRes.pipe(res);
    }
  });

  proxyReq.on('error', () => {
    if (!res.headersSent) { res.writeHead(502); }
    res.end('Bad Gateway');
  });
  req.pipe(proxyReq);
});

// WebSocket 升级（CDP 的 WS 调试通道）
server.on('upgrade', (req, socket, head) => {
  const path = checkKey(req.url);
  if (path === null) {
    socket.write('HTTP/1.1 403 Forbidden\r\n\r\n');
    return socket.destroy();
  }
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
  console.log(`[cdp-auth] 0.0.0.0:${LISTEN_PORT} -> ${TARGET_HOST}:${TARGET_PORT} (URL key auth + WS URL rewrite)`);
});