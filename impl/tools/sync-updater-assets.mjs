// 把设备端更新器与它的全部同源依赖同步进 runtime-src/node/updater/。
//
// :kernel_updater 启动时把这份目录拷到 filesDir/updater/（与当前激活层解耦），
// 所以这里必须自包含：updater JS、pack-core.mjs、unicode-regex、compat.json、
// 版本 overlay 与全部 Android 垫片。缺任何一项，换层后都会启动失败。
//
// 与 sync-harness-assets.mjs 的关系：src/** 会自动同步到 runtime-src/node/**，
// 但 pack-core.mjs / compat.json / shims 不在 src/ 下，由本脚本负责注入。

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const IMPL = path.resolve(HERE, '..');
const ANDROID = path.join(IMPL, 'android');
const DEST = path.join(ANDROID, 'harness', 'runtime-src', 'node', 'updater');

function copyFile(from, rel) {
  if (!fs.existsSync(from)) throw new Error(`缺少更新器资源：${from}`);
  const to = path.join(DEST, rel);
  fs.mkdirSync(path.dirname(to), { recursive: true });
  fs.copyFileSync(from, to);
  return rel;
}

function copyTree(from, rel, copies, filter = () => true) {
  if (!fs.existsSync(from)) return [];
  const out = [];
  const stack = [['', from]];
  while (stack.length > 0) {
    const [sub, dir] = stack.pop();
    for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
      if (e.isSymbolicLink()) continue;
      const childRel = sub ? `${sub}/${e.name}` : e.name;
      const abs = path.join(dir, e.name);
      if (e.isDirectory()) stack.push([childRel, abs]);
      else if (e.isFile() && filter(childRel, abs)) {
        const destRel = `${rel}/${childRel}`;
        copies.push({ from: abs, rel: destRel });
        out.push(destRel);
      }
    }
  }
  return out;
}

/**
 * 设备端 compat.json 去掉每个版本的 buildId 字段。
 *
 * 这份文件会被打进 runtime.zip 的 node/updater/compat.json，而 buildId 是 zip
 * 全部条目的内容指纹；如果它自己写着「当前 zip 的 buildId」，改 buildId 会改
 * compat.json，进而再改 buildId，门禁永远无法收敛。设备端更新器只用
 * manifest / profile / adapter / pinnedVersions，从不读 buildId（真值由运行时
 * runtime.json 计算），因此同步时剥离该字段即可打破这个自引用环。
 */
export function deviceCompatJson(source) {
  const obj = JSON.parse(source);
  for (const info of Object.values(obj.versions ?? {})) {
    if (info && typeof info === 'object') delete info.buildId;
  }
  return `${JSON.stringify(obj, null, 2)}\n`;
}

/** 生成同步计划并落盘；`check` 只校验是否过期。 */
export function sync({ check = false } = {}) {
  const files = [];
  const copies = [];
  const pushTree = (from, rel, filter = () => true) =>
    copyTree(from, rel, copies, filter).forEach((r) => files.push(r));
  const add = (from, rel) => { copies.push({ from, rel }); files.push(rel); };

  // 1) 更新器自身（src/updater/* → node/updater/*）
  for (const name of fs.readdirSync(path.join(IMPL, 'src', 'updater'))) {
    const abs = path.join(IMPL, 'src', 'updater', name);
    if (fs.statSync(abs).isFile()) add(abs, name);
  }
  // 2) 同源打包核心与 Unicode 正则转译器（pack-core.mjs 相对 import 它）
  add(path.join(HERE, 'pack-core.mjs'), 'pack-core.mjs');
  add(path.join(HERE, 'unicode-regex', 'transform.mjs'), 'unicode-regex/transform.mjs');
  // 3) 版本兼容清单与按版本 overlay
  add(path.join(ANDROID, 'profile', 'layers', 'compat.json'), 'compat.json');
  pushTree(path.join(ANDROID, 'profile', 'layers', 'profiles'), 'profiles');
  for (const ver of ['0.2.2-rc.1', '0.3.0-rc.4']) {
    for (const name of ['cordis.yml', 'package.json']) {
      const rel = `profiles/${ver}/${name}`;
      if (!files.includes(rel)) add(path.join(ANDROID, 'profile', name), rel);
    }
  }

  // 4) Android 垫片：路径形状与 pack-core.createPaths(shimsDir) 一一对应
  const shims = 'shims';
  add(path.join(ANDROID, 'plugin', 'index.js'), `${shims}/android/profile/node_modules/@dsh-android/sandbox/index.js`);
  add(path.join(ANDROID, 'plugin', 'package.json'), `${shims}/android/profile/node_modules/@dsh-android/sandbox/package.json`);
  pushTree(path.join(ANDROID, 'plugin', 'locale'), `${shims}/android/profile/node_modules/@dsh-android/sandbox/locale`);
  for (const bundle of ['phone-control', 'webview', 'linux-sandbox', 'shell-mode']) {
    pushTree(path.join(ANDROID, 'profile', 'node_modules', '@dsh-android', bundle),
      `${shims}/android/profile/node_modules/@dsh-android/${bundle}`);
  }
  pushTree(path.join(ANDROID, 'pty-shim'), `${shims}/android/pty-shim`);
  pushTree(path.join(ANDROID, 'react-dom-shim'), `${shims}/android/react-dom-shim`);
  pushTree(path.join(ANDROID, 'session-query'), `${shims}/android/session-query`);
  pushTree(path.join(IMPL, 'vendor', 'prebuilt'), `${shims}/vendor/prebuilt`);
  pushTree(path.join(IMPL, 'vendor', 'intl-polyfill'), `${shims}/vendor/intl-polyfill`);
  // 只收运行期需要的两份文件；测试脚本会被 import 闸门当成运行期入口扫到。
  pushTree(path.join(HERE, 'intl-zh'), `${shims}/tools/intl-zh`,
    (sub) => sub === 'package.json' || sub === 'zh.mjs');

  const drift = [];
  for (const c of copies) {
    const to = path.join(DEST, c.rel);
    const raw = fs.readFileSync(c.from);
    const src = c.rel === 'compat.json'
      ? Buffer.from(deviceCompatJson(raw.toString('utf8')), 'utf8')
      : raw;
    if (check) {
      let cur = null;
      try { cur = fs.readFileSync(to); } catch { /* 缺失 */ }
      if (cur === null || !cur.equals(src)) drift.push(c.rel);
      continue;
    }
    fs.mkdirSync(path.dirname(to), { recursive: true });
    fs.writeFileSync(to, src);
  }
  if (!check) {
    // 清理上一轮同步遗留的多余文件（例如从整树拷贝收窄为仅运行期文件）。
    const expected = new Set(files);
    const stack = [DEST];
    while (stack.length > 0) {
      const dir = stack.pop();
      for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
        const abs = path.join(dir, e.name);
        if (e.isDirectory()) stack.push(abs);
        else if (!expected.has(path.relative(DEST, abs).split(path.sep).join('/'))) fs.rmSync(abs);
      }
    }
  }
  return { files: copies.length, drift };
}

const invokedDirectly = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (invokedDirectly) {
  const check = process.argv.includes('--check');
  try {
    const r = sync({ check });
    console.log(`${check ? 'updater assets ok' : 'copied'} (${r.files} files) -> ${path.relative(IMPL, DEST)}`);
  } catch (e) {
    console.error(e.message);
    process.exit(1);
  }
}
