// 版本兼容清单：把目标 dsh 版本映射到对应的 manifest / cordis.patch.yml / adapter。
//
// 清单随 APK 发布（assets/layers/compat.json → filesDir/updater/compat.json），
// v02 / v03 的差异全部以文件级 overlay 表达，不在 JS 里写版本分支。

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));

/** 找 compat.json：设备 bootstrap 目录优先，源码树回落到仓库里的 layers/。 */
export function resolveCompatPath(explicit) {
  if (explicit && fs.existsSync(explicit)) return explicit;
  const candidates = [
    path.join(HERE, 'compat.json'),
    path.join(HERE, 'layers', 'compat.json'),
    path.join(HERE, '..', '..', 'android', 'profile', 'layers', 'compat.json'),
  ];
  for (const p of candidates) if (fs.existsSync(p)) return p;
  throw new Error(`找不到 compat.json（已找：${candidates.join(', ')}）`);
}

export function loadCompat(catalogPath) {
  const p = resolveCompatPath(catalogPath ?? process.env.DSH_UPDATER_CATALOG);
  const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
  if (doc.schema !== 1) throw new Error(`compat.json schema ${doc.schema} 不认识（期望 1）`);
  return { path: p, dir: path.dirname(p), ...doc };
}

/** 找版本 overlay 根目录（设备 bootstrap 的 profiles/<v>/ 或仓库 layers/profiles/<v>/）。 */
function resolveOverlayDir(baseDir, rel) {
  const candidates = [
    path.join(baseDir, rel),
    path.join(baseDir, 'profiles', path.basename(path.dirname(rel)), path.basename(rel)),
  ];
  for (const p of candidates) if (fs.existsSync(p)) return p;
  return candidates[0];
}

/**
 * 取一个目标版本的完整适配信息。
 *
 * @param {string} version dsh 版本
 * @param {object} [options]
 * @param {string} [options.catalogPath] compat.json 路径
 * @returns {{version: string, status: 'supported'|'experimental', manifest: object,
 *            manifestPath: string, profilePath: string, adapterPath: string,
 *            adapterVariant: string, buildId: string|null, note: string}}
 */
export function forVersion(version, { catalogPath } = {}) {
  const compat = loadCompat(catalogPath);
  const entry = compat.versions?.[version];
  if (!entry) throw new Error(`compat.json 里没有版本 ${version}`);
  const manifestPath = path.resolve(compat.dir, entry.manifest);
  const profilePath = path.resolve(compat.dir, entry.profile);
  const adapterPath = path.resolve(compat.dir, entry.adapter);
  if (!fs.existsSync(manifestPath)) throw new Error(`版本 ${version} 的 manifest 缺失：${manifestPath}`);
  if (!fs.existsSync(profilePath)) throw new Error(`版本 ${version} 的 cordis.patch.yml 缺失：${profilePath}`);
  if (!fs.existsSync(adapterPath)) throw new Error(`版本 ${version} 的 adapter-plugin.js 缺失：${adapterPath}`);
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  return {
    version,
    status: entry.status,
    manifest,
    manifestPath,
    profilePath,
    adapterPath,
    adapterDir: resolveOverlayDir(compat.dir, entry.adapter),
    adapterVariant: entry.adapterVariant ?? 'v03',
    buildId: entry.buildId ?? null,
    note: entry.note ?? '',
    catalogPath: compat.path,
  };
}

/** 列出 compat.json 里的所有版本（含 status / buildId）。 */
export function listVersions({ catalogPath } = {}) {
  const compat = loadCompat(catalogPath);
  return Object.entries(compat.versions ?? {}).map(([version, info]) => ({
    version,
    status: info.status,
    buildId: info.buildId ?? null,
    adapterVariant: info.adapterVariant ?? 'v03',
  }));
}
