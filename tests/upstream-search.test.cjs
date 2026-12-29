'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const net = require('node:net');
const http = require('node:http');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { setTimeout: delay } = require('node:timers/promises');

const root = path.resolve(__dirname, '..');
const entry = path.join(root, 'vendor/kimi-code/package/dist/main.mjs');
const available = fs.existsSync(entry);
if (!available && process.env.KIMI_REQUIRE_UPSTREAM === '1') throw new Error('请先获取已锁定的官方 Kimi 包');
const version = /^KIMI_CODE_VERSION=(.+)$/m.exec(fs.readFileSync(path.join(root, 'scripts/versions.env'), 'utf8'))[1];

async function freePort() {
  const socket = net.createServer();
  socket.listen(0, '127.0.0.1');
  await once(socket, 'listening');
  const { port } = socket.address();
  await new Promise(resolve => socket.close(resolve));
  return port;
}

// 使用与 ArkTS 一致的启动参数、独立的 HOME 和空项目，避免接触开发机自己的会话、环境凭据或服务。
async function withServer(home, project, verify) {
  const port = await freePort();
  const origin = 'http://127.0.0.1:' + port;
  const child = spawn(process.execPath, [
    '--require', path.join(root, 'runtime/ohos-preload.cjs'), entry, 'web', '--no-open',
    '--port', String(port), '--web-title', 'Kimi Code'
  ], {
    cwd: project,
    env: {
      PATH: process.env.PATH, HOME: home, TMPDIR: home, XDG_CACHE_HOME: home,
      LANG: 'zh_CN.UTF-8', NODE_ENV: 'production', KIMI_HMOS_SHELL: '1',
      KIMI_DISABLE_TELEMETRY: '1', KIMI_CODE_NO_AUTO_UPDATE: '1'
    },
    // CLI 的启动输出含 token，禁止写入 CI 日志。
    stdio: 'ignore'
  });
  const exited = once(child, 'exit');
  const get = (url, options = {}) => fetch(origin + url, {
    signal: AbortSignal.timeout(5000), redirect: 'error', ...options
  });
  try {
    const deadline = Date.now() + 20000;
    const tokenPath = path.join(home, '.kimi-code/server.token');
    for (;;) {
      if (child.exitCode !== null || child.signalCode) throw new Error('Kimi 服务意外退出');
      if (Date.now() >= deadline) throw new Error('Kimi 服务启动超时');
      if (fs.existsSync(tokenPath) && (await get('/api/v1/healthz').catch(() => null))?.ok) break;
      await delay(100);
    }
    const token = fs.readFileSync(tokenPath, 'utf8').trim();
    assert.ok(token.length > 0);
    const api = async (url, body) => {
      const response = await get('/api/v1/' + url, {
        headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
        ...(body ? { method: 'POST', body: JSON.stringify(body) } : {})
      });
      assert.equal(response.status, 200, url);
      const value = await response.json();
      assert.equal(value.code, 0, url + ' ' + value.msg);
      return value.data;
    };
    await verify(get, api);
  } finally {
    child.kill('SIGTERM');
    const force = setTimeout(() => child.kill('SIGKILL'), 5000);
    try { await exited; } finally { clearTimeout(force); }
  }
}

