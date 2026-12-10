/**
 * auth-proxy.js — 统一鉴权代理（CDP / MCP 共用，无 Nginx）
 *
 * 鉴权只有一种方式：URL 路径首段必须是 ACCESS_KEY
 *   CDP  http://host:9222/<KEY>/json/version
 *   MCP  http://host:8931/<KEY>/mcp
 *   WS   ws://host:9222/<KEY>/devtools/browser/<id>
 *
 * 为什么不用 Header：Playwright connect_over_cdp() 和 MCP 客户端都只接受 URL，
 * 无法注入自定义请求头；路径式是唯一能同时覆盖 HTTP 请求和 WS 握手的方案。
 *
 * 环境变量：
 *   PROXY_LISTEN_PORT     监听端口（9222 / 8931）
 *   PROXY_TARGET_PORT     上游端口（9223 chromium / 8932 playwright-mcp）
 *   PROXY_REWRITE_CDP_WS  =1 时重写 JSON 里的 webSocketDebuggerUrl（仅 CDP 需要）
 *   ACCESS_KEY            8-128 位 [A-Za-z0-9._~-]
 */
const net = require('net');
const http = require('http');
const crypto = require('crypto');

const LISTEN_PORT = parseInt(process.env.PROXY_LISTEN_PORT || '9222', 10);
const TARGET_PORT = parseInt(process.env.PROXY_TARGET_PORT || '9223', 10);
const REWRITE_CDP_WS = process.env.PROXY_REWRITE_CDP_WS === '1';
const ACCESS_KEY = process.env.ACCESS_KEY || '';
const TARGET_HOST = '127.0.0.1';

const MAX_BODY = 2 * 1024 * 1024;   // 请求体上限，防滥用（CDP/MCP 请求都很小）
const UPSTREAM_TIMEOUT = 60000;     // 仅约束「上游响应头到达前」，避免半开连接堆积

if (!/^[A-Za-z0-9._~-]{8,128}$/.test(ACCESS_KEY)) {
  console.error('[auth-proxy] FATAL: ACCESS_KEY 必须是 8-128 位 [A-Za-z0-9._~-]');
  process.exit(1);
}

function safeEqual(a, b) {
  const ba = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  return ba.length === bb.length && crypto.timingSafeEqual(ba, bb);
}

/**
 * 剥离平台网关的 access_token，其余查询参数原样保留（不重新编码）。
 * Chrome CDP 和 playwright-mcp 都不认 access_token，必须在转发前去掉。
 */
function splitQuery(query) {
  let accessToken = null;
  const kept = [];
  for (const pair of query.split('&')) {
    if (!pair) continue;
    const eq = pair.indexOf('=');
    const name = eq >= 0 ? pair.slice(0, eq) : pair;
    if (name === 'access_token') {
      if (accessToken === null) accessToken = eq >= 0 ? pair.slice(eq + 1) : '';
      continue;
    }
    kept.push(pair);
  }
  return { query: kept.join('&'), accessToken };
}

/**
 * 校验路径首段是否为 Key。
 * @returns {{path: string, accessToken: string|null}|null} 转发路径，鉴权失败返回 null
 */
function authorize(url) {
  const qIdx = url.indexOf('?');
  const rawPath = qIdx >= 0 ? url.slice(0, qIdx) : url;
  const { query, accessToken } = splitQuery(qIdx >= 0 ? url.slice(qIdx + 1) : '');

  const segs = rawPath.split('/');
  if (segs.length < 2) return null;

  let first;
  try {
    first = decodeURIComponent(segs[1]);
  } catch {
    return null;
  }
  if (!safeEqual(first, ACCESS_KEY)) return null;

  const rest = '/' + segs.slice(2).join('/');
  return { path: rest + (query ? '?' + query : ''), accessToken };
}

/**
 * 外部访问是否走 HTTPS，决定重写出的 WS 地址用 ws:// 还是 wss://
 * 优先级：CDP_WS_PROTO > x-forwarded-proto > TLS 直连 > 默认 wss
 */
function detectWsProtocol(req) {
  const override = process.env.CDP_WS_PROTO;
  if (override === 'ws' || override === 'wss') return override;

  const fwd = (req.headers['x-forwarded-proto'] || '').toLowerCase();
  if (fwd === 'https' || fwd === 'wss') return 'wss';
  if (fwd === 'http' || fwd === 'ws') return 'ws';

  if (req.socket && req.socket.encrypted) return 'wss';
  return 'wss';
}

