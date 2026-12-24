#!/usr/bin/env node
// 设备端内核更新器入口（独立 :kernel_updater 进程内运行，零 execve）。
//
// 从 job JSON 读任务，写状态文件（原子 tmp+rename）与 result.json，逐行追加日志：
//   * mode=probe   —— 只并行探测镜像，结果写 result.json；
//   * mode=online  —— 选镜像 → compat overlay → 在线拉完整依赖树 → pack-core 组层；
//   * mode=offline —— 导入预生成层包（.zip / zip 内含单个层包 / .tar.gz / .tgz / .tar）。
//
// 所有路径来自设计文档 §3.1 的 DSH_UPDATER_* 环境变量；本地端到端验证时用
// job JSON 里的同名字段覆盖即可。

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { probeMirrors } from './mirror-probe.mjs';
import { forVersion, listVersions, loadCompat } from './compat.mjs';
import { installKernelTree } from './kernel-installer.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const LOG_MAX_BYTES = 512 * 1024;

/** 宿主路径 pack-core.mjs：设备 bootstrap 目录优先，源码树回落到 impl/tools/。 */
async function loadCore() {
  try {
    return await import('./pack-core.mjs');
  } catch (e) {
    if (e?.code !== 'ERR_MODULE_NOT_FOUND') throw e;
    return import('../../tools/pack-core.mjs');
  }
}

function readJob() {
  const jobPath = process.env.DSH_UPDATER_JOB || process.argv[2];
  if (!jobPath || !fs.existsSync(jobPath)) {
    throw new Error(`找不到任务文件：${jobPath || '(未设置 DSH_UPDATER_JOB)'}`);
  }
  return { path: jobPath, ...JSON.parse(fs.readFileSync(jobPath, 'utf8')) };
}

function atomicWrite(file, obj) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(obj, null, 2) + '\n');
  fs.renameSync(tmp, file);
}

function makeLogger(logFile, statusFile, state) {
  const logTail = [];
  const append = (line) => {
    const text = `[kernel-updater] ${line}`;
    logTail.push(text);
    while (logTail.length > 40) logTail.shift();
    try {
      fs.mkdirSync(path.dirname(logFile), { recursive: true });
      const cur = fs.existsSync(logFile) ? fs.statSync(logFile).size : 0;
      if (cur > LOG_MAX_BYTES) {
        const buf = fs.readFileSync(logFile);
        fs.writeFileSync(logFile, buf.subarray(buf.length - LOG_MAX_BYTES / 2));
      }
      fs.appendFileSync(logFile, text + '\n');
    } catch { /* 日志失败不能中断安装 */ }
    atomicWrite(statusFile, { ...state, logTail });
  };
  return { append, logTail };
}

/** 把 shims 目录映射成 pack-core.createPaths(...) 认识的形状。 */
export function devicePaths({ bootstrapDir, shimsDir, profileDir, harnessDir, clientModulesDir, modulesDir, vendorPluginDir, core }) {
  const coreApi = core ?? cachedCore;
  if (!coreApi) throw new Error('pack-core 尚未加载');
  const p = coreApi.createPaths(shimsDir);
  p.IMPL = shimsDir;
  p.PROFILE_DIR = profileDir;
  p.SRC_DIR = harnessDir;
  p.CLIENT_MODULES = clientModulesDir ?? modulesDir ?? p.CLIENT_MODULES;
  p.MANIFEST_PATH = path.join(profileDir, 'runtime-manifest.json');
  // 五个 @dsh-android 私有 bundle 固定在更新器 shims 里，与版本 overlay 解耦；
  // 沙箱插件按目标版本叠加 adapter-plugin.js，落在 staging 不污染 bootstrap。
  const bundles = path.join(shimsDir, 'android', 'profile', 'node_modules', '@dsh-android');
  p.VENDOR_PLUGIN_DIR = vendorPluginDir ?? path.join(bundles, 'sandbox');
  p.PHONE_BUNDLE_DIR = path.join(bundles, 'phone-control');
  p.WEBVIEW_BUNDLE_DIR = path.join(bundles, 'webview');
  p.LINUX_SANDBOX_BUNDLE_DIR = path.join(bundles, 'linux-sandbox');
  p.SHELL_MODE_BUNDLE_DIR = path.join(bundles, 'shell-mode');
  p.OUT_ZIP = path.join(bootstrapDir, 'layer.zip');
  p.REPORT_PATH = path.join(bootstrapDir, 'pack-report.json');
  return p;
}

