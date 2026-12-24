#!/usr/bin/env node
// compat.json 与构建产物 / 同步副本 / Dart 常量的一致性门禁。
//
// T01 之后踩过一次真实的漂移：pack-runtime 重建后 canonical buildId 变了，
// 但 compat.json、sync-updater-assets 同步副本、kernel_client.dart 常量还停在旧值，
// 结果设备端算出的层 buildId 与兼容清单对不上。这个脚本把四处真值锁在一起：
//   1) impl/android/profile/layers/compat.json（源）
//   2) impl/android/harness/runtime-src/node/updater/compat.json（同步副本）
//   3) impl/.artifacts/pack-report.json + assets/runtime.zip（当前 canonical 构建）
//   4) impl/app/lib/kernel_client.dart 的 kKernelVersionCatalog 常量
//
// 用法：node impl/tools/check-compat.mjs（或 import { checkCompat } from './check-compat.mjs'）
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { readZipFile } from './pack-core.mjs';
import { deviceCompatJson } from './sync-updater-assets.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const IMPL = path.resolve(HERE, '..');
const LAYERS = path.join(IMPL, 'android', 'profile', 'layers');
const COMPAT = path.join(LAYERS, 'compat.json');
const SYNCED_COMPAT = path.join(IMPL, 'android', 'harness', 'runtime-src', 'node', 'updater', 'compat.json');
const REPORT = path.join(IMPL, '.artifacts', 'pack-report.json');
const RUNTIME_ZIP = path.join(IMPL, 'android', 'harness', 'src', 'main', 'assets', 'runtime.zip');
const DART_CLIENT = path.join(IMPL, 'app', 'lib', 'kernel_client.dart');

/** 执行全部一致性检查；返回 { ok, errors, buildId, versions }。 */
export function checkCompat() {
  const errors = [];
  if (!fs.existsSync(COMPAT)) return { ok: false, errors: [`缺少 ${COMPAT}`], buildId: null, versions: [] };
  const compat = JSON.parse(fs.readFileSync(COMPAT, 'utf8'));
  const versions = compat.versions ?? {};
  const defaultVersion = compat.defaultVersion;
  const entry = versions[defaultVersion];

  if (!entry || entry.status !== 'supported') {
    errors.push(`defaultVersion=${defaultVersion} 不在 versions 中或不是 supported`);
  }

  // supported 版本的 manifest / profile / adapter 三件套必须齐全，buildId 必须是 16 位十六进制。
  for (const [ver, info] of Object.entries(versions)) {
    if (info.status !== 'supported') continue;
    for (const key of ['manifest', 'profile', 'adapter']) {
      const rel = info[key];
      if (!rel || !fs.existsSync(path.join(LAYERS, rel))) {
        errors.push(`${ver}.${key} 指向的文件不存在：${rel || '(空)'}`);
      }
    }
    if (!/^[0-9a-f]{16}$/.test(info.buildId || '')) {
      errors.push(`${ver}.buildId 不是 16 位十六进制：${info.buildId || '(空)'}`);
    }
  }

  let canonical = null;
  if (!fs.existsSync(REPORT)) {
    errors.push(`缺少 ${REPORT}，先构建运行时`);
  } else {
    canonical = JSON.parse(fs.readFileSync(REPORT, 'utf8')).buildId;
    if (entry && entry.buildId !== canonical) {
      errors.push(`compat.json ${defaultVersion}.buildId=${entry.buildId} 与 pack-report.json=${canonical} 不一致`);
    }
  }

  if (!fs.existsSync(RUNTIME_ZIP)) {
    errors.push(`缺少 ${RUNTIME_ZIP}`);
  } else if (canonical) {
    const zipBuildId = JSON.parse(readZipFile(RUNTIME_ZIP, 'runtime.json').toString('utf8')).buildId;
    if (zipBuildId !== canonical) {
      errors.push(`assets/runtime.zip buildId=${zipBuildId} 与 pack-report.json=${canonical} 不一致`);
    }
  }

  if (!fs.existsSync(SYNCED_COMPAT)) {
    errors.push(`缺少同步副本 ${SYNCED_COMPAT}，先跑 node impl/tools/sync-updater-assets.mjs`);
  } else if (fs.readFileSync(SYNCED_COMPAT, 'utf8') !== deviceCompatJson(fs.readFileSync(COMPAT, 'utf8'))) {
    errors.push('runtime-src/node/updater/compat.json 与源 compat.json（剥离 buildId 后）不同，需重跑 sync-updater-assets.mjs');
  }

  if (!fs.existsSync(DART_CLIENT)) {
    errors.push(`缺少 ${DART_CLIENT}`);
  } else if (entry) {
    const dart = fs.readFileSync(DART_CLIENT, 'utf8');
    const re = new RegExp(`KernelVersionInfo\\(version: '${defaultVersion.replaceAll('.', '\\.')}'[^)]*buildId: '([^']+)'`);
    const found = dart.match(re)?.[1] ?? '';
    if (found !== entry.buildId) {
      errors.push(`kernel_client.dart ${defaultVersion} buildId=${found || '(空)'} 与 compat.json=${entry.buildId} 不一致`);
    }
  }

  return { ok: errors.length === 0, errors, buildId: canonical, versions: Object.keys(versions) };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const r = checkCompat();
  if (r.ok) {
    console.log(`compat 一致：${r.buildId}（${r.versions.length} 个版本，defaultVersion 三件套齐全）`);
  } else {
    console.error('compat 一致性检查失败：');
    for (const err of r.errors) console.error(`  - ${err}`);
    process.exitCode = 1;
  }
}
