/**
 * auth-proxy.js — 统一鉴权代理（CDP / MCP 共用，无 Nginx）
 *
 * 由 cdp-auth.js 与 mcp-auth.js 合并而来，行为保持不变：
 *   鉴权方式 A. URL 路径带 Key: http://host:9222/<KEY>/json/version
 *   鉴权方式 B. Query 带 Key:   http://host:9222/json/version?key=<KEY>
 *
 * 响应重写（仅 PROXY_REWRITE_CDP_WS=1 时）：
 *   将 JSON 中的 webSocketDebuggerUrl 从 127.0.0.1:<target> 改写为
 *   <Host>/<KEY>/devtools/...，确保 Playwright 能正确连接。
 *   HTTPS 环境下自动使用 wss:// 协议，并保留 access_token 查询参数。
 *
 * 环境变量：
 *   PROXY_LISTEN_PORT     监听端口（9222 / 8931）
 *   PROXY_TARGET_PORT     上游端口（9223 chromium / 8932 playwright-mcp）
 *   PROXY_REWRITE_CDP_WS  =1 时重写 JSON 里的 webSocketDebuggerUrl（仅 CDP 需要）
 *   ACCESS_KEY            鉴权 Key
 */
const net = require('net');
const http = require('http');

const LISTEN_PORT = parseInt(process.env.PROXY_LISTEN_PORT || '9222', 10);
const TARGET_HOST = '127.0.0.1';
const TARGET_PORT = parseInt(process.env.PROXY_TARGET_PORT || '9223', 10);
const REWRITE_CDP_WS = process.env.PROXY_REWRITE_CDP_WS === '1';
const ACCESS_KEY = process.env.ACCESS_KEY || '';

/**
 * 解析 URL，返回转发路径，或 null 表示鉴权失败。
 * 转发前会剔除 key / access_token 等平台网关参数，上游不需要它们。
 */
function checkKey(url) {
  const qIdx = url.indexOf('?');
  const pathPart = qIdx >= 0 ? url.slice(0, qIdx) : url;
  const queryPart = qIdx >= 0 ? url.slice(qIdx + 1) : '';

  // 先尝试 query-key: ?key=<KEY>（正确处理多查询参数）
  if (queryPart) {
    const params = new URLSearchParams(queryPart);
    if (params.get('key') === ACCESS_KEY) {
      params.delete('key');
      params.delete('access_token');
      const qs = params.toString();
      return qs ? `${pathPart}?${qs}` : (pathPart || '/');
    }
  }
  // 再尝试 path-key: /<KEY>/...
  const pathMatch = url.match(/^\/([^/?]+)(\/.*)?(\?.*)?$/);
  if (pathMatch && pathMatch[1] === ACCESS_KEY) {
    const subPath = pathMatch[2] || '/';
    const subQuery = pathMatch[3] || '';
    if (subQuery) {
      const params = new URLSearchParams(subQuery.slice(1));
      params.delete('access_token');
      params.delete('key');
      const qs = params.toString();
      return qs ? `${subPath}?${qs}` : subPath;
    }
    return subPath;
  }
  return null;
}

/**
 * 从请求 URL 中提取 access_token（平台网关鉴权 token）
 */
function extractAccessToken(url) {
  const m = url.match(/[?&]access_token=([^&]+)/);
  return m ? m[1] : null;
}

/**
 * 检测外部访问协议是否为 HTTPS，决定 WebSocket URL 使用 ws:// 还是 wss://
 * 优先级: CDP_WS_PROTO 环境变量 > x-forwarded-proto 头 > TLS 直连 > 默认 wss
 */
function detectWsProtocol(req) {
  const override = process.env.CDP_WS_PROTO;
  if (override === 'wss' || override === 'ws') return override;

  const fwdProto = (req.headers['x-forwarded-proto'] || '').toLowerCase();
  if (fwdProto === 'https' || fwdProto === 'wss') return 'wss';
  if (fwdProto === 'http' || fwdProto === 'ws') return 'ws';

  if (req.socket && req.socket.encrypted) return 'wss';

  // 默认 wss（云端 HTTPS 网关是主流部署方式）
  return 'wss';
}

