// 由 staging 调用，把随包运行时的版本和摘要放进 HAP，供独立发布检查使用。
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { COMMANDS } = require('./runtime-commands.cjs');
const root = path.resolve(__dirname, '..');
const resource = 'resources/resfile/kimicode';
const staged = path.join(root, 'entry/src/main', resource);
const versions = {};
for (const line of fs.readFileSync(path.join(root, 'scripts/versions.env'), 'utf8').split('\n')) {
  const match = /^([A-Z_]*(?:VERSION|BUILD))=([^\s#]+)$/.exec(line);
  if (match) versions[match[1]] = match[2];
}
const files = [];
function add(file, name) {
  files.push({ path: name, sha256: crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex') });
}
const libs = path.join(root, 'entry/libs/arm64-v8a');
for (const file of fs.readdirSync(libs).sort()) add(path.join(libs, file), `libs/arm64-v8a/${file}`);
// 内层 ZIP 的内容摘要不受外层 HAP 签名影响。
for (const name of COMMANDS) {
  const inner = `kimiruntime/bin/${name}.bin`;
  add(path.join(root, 'out/hnp-stage', inner), inner);
}
const required = [
  'npm.tar.gz',
  'python/lib/python3.14/os.py', 'python/lib/python3.14/ssl.py',
  ...COMMANDS.map(name => `bin/${name}`),
  ...fs.readdirSync(path.join(staged, 'runtime')).map(file => `runtime/${file}`)
];
for (const file of required) add(path.join(staged, file), `${resource}/${file}`);
function addTree(directory, prefix) {
  for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
    const file = path.join(directory, entry.name);
    if (entry.isDirectory()) addTree(file, `${prefix}/${entry.name}`);
    else add(file, `${prefix}/${entry.name}`);
  }
}
addTree(path.join(staged, 'npm-extract'), `${resource}/npm-extract`);
// 将所有 Web 静态资源与 CLI 一并锁定，防止打包工具静默遗漏分块或混入旧版本。
addTree(path.join(staged, 'package'), `${resource}/package`);
fs.writeFileSync(path.join(staged, 'runtime-manifest.json'), JSON.stringify({ schema: 1, versions, files }, null, 2) + '\n');
console.log(`Runtime manifest: ${files.length} files`);
