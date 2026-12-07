/**
 * tcp-proxy.js — Chromium CDP TCP 代理
 * Chromium 136+ 的 --remote-debugging-address 被限制为 127.0.0.1
 * 本脚本监听 0.0.0.0:9223 并转发到 127.0.0.1:9222
 */
const net = require('net');

const LISTEN_PORT = parseInt(process.env.CDP_LISTEN_PORT || '9223', 10);
const TARGET_HOST = '127.0.0.1';
const TARGET_PORT = parseInt(process.env.CDP_PORT || '9222', 10);

const server = net.createServer((client) => {
  const target = net.createConnection(TARGET_PORT, TARGET_HOST);
  client.pipe(target);
  target.pipe(client);
  client.on('error', () => target.destroy());
  target.on('error', () => client.destroy());
  client.on('close', () => target.destroy());
  target.on('close', () => client.destroy());
});

server.listen(LISTEN_PORT, '0.0.0.0', () => {
  console.log(`[cdp-proxy] 0.0.0.0:${LISTEN_PORT} -> ${TARGET_HOST}:${TARGET_PORT}`);
});