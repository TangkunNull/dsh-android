// 内核层管理同源性与 compat 覆盖测试（T05）。
//
// 1) pack-core 是构建机与设备端唯一同源的打包核心：纯 JS、零 child_process，
//    同步进 runtime-src/node/updater 后逐字节一致；
// 2) compat.json 每个 supported 版本的 manifest/profile/adapter 三件套齐全，
//    defaultVersion 的 buildId 与 pack-report / runtime.zip / Dart 常量一致；
// 3) updater.js 离线导入端到端：.zip / zip 内含单个层包 / .tar.gz / .tgz / .tar
//    全部产出与源文件一致的 layer 目录，.tar.zst 给明确中文提示。
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

import * as core from './pack-core.mjs';
import { checkCompat } from './check-compat.mjs';
import { run } from '../src/updater/updater.js';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const IMPL = path.resolve(HERE, '..');
const LAYERS = path.join(IMPL, 'android', 'profile', 'layers');
const SYNCED_CORE = path.join(IMPL, 'android', 'harness', 'runtime-src', 'node', 'updater', 'pack-core.mjs');

test('pack-core 与 pack-runtime 同源：纯 JS 且导出齐全', () => {
  const coreSrc = fs.readFileSync(path.join(HERE, 'pack-core.mjs'), 'utf8');
  assert.doesNotMatch(
    coreSrc,
    /from ['"]node:child_process['"]|import\(['"]child_process['"]\)|require\(['"]child_process['"]\)/,
  );
  const runtimeSrc = fs.readFileSync(path.join(HERE, 'pack-runtime.mjs'), 'utf8');
  assert.match(runtimeSrc, /from '\.\/pack-core\.mjs'/);
  assert.match(runtimeSrc, /export \{ PATCHES \} from '\.\/pack-core\.mjs';/);
  for (const name of [
    'PRUNE', 'PATCHES', 'CLIENT_ROOTS', 'resolveClosure', 'collectEntries',
    'computeBuildId', 'writeZip', 'readZipEntries', 'readZipFile', 'extractZip',
    'assertRequiredEntries', 'transpileUnicodeRegexInEntries', 'buildLayerZip',
  ]) {
    assert.ok(name in core, `pack-core 缺少导出 ${name}`);
  }
  assert.equal(fs.readFileSync(SYNCED_CORE, 'utf8'), coreSrc, '同步副本 pack-core.mjs 与源不一致');
});

test('compat.json 覆盖 supported 版本且 buildId 与 pack-report 一致', () => {
  const result = checkCompat();
  assert.deepEqual(result.errors, [], `compat 不一致：\n${result.errors.join('\n')}`);
  assert.equal(result.ok, true);

  const compat = JSON.parse(fs.readFileSync(path.join(LAYERS, 'compat.json'), 'utf8'));
  const report = JSON.parse(fs.readFileSync(path.join(IMPL, '.artifacts', 'pack-report.json'), 'utf8'));
  assert.equal(compat.versions[compat.defaultVersion].buildId, report.buildId);
  assert.match(report.buildId, /^[0-9a-f]{16}$/);

  const supported = Object.entries(compat.versions).filter(([, v]) => v.status === 'supported');
  assert.ok(supported.length >= 2, '至少需要 0.2.2-rc.1 与 0.3.0-rc.4 两个 supported 基线');
  for (const [ver, info] of supported) {
    for (const key of ['manifest', 'profile', 'adapter']) {
      assert.ok(fs.existsSync(path.join(LAYERS, info[key])), `${ver}.${key} 缺失：${info[key]}`);
    }
    assert.match(info.buildId, /^[0-9a-f]{16}$/, `${ver}.buildId 非法`);
  }
  const experimental = Object.entries(compat.versions).filter(([, v]) => v.status === 'experimental');
  assert.ok(experimental.length >= 1, '需要至少一个 experimental 基线');
});

/** 构造一个最小但合法的层包源目录：runtime.json + harness.js。 */
function makeLayerSource(dir, buildId) {
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'runtime.json'), JSON.stringify({
    schema: 1, buildId, packages: 0, files: 2,
  }, null, 2) + '\n');
  fs.writeFileSync(path.join(dir, 'harness.js'), 'export const ok = true;\n');
}

test('updater.js 离线导入：zip / 嵌套 zip / tar / tar.gz / tgz / 拒绝 .tar.zst', async () => {
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-offline-test-'));
  try {
    const buildId = '1e8afb6c4568ea37';
    const src = path.join(work, 'src');
    makeLayerSource(src, buildId);

    const zip = path.join(work, 'layer.zip');
    core.writeZip(zip, [
      { path: 'runtime.json', abs: path.join(src, 'runtime.json') },
      { path: 'harness.js', abs: path.join(src, 'harness.js') },
    ]);
    const outerZip = path.join(work, 'outer.zip');
    core.writeZip(outerZip, [{ path: 'inner-layer.zip', abs: zip }]);

    const tar = path.join(work, 'layer.tar');
    execFileSync('tar', ['-cf', tar, '-C', src, 'runtime.json', 'harness.js']);
    const tgz = path.join(work, 'layer.tgz');
    execFileSync('tar', ['-czf', tgz, '-C', src, 'runtime.json', 'harness.js']);
    const tarGz = path.join(work, 'layer.tar.gz');
    execFileSync('tar', ['-czf', tarGz, '-C', src, 'runtime.json', 'harness.js']);
    const zst = path.join(work, 'layer.tar.zst');
    fs.writeFileSync(zst, 'not a zst stream');

    const cases = [zip, outerZip, tar, tgz, tarGz];
    for (const [idx, file] of cases.entries()) {
      const stagingDir = path.join(work, `stage-${idx}`);
      const result = await run({ mode: 'offline', offlineFile: file, stagingDir, jobId: `off-${idx}` });
      assert.equal(result.ok, true, `${path.basename(file)} 导入失败：${result.error}`);
      assert.equal(result.buildId, buildId);
      assert.equal(
        fs.readFileSync(path.join(result.layerDir, 'harness.js'), 'utf8'),
        'export const ok = true;\n',
      );
      assert.ok(fs.existsSync(path.join(result.layerDir, 'runtime.json')));
    }

    const rejectStage = path.join(work, 'stage-zst');
    await assert.rejects(
      () => run({ mode: 'offline', offlineFile: zst, stagingDir: rejectStage, jobId: 'off-zst' }),
      /暂不支持 \.tar\.zst/,
    );
    const rejectResult = JSON.parse(fs.readFileSync(path.join(rejectStage, 'result.json'), 'utf8'));
    assert.equal(rejectResult.ok, false);
    assert.match(rejectResult.error, /\.zip \/ \.tar\.gz \/ \.tgz \/ \.tar/);
  } finally {
    fs.rmSync(work, { recursive: true, force: true });
  }
});