let cachedCore = null;

/** 把版本适配的 adapter-plugin.js 叠到 shims 沙箱壳上，落在 staging 不污染 bootstrap。 */
function replayCompat(compatInfo, shimsDir, stagingDir) {
  const src = path.join(shimsDir, 'android', 'profile', 'node_modules', '@dsh-android', 'sandbox');
  const dest = path.join(stagingDir, 'profile-bundles', '@dsh-android', 'sandbox');
  fs.rmSync(dest, { recursive: true, force: true });
  fs.cpSync(src, dest, { recursive: true });
  fs.copyFileSync(compatInfo.adapterPath, path.join(dest, 'index.js'));
  return dest;
}

/** 离线导入：识别 .zip / zip 内含单个层包 / .tar.gz / .tgz / .tar；明确拒绝 zst。 */
async function importOffline({ offlineFile, stagingDir, core, signal, log }) {
  const lower = offlineFile.toLowerCase();
  if (lower.endsWith('.zst') || lower.endsWith('.tar.zst')) {
    throw new Error('暂不支持 .tar.zst 格式，请使用 .zip / .tar.gz / .tgz / .tar 层包');
  }
  const layerZip = path.join(stagingDir, 'layer.zip');
  const layerDir = path.join(stagingDir, 'layer');
  fs.mkdirSync(layerDir, { recursive: true });

  if (lower.endsWith('.zip')) {
    let zipPath = offlineFile;
    const { entries } = core.readZipEntries(zipPath);
    const names = entries.map((e) => e.name);
    if (!names.includes('runtime.json')) {
      const inner = names.filter((n) => n.toLowerCase().endsWith('.zip'));
      if (inner.length !== 1) {
        throw new Error('zip 里既没有 runtime.json，也没有唯一的层包 zip，无法导入');
      }
      // 从外层 zip 解出内层层包 zip。
      const outer = core.readZipFile(zipPath, inner[0]);
      fs.writeFileSync(layerZip, outer);
      zipPath = layerZip;
    } else if (path.resolve(zipPath) !== path.resolve(layerZip)) {
      fs.copyFileSync(zipPath, layerZip);
    }
    core.extractZip(layerZip, layerDir);
  } else if (lower.endsWith('.tar.gz') || lower.endsWith('.tgz') || lower.endsWith('.tar')) {
    const { streamExtractTgz } = await import('../installer/untar.mjs');
    await streamExtractTgz(offlineFile, layerDir, {
      stripComponents: 0,
      gzip: !(lower.endsWith('.tar') && !lower.endsWith('.tar.gz')),
      signal,
    });
    if (!fs.existsSync(path.join(layerDir, 'runtime.json'))) {
      // 兼容顶层带一层包装目录的 tar。
      const kids = fs.readdirSync(layerDir, { withFileTypes: true })
        .filter((d) => d.isDirectory()).map((d) => path.join(layerDir, d.name));
      const hit = kids.find((d) => fs.existsSync(path.join(d, 'runtime.json')));
      if (!hit) throw new Error('层包里找不到 runtime.json，不是合法的 DSH 内核层包');
      for (const name of fs.readdirSync(hit)) {
        fs.renameSync(path.join(hit, name), path.join(layerDir, name));
      }
    }
  } else {
    throw new Error(`不支持的离线层包格式：${path.basename(offlineFile)}（仅支持 .zip / .tar.gz / .tgz / .tar）`);
  }

  const manifestPath = path.join(layerDir, 'runtime.json');
  if (!fs.existsSync(manifestPath)) throw new Error('导入后缺少 runtime.json');
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  if (manifest.schema !== 1 || !manifest.buildId) throw new Error('runtime.json 不是 schema 1 或缺少 buildId');
  log(`离线导入完成：buildId=${manifest.buildId} files=${manifest.files}`);
  return { buildId: manifest.buildId, files: manifest.files, packages: manifest.packages, layerDir };
}

