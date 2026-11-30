import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import { pathToFileURL } from 'node:url';

// bundle 内部大量 console.log；stdout 只保留 Dart/stdin 协议，日志统一转 stderr。
console.log = (...args) => console.error(...args);
console.info = (...args) => console.error(...args);
console.warn = (...args) => console.error(...args);

const scriptPath = path.resolve(process.argv[2] || '');
const dataDir = path.resolve(process.argv[3] || process.cwd());
if (!scriptPath || !fs.existsSync(scriptPath)) {
  console.error('CatVod script not found');
  process.exit(2);
}
fs.mkdirSync(dataDir, { recursive: true });

// CatVodOpen 的 dist/index.js 是 esbuild 生成的 Node bundle：内部依赖
// require()，入口又使用了 top-level await。直接 require('.js') 会报
// "Cannot use import statement outside a module" / "await is only valid in
// async functions"。这里显式包成 ESM，并提供 createRequire，随后挂出宿主入口。
const source = fs.readFileSync(scriptPath, 'utf8');
const modulePath = `${scriptPath}.mjs`;
const wrapped = `import { createRequire as __kniephosCreateRequire } from 'node:module';\n` +
  `const require = __kniephosCreateRequire(import.meta.url);\n` +
  `const __filename = ${JSON.stringify(modulePath)};\n` +
  `const __dirname = ${JSON.stringify(path.dirname(modulePath))};\n` +
  `globalThis.module = globalThis.module || { exports: {} };\n` +
  `globalThis.exports = globalThis.module.exports;\n` +
  `${source}\n` +
  `globalThis.__kniephosCatStart = async function () {\n` +
  `  return await Rtt({ config: {}, logger: false, messageToDart: async function () { return null; } });\n` +
  `};\n`;
fs.writeFileSync(modulePath, wrapped, 'utf8');

let app;
try {
  await import(`${pathToFileURL(modulePath).href}?t=${Date.now()}`);
  app = await globalThis.__kniephosCatStart();
} catch (error) {
  console.error(error && error.stack ? error.stack : String(error));
  process.exit(3);
}

function send(message) {
  process.stdout.write(`${JSON.stringify(message)}\n`);
}

send({ ready: true });
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', async (line) => {
  let request;
  try {
    request = JSON.parse(line);
  } catch (_) {
    send({ id: null, ok: false, error: 'invalid JSON request' });
    return;
  }
  try {
    const op = String(request.op || '');
    let response;
    if (op === 'config') {
      response = await app.inject({ method: 'GET', url: '/config' });
    } else if (op === 'invoke') {
      const target = String(request.path || '');
      if (!target.startsWith('/spider/')) throw new Error('invalid spider path');
      response = await app.inject({
        method: 'POST',
        url: target,
        payload: request.body && typeof request.body === 'object' ? request.body : {},
      });
    } else if (op === 'close') {
      send({ id: request.id, ok: true });
      setTimeout(async () => {
        try { await app.close(); } catch (_) {}
        process.exit(0);
      }, 0);
      return;
    } else {
      throw new Error(`unknown operation: ${op}`);
    }
    send({
      id: request.id,
      ok: response.statusCode >= 200 && response.statusCode < 300,
      status: response.statusCode,
      body: response.body || '',
    });
  } catch (error) {
    send({
      id: request && request.id,
      ok: false,
      error: error && error.message ? error.message : String(error),
    });
  }
});
rl.on('close', async () => {
  try { if (app) await app.close(); } catch (_) {}
  process.exit(0);
});