/**
 * 把 Chrome 返回的内网 webSocketDebuggerUrl 改写成外部可达地址：
 *   ws://127.0.0.1:9223/devtools/... → [wss|ws]://<Host>/<KEY>/devtools/...
 * 并把 access_token 拼回 query，供平台网关对 WS 握手鉴权。
 */
function rewriteCdpWs(body, hostHeader, wsProto, accessToken) {
  const internal = `ws://${TARGET_HOST}:${TARGET_PORT}/`;
  const external = `${wsProto}://${hostHeader}/${ACCESS_KEY}/`;
  const suffix = accessToken ? `?access_token=${accessToken}` : '';
  const swap = (u) => (typeof u === 'string' && u.startsWith(internal)
    ? external + u.slice(internal.length) + suffix
    : u);

  try {
    const data = JSON.parse(body);
    for (const item of Array.isArray(data) ? data : [data]) {
      if (item && typeof item === 'object' && typeof item.webSocketDebuggerUrl === 'string') {
        item.webSocketDebuggerUrl = swap(item.webSocketDebuggerUrl);
      }
    }
    return JSON.stringify(data);
  } catch {
    return body.split(internal).join(external);
  }
}

function deny(res) {
  res.writeHead(403, {
    'Content-Type': 'text/plain; charset=utf-8',
    'Cache-Control': 'no-store',
    'Referrer-Policy': 'no-referrer',
  });
  res.end('Forbidden');
}

function fail(res, code, text) {
  if (!res.headersSent) res.writeHead(code, { 'Content-Type': 'text/plain; charset=utf-8' });
  res.end(text);
}

const server = http.createServer((req, res) => {
  const auth = authorize(req.url || '/');
  if (!auth) return deny(res);

  const upstream = http.request({
    host: TARGET_HOST,
    port: TARGET_PORT,
    method: req.method,
    path: auth.path,
    headers: { ...req.headers, host: `${TARGET_HOST}:${TARGET_PORT}` },
  }, (upRes) => {
    // 响应已开始（可能是 MCP 的 SSE 长连接），不能再按空闲超时掐断
    upstream.setTimeout(0);

    const ctype = upRes.headers['content-type'] || '';
    if (!REWRITE_CDP_WS || !ctype.includes('application/json')) {
      res.writeHead(upRes.statusCode, upRes.headers);
      return upRes.pipe(res);
    }
    const chunks = [];
    upRes.on('data', (c) => chunks.push(c));
    upRes.on('end', () => {
      const hostHeader = req.headers.host || `${req.socket.remoteAddress}:${LISTEN_PORT}`;
      const body = rewriteCdpWs(
        Buffer.concat(chunks).toString('utf8'),
        hostHeader,
        detectWsProtocol(req),
        auth.accessToken,
      );
      res.writeHead(upRes.statusCode, { ...upRes.headers, 'content-length': Buffer.byteLength(body) });
      res.end(body);
    });
  });

  upstream.setTimeout(UPSTREAM_TIMEOUT, () => {
    upstream.destroy();
    fail(res, 504, 'Gateway Timeout');
  });
  upstream.on('error', () => fail(res, 502, 'Bad Gateway'));

  let sent = 0;
  req.on('data', (c) => {
    sent += c.length;
    if (sent > MAX_BODY) { req.destroy(); upstream.destroy(); }
  });
  req.pipe(upstream);
});

// WebSocket 升级：CDP 调试通道 / MCP streamable HTTP 都可能用到
server.on('upgrade', (req, socket, head) => {
  const auth = authorize(req.url || '/');
  if (!auth) {
    socket.write('HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n');
    return socket.destroy();
  }
  const target = net.createConnection(TARGET_PORT, TARGET_HOST, () => {
    const lines = [`${req.method} ${auth.path} HTTP/1.1`];
    for (const [k, v] of Object.entries(req.headers)) {
      for (const one of Array.isArray(v) ? v : [v]) lines.push(`${k}: ${one}`);
    }
    target.write(`${lines.join('\r\n')}\r\n\r\n`);
    if (head && head.length) target.write(head);
    socket.pipe(target);
    target.pipe(socket);
  });
  target.on('error', () => socket.destroy());
  socket.on('error', () => target.destroy());
  socket.on('close', () => target.destroy());
});

server.listen(LISTEN_PORT, '0.0.0.0', () => {
  console.log(`[auth-proxy] :${LISTEN_PORT} -> ${TARGET_HOST}:${TARGET_PORT} `
    + `(path-key auth, cdp-ws-rewrite=${REWRITE_CDP_WS})`);
});