test('pinned CLI serves its Web assets, authenticates and finds saved sessions after a restart',
  { skip: !available, timeout: 75000 }, async t => {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), 'kimi-hmos-web-'));
    t.after(() => fs.rmSync(home, { recursive: true, force: true }));
    const project = path.join(home, '鸿蒙 project');
    fs.mkdirSync(project);
    let id;
    for (let pass = 0; pass < 2; pass++) {
      await withServer(home, project, async (get, api) => {
        const meta = await api('meta');
        assert.equal(meta.server_version, version);
        assert.equal(meta.web_title, 'Kimi Code');
        assert.equal(meta.dangerous_bypass_auth, false);
        assert.equal(meta.capabilities.websocket, true);
        const denied = await get('/api/v1/sessions');
        assert.ok(denied.status === 401 || denied.status === 403 ||
          (denied.status === 200 && Number((await denied.json()).code) > 0));
        const page = await get('/');
        assert.equal(page.status, 200);
        const html = await page.text();
        const urls = [...html.matchAll(/(?:src|href)="(\/[^"]+)"/g)].map(m => m[1]);
        assert.ok(urls.includes('/boot.js'));
        assert.ok(urls.some(url => url.startsWith('/assets/') && url.endsWith('.js')));
        for (const url of urls) {
          const response = await get(url);
          assert.equal(response.status, 200, url);
          assert.deepEqual(Buffer.from(await response.arrayBuffer()),
            fs.readFileSync(path.join(path.dirname(entry), '../web-dist', url)), url);
        }
        if (!pass) {
          id = (await api('sessions', { workspace_root: project, title: 'Cobalt 灯塔' })).id;
          assert.ok(id);
          await api('sessions', { workspace_root: project, title: 'Unrelated' });
        }
        for (const term of ['cobalt', '灯塔']) {
          const found = await api('sessions?query=' + encodeURIComponent(term));
          assert.deepEqual(found.items.map(item => item.id), [id]);
        }
        assert.equal((await api('sessions/' + id)).title, 'Cobalt 灯塔');
        assert.deepEqual((await api('sessions?query=missing-fixture')).items, []);
      });
    }
  });

// 只在测试机回环地址给出确定的两次模型响应。命令固定、无外部输入，真实 CLI 必须执行并返回工具结果。
test('pinned CLI runs a Bash tool turn using a loopback-only model fixture',
  { skip: !available, timeout: 50000 }, async t => {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), 'kimi-hmos-turn-'));
    t.after(() => fs.rmSync(home, { recursive: true, force: true }));
    const project = path.join(home, 'workspace');
    fs.mkdirSync(project);
    let output = '';
    const server = http.createServer(async (req, res) => {
      if (req.url !== '/v1/chat/completions') return res.writeHead(404).end();
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      const body = JSON.parse(Buffer.concat(chunks));
      const tool = body.messages.find(m => m.role === 'tool' && m.tool_call_id === 'call_local_test');
      if (tool) output = JSON.stringify(tool.content);
      const delta = tool ? { role: 'assistant', content: 'LOCAL_TURN_OK' } : {
        role: 'assistant',
        tool_calls: [{ index: 0, id: 'call_local_test', type: 'function', function: {
          name: 'Bash', arguments: JSON.stringify({ command: 'printf LOCAL_TOOL_OK && node --version' })
        } }]
      };
      res.writeHead(200, { 'Content-Type': 'text/event-stream' });
      for (const choice of [{ delta, finish_reason: null }, { delta: {}, finish_reason: tool ? 'stop' : 'tool_calls' }]) {
        res.write('data: ' + JSON.stringify({
          id: 'chatcmpl-local', object: 'chat.completion.chunk', model: 'local-fixture', created: 1,
          choices: [{ index: 0, ...choice }]
        }) + '\n\n');
      }
      res.end('data: [DONE]\n\n');
    });
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    t.after(() => { server.closeAllConnections(); server.close(); });
    const child = spawn(process.execPath, [
      '--require', path.join(root, 'runtime/ohos-preload.cjs'), entry, '-p', 'Check the local test fixture.'
    ], {
      env: {
        HOME: home, TMPDIR: home, KIMI_CODE_HOME: path.join(home, '.kimi-code'),
        PATH: process.env.PATH, KIMI_CODE_NO_AUTO_UPDATE: '1', KIMI_DISABLE_TELEMETRY: '1',
        KIMI_MODEL_API_KEY: 'local-placeholder', KIMI_MODEL_NAME: 'local-fixture',
        KIMI_MODEL_PROVIDER_TYPE: 'openai', KIMI_MODEL_BASE_URL: 'http://127.0.0.1:' + server.address().port + '/v1'
      },
      cwd: project, stdio: ['ignore', 'pipe', 'ignore'], timeout: 35000, killSignal: 'SIGKILL'
    });
    let text = '';
    child.stdout.on('data', bytes => { text += bytes; });
    const [code] = await once(child, 'exit');
    assert.equal(code, 0);
    assert.match(output, /LOCAL_TOOL_OKv\d+\.\d+\.\d+/);
    assert.match(text, /LOCAL_TURN_OK/);
  });
