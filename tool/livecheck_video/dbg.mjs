// Диагностика сбора ICE-кандидатов Chrome против TURN стенда.
// Запуск: node tool/livecheck_video/dbg.mjs (сервер должен быть поднят).
// Профиль Chrome — в $VV_WORK (по умолчанию /tmp/vv), вне репозитория.
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dirname } from 'node:path';

const here = dirname(fileURLToPath(import.meta.url)); // каталог стенда
const work = process.env.VV_WORK || '/tmp/vv';
const port = 9225;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const http = spawn('python3', ['-m', 'http.server', '18099', '--bind', '127.0.0.1', '--directory', here], { stdio: 'ignore' });
const chrome = spawn('google-chrome', [
  '--headless=new', '--no-sandbox', '--disable-gpu',
  '--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream',
  '--autoplay-policy=no-user-gesture-required',
  '--disable-features=WebRtcHideLocalIpsWithMdns',
  `--remote-debugging-port=${port}`,
  `--user-data-dir=${work}/chrome-profile-dbg`,
  'http://127.0.0.1:18099/harness.html',
], { stdio: 'ignore' });

let wsUrl = null;
for (let i = 0; i < 80 && !wsUrl; i++) {
  try {
    const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
    for (const t of list) {
      if (t.type === 'page' && t.url.includes('harness.html')) { wsUrl = t.webSocketDebuggerUrl; break; }
    }
  } catch (e) {}
  if (!wsUrl) await sleep(250);
}
if (!wsUrl) { console.log('NO CDP target'); process.exit(1); }

const ws = new WebSocket(wsUrl);
let id = 0;
const pending = new Map();
ws.onmessage = (ev) => {
  const m = JSON.parse(ev.data);
  if (typeof m.id === 'number' && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); }
};
await new Promise((res) => { ws.onopen = res; });

const evalJs = (expr) => new Promise((res) => {
  const myId = ++id;
  pending.set(myId, (m) => {
    const r = m.result && m.result.result && m.result.result.value;
    res(r);
  });
  ws.send(JSON.stringify({ id: myId, method: 'Runtime.evaluate', params: {
    expression: `(async () => JSON.stringify(await (${expr})))()`, awaitPromise: true, returnByValue: true } }));
});

console.log('connect:', await evalJs(`harness.connect('ws://127.0.0.1:18080/ws','bob-secret-vv')`));
console.log('gather relay:', await evalJs('harness.debugGather({relay: true, wait: 8000})'));
console.log('gather all:', await evalJs('harness.debugGather({relay: false, wait: 5000})'));

ws.close();
chrome.kill();
http.kill();
process.exit(0);