/** 主流程。返回 result 对象，并把同一对象写进 result.json。 */
export async function run(job, { signal } = {}) {
  const core = await loadCore();
  cachedCore = core;
  const stagingDir = job.stagingDir || path.join(job.workDir || '/tmp', 'layers', 'staging', job.jobId || 'u-local');
  const statusFile = job.statusFile || path.join(stagingDir, 'status.json');
  const logFile = job.logFile || path.join(path.dirname(statusFile), 'kernel-update.log');
  const resultFile = job.resultFile || path.join(stagingDir, 'result.json');
  fs.mkdirSync(stagingDir, { recursive: true });
  const state = {
    schema: 1, jobId: job.jobId || 'u-local', phase: 'starting', progress: 0,
    message: '', ok: false, error: null, logTail: [], updatedAt: new Date().toISOString(),
  };
  const logger = makeLogger(logFile, statusFile, state);
  const setPhase = (phase, message, progress = state.progress) => {
    state.phase = phase;
    state.message = message;
    state.progress = progress;
    logger.append(`${phase}: ${message}`);
  };
  const controller = new AbortController();
  const onAbort = () => controller.abort();
  signal?.addEventListener('abort', onAbort, { once: true });
  const combined = signal ?? controller.signal;

  try {
    const base = {
      ok: true, dshVersion: job.targetVersion || null, buildId: null,
      layerDir: null, files: 0, packages: 0, zipBytes: 0, registry: job.mirror || null,
      warnings: [], mirrors: [],
    };

    if (job.mode === 'probe') {
      setPhase('probe', '并行探测 npm 镜像');
      const mirrors = await probeMirrors({ signal: combined });
      base.mirrors = mirrors;
      base.ok = mirrors.some((m) => m.ok);
      base.cachedAt = Date.now();
      // versions 取成功源并集；distTags 取最快成功源，其余源不一致时由 UI 提示同步延迟。
      const okMirrors = mirrors.filter((m) => m.ok);
      const versions = [...new Set(okMirrors.flatMap((m) => m.versions || []))];
      versions.sort().reverse();
      base.versions = versions;
      base.distTags = okMirrors.slice().sort((a, b) => a.latencyMs - b.latencyMs)[0]?.distTags ?? {};
      logger.append(`探测完成：${okMirrors.map((m) => `${m.name} ${m.latencyMs}ms`).join(', ')}，${versions.length} 个版本`);
      atomicWrite(resultFile, base);
      return base;
    }

    if (job.mode === 'offline') {
      setPhase('offline', '导入离线层包');
      const r = await importOffline({
        offlineFile: job.offlineFile, stagingDir, core, signal: combined, log: logger.append,
      });
      Object.assign(base, r);
      atomicWrite(resultFile, base);
      return base;
    }

    // ── online ──────────────────────────────────────────────────────────
    const compatInfo = forVersion(job.targetVersion, { catalogPath: job.catalogFile });
    setPhase('compat', `目标 ${compatInfo.version}（${compatInfo.status}，${compatInfo.adapterVariant} 适配）`);
    if (compatInfo.status !== 'supported') {
      base.warnings.push({ code: 'experimental', message: `${compatInfo.version} 未做真机适配，仅实验性尝试` });
    }

    let mirrors = [];
    let registry = job.mirror;
    if (!registry) {
      setPhase('probe', '并行探测 npm 镜像');
      mirrors = await probeMirrors({ signal: combined });
      base.mirrors = mirrors;
      const fastest = mirrors.filter((m) => m.ok).sort((a, b) => a.latencyMs - b.latencyMs)[0];
      if (!fastest) throw new Error('所有 npm 镜像都不可用，请检查网络');
      registry = fastest.url;
    }
    base.registry = registry;
    logger.append(`选定镜像：${registry}`);

    const clientModulesDir = job.clientModulesDir || process.env.DSH_UPDATER_CLIENT_MODULES || null;
    const compat = loadCompat(job.catalogFile);
    const versionEntry = compat.versions?.[compatInfo.version] ?? {};
    const hostPinned = versionEntry.hostPinned ?? {};
    const clientPinned = versionEntry.clientPinned ?? {};
    // 同名包宿主优先（pack-core.buildEntries 也是 host 先、client 后按 rel 去重），
    // client 独有的包再补进钉死表；设备端没有 impl/node_modules 时两半都在线拉取。
    const clientOnly = Object.fromEntries(
      Object.entries(clientPinned).filter(([name]) => !(name in hostPinned)),
    );
    const pinnedVersions = { ...hostPinned, ...clientOnly };
    const clientRoots = clientModulesDir ? [] : core.CLIENT_ROOTS;

    setPhase('install', `拉取 ${compatInfo.version} 完整依赖树`, 10);
    const installed = await installKernelTree({
      version: compatInfo.version,
      registry,
      stagingDir,
      manifest: compatInfo.manifest,
      clientRoots,
      pinnedVersions,
      nestedPinned: versionEntry.nestedPinned ?? {},
      targetOs: job.targetOs || 'android',
      targetCpu: job.targetCpu || 'arm64',
      signal: combined,
      onProgress: (evt) => {
        if (evt.phase === 'download') {
          setPhase('install', `下载解包 ${evt.done}/${evt.total} 个包`, 10 + Math.round(evt.done / evt.total * 55));
        }
      },
    });
    base.warnings.push(...installed.warnings);

    const shimsDir = job.shimsDir || process.env.DSH_UPDATER_SHIMS || path.join(HERE, 'shims');
    const vendorPluginDir = replayCompat(compatInfo, shimsDir, stagingDir);
    const profileDir = job.profileDir || compatInfo.adapterDir;
    const harnessDir = job.harnessDir || process.env.DSH_UPDATER_HARNESS_DIR
      || path.resolve(HERE, '..', '..', 'android', 'harness', 'runtime-src');
    const paths = devicePaths({
      bootstrapDir: HERE,
      shimsDir,
      profileDir,
      harnessDir,
      clientModulesDir,
      modulesDir: installed.modulesDir,
      vendorPluginDir,
      core,
    });
    // profile/ 三件套由 compat overlay 提供：确保 cordis.yml 与 package.json 就位。
    for (const name of ['cordis.yml', 'package.json']) {
      if (!fs.existsSync(path.join(profileDir, name))) {
        const candidates = [
          path.join(HERE, 'profiles', compatInfo.version, name),
          path.resolve(HERE, '..', '..', 'android', 'profile', name),
        ];
        const fallback = candidates.find((p) => fs.existsSync(p));
        if (fallback) fs.copyFileSync(fallback, path.join(profileDir, name));
      }
    }

    setPhase('pack', '重放 Android 垫片并计算 buildId', 70);
    const outZip = path.join(stagingDir, 'layer.zip');
    const built = core.buildLayerZip({
      modulesDir: installed.modulesDir,
      manifest: compatInfo.manifest,
      outZip,
      paths,
    });
    base.buildId = built.buildId;
    base.files = built.files;
    base.packages = built.packages;
    base.zipBytes = built.zipBytes;
    base.layerZip = outZip;

    const layerDir = path.join(stagingDir, 'layer');
    core.extractZip(outZip, layerDir);
    base.layerDir = layerDir;
    setPhase('done', `层包就绪：buildId=${built.buildId} files=${built.files}`, 100);
    atomicWrite(resultFile, base);
    return base;
  } catch (e) {
    state.error = e?.message || String(e);
    logger.append(`失败：${state.error}`);
    const result = { ok: false, error: state.error, dshVersion: job.targetVersion || null, warnings: [] };
    atomicWrite(resultFile, result);
    throw e;
  } finally {
    signal?.removeEventListener('abort', onAbort);
  }
}

const invokedDirectly = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (invokedDirectly) {
  run(readJob()).then((r) => {
    console.log(JSON.stringify(r, null, 2));
  }).catch((e) => {
    console.error(`[kernel-updater] ${e?.message || e}`);
    process.exitCode = 1;
  });
}