/**
 * 重写 JSON 响应中的 webSocketDebuggerUrl
 *   - ws://127.0.0.1:<target>/devtools/... → [wss|ws]://<Host>/<KEY>/devtools/...
 *   - HTTPS 环境使用 wss:// 协议
 *   - 追加 access_token 查询参数供平台网关鉴权
 */
function rewriteWsUrl(body, hostHeader, key, wsProto, accessToken) {
  const internal = `ws://${TARGET_HOST}:${TARGET_PORT}/`;
  const external = `${wsProto}://${hostHeader}/${key}/`;
  const tokenSuffix = accessToken ? `?access_token=${accessToken}` : '';

  try {
    const data = JSON.parse(body);
    function fixUrl(url) {
      if (typeof url === 'string' && url.startsWith(internal)) {
        return external + url.slice(internal.length) + tokenSuffix;
      }
      return url;
    }
    function fixItem(item) {
      if (item && typeof item === 'object' && item.webSocketDebuggerUrl) {
        item.webSocketDebuggerUrl = fixUrl(item.webSocketDebuggerUrl);
      }
    }
    if (Array.isArray(data)) {
      data.forEach(fixItem);
    } else {
      fixItem(data);
    }
    return JSON.stringify(data);
  } catch {
    // 非标准 JSON 回退到字符串替换
    return body.split(internal).join(external);
  }
}

const server = http.createServer((req, res) => {
  const forwardPath = checkKey(req.url);
  if (forwardPath === null) {
    res.writeHead(403, { 'Content-Type': 'text/plain' });
    return res.end('Forbidden: invalid key');
  }

  const wsProto = detectWsProtocol(req);
  const accessToken = extractAccessToken(req.url);

  const proxyReq = http.request({
    host: TARGET_HOST, port: TARGET_PORT,
    method: req.method, path: forwardPath,
    headers: { ...req.headers, host: `${TARGET_HOST}:${TARGET_PORT}` },
  }, (proxyRes) => {
    const contentType = proxyRes.headers['content-type'] || '';

    // JSON 响应需要重写 webSocketDebuggerUrl（仅 CDP 代理）
    if (REWRITE_CDP_WS && contentType.includes('application/json')) {
      let body = '';
      proxyRes.on('data', (chunk) => { body += chunk; });
      proxyRes.on('end', () => {
        const hostHeader = req.headers.host || `${req.socket.remoteAddress}:${LISTEN_PORT}`;
        const rewritten = rewriteWsUrl(body, hostHeader, ACCESS_KEY, wsProto, accessToken);

        res.writeHead(proxyRes.statusCode, {
          ...proxyRes.headers,
          'content-length': Buffer.byteLength(rewritten),
        });
        res.end(rewritten);
      });
    } else {
      // 非 JSON 或无需重写，直接透传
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

// WebSocket 升级（CDP 的 WS 调试通道 / MCP streamable HTTP）
server.on('upgrade', (req, socket, head) => {
  const forwardPath = checkKey(req.url);
  if (forwardPath === null) {
    socket.write('HTTP/1.1 403 Forbidden\r\n\r\n');
    return socket.destroy();
  }
  const target = net.createConnection(TARGET_PORT, TARGET_HOST, () => {
    const headers = Object.entries(req.headers)
      .map(([k, v]) => `${k}: ${v}`).join('\r\n');
    target.write(`${req.method} ${forwardPath} HTTP/1.1\r\n${headers}\r\n\r\n`);
    if (head && head.length) target.write(head);
    socket.pipe(target);
    target.pipe(socket);
  });
  target.on('error', () => socket.destroy());
  socket.on('error', () => target.destroy());
  socket.on('close', () => target.destroy());
});

server.listen(LISTEN_PORT, '0.0.0.0', () => {
  console.log(`[auth-proxy] 0.0.0.0:${LISTEN_PORT} -> ${TARGET_HOST}:${TARGET_PORT} `
    + `(URL key auth, ws-url-rewrite=${REWRITE_CDP_WS})`);
});
