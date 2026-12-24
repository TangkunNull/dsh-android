// gzip + tar 的解包。自己写，因为不能装包：设备上没有 pnpm，也**不应该**为了
// 解一个 tar 把 node-tar 拖进运行时（它自己带 6 个依赖，全是安装期才用一次的代码）。
//
// ── 只实现 npm tarball 用到的那一部分 tar ───────────────────────────────────
// npm 发布出来的 tarball 由 npm（node-tar）生成，形状是稳定的：
//   * 普通文件（typeflag '0' 或 NUL）与目录（'5'）；
//   * ustar 前缀（`prefix` 字段）+ pax 扩展头（长路径/长 size）；
//   * 偶尔有 GNU 长名（'L'，node-tar 不生成，但别的工具会）。
// 除此之外的条目不是「少见」，是「不该出现在 npm 包里」：符号链接、硬链接、
// 设备节点、FIFO。它们在这台设备上要么无意义，要么就是攻击面，一律拒绝。
//
// ── 为什么先全量解析再落盘 ──────────────────────────────────────────────────
// 「路径穿越的 tar 不落盘」只有一种可靠做法：先把所有 header 走完、把每条路径
// 都验过，确认整包合法之后再开始写。边读边写的实现总会在第 N 条恶意条目之前
// 已经写了 N-1 个文件，再删掉也只是「大部分时候删干净」。
//
// ── 大小上限 ────────────────────────────────────────────────────────────────
// 三道：单个文件、所有文件合计、解压后总量。它们不是「正常包会碰到」的阈值，
// 是「压缩炸弹会碰到」的阈值 —— 64 MB 的 gzip 可以解出几十 GB。
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

import { InstallerError } from './spec.mjs';

/** 单个文件的上限。npm 上再大的包也不会有一个 64 MB 的源文件。 */
export const MAX_FILE_BYTES = 64 * 1024 * 1024;

/** 所有文件合计的上限。 */
export const MAX_TOTAL_BYTES = 256 * 1024 * 1024;

/** 解压后 tar 流的上限（= 峰值内存）。 */
export const MAX_UNPACKED_BYTES = 256 * 1024 * 1024;

/** 条目数上限。正常包几百个，两万条只可能是构造出来的。 */
export const MAX_ENTRIES = 20_000;

/** tar 的块大小。所有偏移都是它的整数倍，这不是巧合，是格式本身。 */
const BLOCK = 512;

/**
 * 解一个 gzip 过的 tar 到 `destDir`。
 *
 * @param {Buffer} buffer gzip 字节
 * @param {string} destDir 目标目录（必须已存在）
 * @param {object} [options]
 * @param {number} [options.maxEntries]
 * @param {number} [options.maxTotalBytes]
 * @param {number} [options.maxFileBytes]
 * @param {number} [options.maxUnpackedBytes]
 * @param {number} [options.stripComponents] 丢掉路径的前 N 段（npm tarball 的 `package/` 前缀）
 * @returns {{files: number, directories: number, bytes: number, warnings: Array<{code: string, message: string}>}}
 * @throws {InstallerError} `bad-tarball` / `unsafe-entry` / `too-large`
 */
export function extractTarGz(buffer, destDir, options = {}) {
  const limits = {
    maxEntries: options.maxEntries ?? MAX_ENTRIES,
    maxTotalBytes: options.maxTotalBytes ?? MAX_TOTAL_BYTES,
    maxFileBytes: options.maxFileBytes ?? MAX_FILE_BYTES,
    maxUnpackedBytes: options.maxUnpackedBytes ?? MAX_UNPACKED_BYTES,
    // npm 的 tarball 一律把内容放在 `package/` 下面（registry 的约定，不是 tar
    // 的约定）。解到 node_modules/<name> 时必须去掉这一段，否则包里的
    // package.json 会变成 <name>/package/package.json —— Node 找不到入口。
    stripComponents: options.stripComponents ?? 1,
  };
  const tar = gunzip(buffer, limits.maxUnpackedBytes);
  // 第一遍：只解析 + 校验，不碰磁盘。
  const { entries, warnings } = parseEntries(tar, limits);
  // 第二遍：写。走到这里说明整个包已经通过校验。
  return writeEntries(entries, destDir, tar, warnings);
}

/**
 * gunzip，并把「解压后太大」折成一句人话。
 *
 * @param {Buffer} buffer
 * @param {number} maxUnpackedBytes
 * @returns {Buffer}
 */
function gunzip(buffer, maxUnpackedBytes) {
  try {
    return zlib.gunzipSync(buffer, { maxOutputLength: maxUnpackedBytes });
  } catch (e) {
    if (e?.code === 'ERR_BUFFER_TOO_LARGE' || e?.code === 'ERR_OUT_OF_RANGE') {
      throw new InstallerError(
        'too-large',
        `解压后超过上限（${Math.round(maxUnpackedBytes / 1048576)} MB），已中止`,
        { limit: maxUnpackedBytes },
      );
    }
    throw new InstallerError('bad-tarball', `不是有效的 gzip 包：${e?.message || e}`, { cause: e });
  }
}

/**
 * 走完整个 tar，返回校验过的条目清单。
 *
 * @param {Buffer} tar
 * @param {{maxEntries: number, maxTotalBytes: number, maxFileBytes: number}} limits
 * @returns {{entries: Array<{type: 'file'|'dir', rel: string, offset: number, size: number}>,
 *            warnings: Array<{code: string, message: string}>}}
 */
function parseEntries(tar, limits) {
  const entries = [];
  const warnings = [];
  /** pax 全局头：`path` 在全局头里没有意义，只保留 size/linkpath 以外的字段。 */
  let globalPax = {};
  /** 下一条条目要合并的 pax 字段。 */
  let pendingPax = null;
  /** GNU 'L' 给出的长名，作用于下一条。 */
  let pendingLongName = null;
  let offset = 0;
  let totalBytes = 0;

  while (offset + BLOCK <= tar.length) {
    const header = tar.subarray(offset, offset + BLOCK);
    if (isZeroBlock(header)) {
      // 正常结束是连续两个零块；只见到一个也接受（有些工具只写一个）。
      break;
    }
    verifyChecksum(header, offset);

    const size = readNumeric(header, 124, 12, 'size');
    const typeflag = String.fromCharCode(header[156] || 0x30);
    const magic = readString(header, 257, 6);
    const prefix = magic.startsWith('ustar') ? readString(header, 345, 155) : '';
    let name = readString(header, 0, 100);
    if (prefix.length > 0) name = `${prefix}/${name}`;

    const bodyStart = offset + BLOCK;
    const bodyEnd = bodyStart + size;
    if (bodyEnd > tar.length) {
      throw new InstallerError('bad-tarball', 'tar 在条目数据中间就结束了（包被截断）', { offset });
    }
    const body = tar.subarray(bodyStart, bodyEnd);

    if (typeflag === 'x') {                    // 局部 pax 扩展头
      pendingPax = parsePax(body);
      offset = bodyStart + roundUp(size);
      continue;
    }
    if (typeflag === 'g') {                    // 全局 pax 扩展头
      globalPax = { ...globalPax, ...parsePax(body) };
      offset = bodyStart + roundUp(size);
      continue;
    }
    if (typeflag === 'L') {                    // GNU 长文件名
      pendingLongName = readString(body, 0, body.length);
      offset = bodyStart + roundUp(size);
      continue;
    }
    if (typeflag === 'K') {                    // GNU 长链接名：链接本来就不收
      offset = bodyStart + roundUp(size);
      continue;
    }
    if (typeflag === 'V') {                    // 卷标，跳过
      offset = bodyStart + roundUp(size);
      continue;
    }

    const pax = { ...globalPax, ...(pendingPax ?? {}) };
    pendingPax = null;
    const rawName = typeof pax.path === 'string' ? pax.path : (pendingLongName ?? name);
    pendingLongName = null;
    const entrySize = pax.size !== undefined ? Number(pax.size) : size;
    if (!Number.isSafeInteger(entrySize) || entrySize < 0) {
      throw new InstallerError('bad-tarball', `条目大小不合法：${rawName}`);
    }
    if (entrySize !== size && typeflag !== '5') {
      // pax 的 size 只该在 header 的八进制字段放不下时出现（>8 GB）。出现别的
      // 差异只有两种可能：包被改坏了，或者有人想让「解出来的内容」和「推进的
      // 偏移」不一致（截断/重叠读取）。两种都不该继续。
      throw new InstallerError('bad-tarball', `条目大小与 pax 头不一致：${rawName}（${size} vs ${entrySize}）`);
    }

    if (typeflag === '2' || typeflag === '1') {
      throw new InstallerError(
        'unsafe-entry',
        `包里含有符号链接/硬链接（${rawName}），出于安全考虑拒绝安装`,
        { entry: rawName },
      );
    }
    if (typeflag === '3' || typeflag === '4' || typeflag === '6') {
      throw new InstallerError(
        'unsafe-entry',
        `包里含有设备/管道条目（${rawName}），拒绝安装`,
        { entry: rawName },
      );
    }

    const isDir = typeflag === '5' || rawName.endsWith('/');
    if (!isDir && typeflag !== '0' && typeflag !== '\0' && typeflag !== '7') {
      // 未知类型：不猜它的语义，记一条警告跳过（它不会是包的文件内容）。
      warnings.push({ code: 'skipped-entry', message: `跳过未知 tar 条目类型 ${JSON.stringify(typeflag)}：${rawName}` });
      offset = bodyStart + roundUp(size);
      continue;
    }

    const rel = stripComponents(safeRelative(rawName), limits.stripComponents);
    if (rel.length === 0) {                    // `package/` 本身、`./` 这类条目
      offset = bodyStart + roundUp(size);
      continue;
    }

    if (entries.length >= limits.maxEntries) {
      throw new InstallerError('too-large', `包里条目数超过上限（${limits.maxEntries}）`);
    }
    if (!isDir) {
      if (entrySize > limits.maxFileBytes) {
        throw new InstallerError('too-large', `包里的文件太大（${rel}：${entrySize} 字节）`, { entry: rel });
      }
      totalBytes += entrySize;
      if (totalBytes > limits.maxTotalBytes) {
        throw new InstallerError('too-large', `解压后总大小超过上限（${Math.round(limits.maxTotalBytes / 1048576)} MB）`);
      }
    }
    entries.push({ type: isDir ? 'dir' : 'file', rel, offset: bodyStart, size: entrySize });
    offset = bodyStart + roundUp(size);
  }

  if (entries.length === 0) {
    throw new InstallerError('bad-tarball', '包里没有任何文件');
  }
  return { entries, warnings };
}

/**
 * 把条目写到磁盘。目录先建，文件后写（tar 里目录条目不一定排在前面）。
 *
 * @param {Array<{type: string, rel: string, offset: number, size: number}>} entries
 * @param {string} destDir
 * @param {Buffer} tar 条目数据的来源
 * @param {Array<{code: string, message: string}>} warnings
 */
function writeEntries(entries, destDir, tar, warnings) {
  const root = path.resolve(destDir);
  let files = 0;
  let directories = 0;
  let bytes = 0;

  for (const entry of entries) {
    if (entry.type !== 'dir') continue;
    const abs = containedJoin(root, entry.rel);
    try {
      fs.mkdirSync(abs, { recursive: true, mode: 0o755 });
    } catch (e) {
      throw writeFailure(abs, e);
    }
    directories += 1;
  }

  for (const entry of entries) {
    if (entry.type !== 'file') continue;
    const abs = containedJoin(root, entry.rel);
    const data = tar.subarray(entry.offset, entry.offset + entry.size);
    // 0644/0755 是**强制**的：tar 里的 mode 位来自别人的机器（可能有 setuid），
    // 而 app 的数据目录挂 noexec，可执行位在这里没有任何用处，只有风险。
    try {
      fs.mkdirSync(path.dirname(abs), { recursive: true, mode: 0o755 });
      fs.writeFileSync(abs, data, { mode: 0o644 });
    } catch (e) {
      throw writeFailure(abs, e);
    }
    files += 1;
    bytes += entry.size;
  }

  return { files, directories, bytes, warnings };
}

/**
 * 写盘失败的两种真实原因：空间不够，或路径与已有条目冲突（包里有 `a` 文件又有
 * `a/b`）。原始 fs 错误码对用户没有意义，这里折成界面认识的码。
 *
 * @param {string} target
 * @param {any} error
 * @returns {InstallerError}
 */
export function writeFailure(target, error) {
  if (error?.code === 'ENOSPC') {
    return new InstallerError('disk-full', `设备空间不足，写入 ${target} 时失败`, { cause: error, target });
  }
  if (error?.code === 'EACCES' || error?.code === 'EPERM') {
    return new InstallerError('permission', `没有写入权限：${target}`, { cause: error, target });
  }
  return new InstallerError(
    'write-failed',
    `写盘失败（${target}）：${error?.code || error?.message || error}`,
    { cause: error, target },
  );
}

/**
 * 解析 pax 扩展头的 `len key=value\n` 记录。
 *
 * @param {Buffer} body
 * @returns {Record<string, string>}
 */
function parsePax(body) {
  const out = {};
  let pos = 0;
  while (pos < body.length) {
    const space = body.indexOf(0x20, pos);
    if (space < 0) break;
    const lenText = body.subarray(pos, space).toString('latin1');
    const len = Number.parseInt(lenText, 10);
    if (!Number.isSafeInteger(len) || len <= 0 || pos + len > body.length) break;
    const record = body.subarray(space + 1, pos + len - 1).toString('utf8'); // 去掉结尾 \n
    const eq = record.indexOf('=');
    if (eq > 0) out[record.slice(0, eq)] = record.slice(eq + 1);
    pos += len;
  }
  return out;
}

/** tar 的校验和：header 的 148..155 视为空格，其余按无符号字节求和。 */
function verifyChecksum(header, offset) {
  const stored = readNumeric(header, 148, 8, 'checksum');
  let sum = 0;
  for (let i = 0; i < BLOCK; i += 1) {
    sum += (i >= 148 && i < 156) ? 0x20 : header[i];
  }
  if (sum !== stored) {
    throw new InstallerError('bad-tarball', `tar 头校验和不匹配（偏移 ${offset}）`, { offset, expected: stored, actual: sum });
  }
}

/** 八进制字段，兼容 GNU 的 base-256（最高位置 1）表示。 */
function readNumeric(header, offset, length, field) {
  const first = header[offset];
  if ((first & 0x80) !== 0) {
    // base-256：第一个字节是符号位标记，后面是大端整数。
    let value = first & 0x7f;
    for (let i = 1; i < length; i += 1) value = value * 256 + header[offset + i];
    return value;
  }
  const text = readString(header, offset, length).trim();
  if (text.length === 0) return 0;
  const value = Number.parseInt(text, 8);
  if (!Number.isSafeInteger(value)) {
    throw new InstallerError('bad-tarball', `tar 头的 ${field} 字段不是八进制数：${text}`);
  }
  return value;
}

/** NUL 结尾的定长字符串。 */
function readString(buffer, offset, length) {
  const slice = buffer.subarray(offset, Math.min(offset + length, buffer.length));
  const nul = slice.indexOf(0);
  return (nul >= 0 ? slice.subarray(0, nul) : slice).toString('utf8');
}

function isZeroBlock(block) {
  for (let i = 0; i < block.length; i += 1) if (block[i] !== 0) return false;
  return true;
}

function roundUp(size) {
  return Math.ceil(size / BLOCK) * BLOCK;
}

/**
 * 去掉路径的前 N 段。`stripComponents` 作用在**已校验**的相对路径上，所以
 * `package/../../x` 在读它的名字时就已经被拒了，不会因为剥前缀而变成合法。
 *
 * @param {string} rel
 * @param {number} count
 * @returns {string} 剥完为空时返回 ''（调用方跳过）
 */
function stripComponents(rel, count) {
  if (!Number.isInteger(count) || count <= 0) return rel;
  const parts = rel.split('/');
  if (parts.length <= count) return '';
  return parts.slice(count).join('/');
}

/**
 * 把 tar 里的名字变成「相对目标目录」的安全路径。
 *
 * 拒绝：绝对路径、`..` 段、盘符、反斜杠、NUL、空名。这几个检查不是互相替代的
 * —— `..` 能穿过 `join`，`/etc/x` 能穿过 `join`，`C:x` 在 Windows 语义下是
 * 绝对路径，`a\..\b` 在把 `\` 当分隔符的实现里也能穿。所以全查。
 *
 * @param {string} rawName
 * @returns {string} 规范化后的相对路径（目录不带结尾 `/`）
 */
function safeRelative(rawName) {
  if (typeof rawName !== 'string' || rawName.length === 0) {
    throw new InstallerError('unsafe-entry', '包里有空路径条目');
  }
  // 目录条目允许（也常常）带结尾 `/`；规范化时统一去掉，其余判断与文件一致。
  const name = rawName.replace(/\/+$/, '');
  if (name.includes('\0')) {
    throw new InstallerError('unsafe-entry', `包里的路径含有 NUL：${JSON.stringify(rawName)}`);
  }
  if (name.startsWith('/') || name.startsWith('\\')) {
    throw new InstallerError('unsafe-entry', `包里含有绝对路径（${rawName}），拒绝安装`, { entry: rawName });
  }
  if (/^[A-Za-z]:/.test(name)) {
    throw new InstallerError('unsafe-entry', `包里含有盘符路径（${rawName}），拒绝安装`, { entry: rawName });
  }
  if (name.includes('\\')) {
    throw new InstallerError('unsafe-entry', `包里的路径含有反斜杠（${rawName}），拒绝安装`, { entry: rawName });
  }
  const parts = [];
  for (const part of name.split('/')) {
    if (part.length === 0 || part === '.') continue;
    if (part === '..') {
      throw new InstallerError('unsafe-entry', `包里含有越界路径（${rawName}），拒绝安装`, { entry: rawName });
    }
    parts.push(part);
  }
  return parts.join('/');
}

/**
 * 最后一道：拼出来的绝对路径必须仍在 `root` 里。
 *
 * `safeRelative` 已经保证了这一点，但这里是「真落盘之前」的最后一次判断，
 * 代价是一次字符串比较。
 *
 * @param {string} root 已 resolve 的目标目录
 * @param {string} rel
 * @returns {string}
 */
function containedJoin(root, rel) {
  const abs = path.resolve(root, rel);
  if (abs !== root && !abs.startsWith(root + path.sep)) {
    throw new InstallerError('unsafe-entry', `包里的路径指向目标目录之外（${rel}），拒绝安装`, { entry: rel });
  }
  return abs;
}

/**
 * 流式解一个 tarball 文件（gunzip + untar 边读边写，不把整个 tar 驻留内存）。
 *
 * 内核安装要连续解 400+ 个包，现有 `extractTarGz` 的 `gunzipSync` 会把每个包
 * 的整棵 tar 留在内存里，峰值与 GC 压力在移动端都不可接受。这里沿用完全相同的
 * tar 子集与安全边界（拒绝链接/设备/越界路径、pax/GNU 长名、0644 强制权限），
 * 只是把「先全量解析再写」改成「逐条校验后立即写」：每条 header 与路径在写任何
 * 字节之前已经验过，恶意条目仍不会落盘。
 *
 * @param {string} tgzPath 已通过 SRI 校验的 tarball 路径
 * @param {string} destDir 目标目录（必须已存在）
 * @param {object} [options]
 * @param {AbortSignal} [options.signal]
 * @param {number} [options.stripComponents]
 * @param {boolean} [options.gzip] false 表示未压缩的 .tar（默认 true）
 * @param {number} [options.maxEntries]
 * @param {number} [options.maxTotalBytes]
 * @param {number} [options.maxFileBytes]
 * @param {number} [options.maxUnpackedBytes]
 * @returns {Promise<{files: number, directories: number, bytes: number, warnings: Array<{code: string, message: string}>}>}
 */
export async function streamExtractTgz(tgzPath, destDir, options = {}) {
  const limits = {
    maxEntries: options.maxEntries ?? MAX_ENTRIES,
    maxTotalBytes: options.maxTotalBytes ?? MAX_TOTAL_BYTES,
    maxFileBytes: options.maxFileBytes ?? MAX_FILE_BYTES,
    maxUnpackedBytes: options.maxUnpackedBytes ?? MAX_UNPACKED_BYTES,
    stripComponents: options.stripComponents ?? 1,
  };
  const signal = options.signal;
  const root = path.resolve(destDir);
  const warnings = [];
  let files = 0;
  let directories = 0;
  let bytes = 0;
  let entries = 0;
  let pending = Buffer.alloc(0);
  let unpacked = 0;
  let globalPax = {};
  let pendingPax = null;
  let pendingLongName = null;
  let cur = null; // { type, rel, abs, size, written, fd, meta }

  const input = fs.createReadStream(tgzPath);
  const gunzip = options.gzip === false ? null : zlib.createGunzip();
  const onAbort = () => {
    input.destroy();
    gunzip?.destroy();
    if (cur?.fd !== undefined) fs.closeSync(cur.fd);
  };
  signal?.addEventListener('abort', onAbort, { once: true });

  const ensure = (n) => {
    if (pending.length >= n) return true;
    if (signal?.aborted) throw new InstallerError('network', '已取消解包', { aborted: true });
    return false;
  };
  const take = (n) => {
    const out = pending.subarray(0, n);
    pending = pending.subarray(n);
    return out;
  };
  const finishCurrent = async () => {
    if (!cur) return;
    if (cur.fd !== undefined) {
      await new Promise((resolve, reject) => fs.close(cur.fd, (e) => (e ? reject(e) : resolve())));
      cur.fd = undefined;
    }
    if (cur.type === 'file') files += 1;
    else if (cur.type === 'dir') directories += 1;
    cur = null;
  };

  try {
    for await (const chunk of (gunzip ? input.pipe(gunzip) : input)) {
      if (signal?.aborted) throw new InstallerError('network', '已取消解包', { aborted: true });
      unpacked += chunk.length;
      if (unpacked > limits.maxUnpackedBytes) {
        throw new InstallerError('too-large', `解压后超过上限（${Math.round(limits.maxUnpackedBytes / 1048576)} MB），已中止`);
      }
      pending = pending.length === 0 ? chunk : Buffer.concat([pending, chunk]);

      for (;;) {
        if (cur) {
          const need = cur.size - cur.written;
          if (!ensure(Math.min(need, 65536)) && need > 0) break;
          const part = take(Math.min(need, pending.length));
          cur.written += part.length;
          if (part.length > 0) {
            cur.paxBuf = cur.paxBuf === undefined ? Buffer.from(part) : Buffer.concat([cur.paxBuf, part]);
            if (cur.meta === 'pax') {
              if (cur.written + part.length >= cur.size) pendingPax = parsePax(cur.paxBuf);
            } else if (cur.meta === 'globalPax') {
              if (cur.written + part.length >= cur.size) globalPax = { ...globalPax, ...parsePax(cur.paxBuf) };
            } else if (cur.meta === 'longName') {
              if (cur.written + part.length >= cur.size) pendingLongName = cur.paxBuf.toString('utf8').replace(/\0.*$/, '');
            } else if (cur.type === 'file') {
              await new Promise((resolve, reject) => fs.write(cur.fd, part, 0, part.length, null, (e) => (e ? reject(e) : resolve())));
            }
          }
          if (cur.written < cur.size) break;
          const pad = roundUp(cur.size) - cur.size;
          if (!ensure(pad)) break;
          if (pad > 0) take(pad);
          await finishCurrent();
          continue;
        }

        if (!ensure(BLOCK)) break;
        const header = take(BLOCK);
        if (isZeroBlock(header)) {
          pending = Buffer.alloc(0);
          break;
        }
        verifyChecksum(header, 0);
        const size = readNumeric(header, 124, 12, 'size');
        const typeflag = String.fromCharCode(header[156] || 0x30);
        const magic = readString(header, 257, 6);
        const prefix = magic.startsWith('ustar') ? readString(header, 345, 155) : '';
        let name = readString(header, 0, 100);
        if (prefix.length > 0) name = `${prefix}/${name}`;
        const padded = roundUp(size);
        if (size > limits.maxFileBytes) {
          throw new InstallerError('too-large', `包里的文件太大（${name}：${size} 字节）`, { entry: name });
        }
        const meta = typeflag === 'x' ? 'pax'
          : typeflag === 'g' ? 'globalPax'
            : typeflag === 'L' ? 'longName'
              : (typeflag === 'K' || typeflag === 'V') ? 'skip' : null;
        if (meta) {
          cur = { type: 'meta', meta, size, written: 0, fd: undefined };
          continue;
        }
        if (typeflag === '2' || typeflag === '1') {
          throw new InstallerError('unsafe-entry', `包里含有符号链接/硬链接（${name}），出于安全考虑拒绝安装`, { entry: name });
        }
        if (typeflag === '3' || typeflag === '4' || typeflag === '6') {
          throw new InstallerError('unsafe-entry', `包里含有设备/管道条目（${name}），拒绝安装`, { entry: name });
        }
        const isDir = typeflag === '5' || name.endsWith('/');
        if (!isDir && typeflag !== '0' && typeflag !== '\0' && typeflag !== '7') {
          warnings.push({ code: 'skipped-entry', message: `跳过未知 tar 条目类型 ${JSON.stringify(typeflag)}：${name}` });
          cur = { type: 'skip', size, written: 0, fd: undefined };
          continue;
        }
        const pax = { ...globalPax, ...(pendingPax ?? {}) };
        const rawName = typeof pax.path === 'string' ? pax.path : (pendingLongName ?? name);
        pendingPax = null;
        pendingLongName = null;
        const rel = stripComponents(safeRelative(rawName), limits.stripComponents);
        if (rel.length === 0) {
          cur = { type: 'skip', size, written: 0, fd: undefined };
          continue;
        }
        entries += 1;
        if (entries > limits.maxEntries) {
          throw new InstallerError('too-large', `包里条目数超过上限（${limits.maxEntries}）`);
        }
        if (!isDir) {
          bytes += size;
          if (bytes > limits.maxTotalBytes) {
            throw new InstallerError('too-large', `解压后总大小超过上限（${Math.round(limits.maxTotalBytes / 1048576)} MB）`);
          }
        }
        const abs = containedJoin(root, rel);
        if (isDir) {
          try { fs.mkdirSync(abs, { recursive: true, mode: 0o755 }); }
          catch (e) { throw writeFailure(abs, e); }
          cur = { type: 'dir', size, written: 0, fd: undefined };
          continue;
        }
        try {
          fs.mkdirSync(path.dirname(abs), { recursive: true, mode: 0o755 });
          const fd = fs.openSync(abs, 'w', 0o644);
          cur = { type: 'file', size, written: 0, fd, abs };
        } catch (e) {
          throw writeFailure(abs, e);
        }
      }
    }
    await finishCurrent();
    if (entries === 0) throw new InstallerError('bad-tarball', '包里没有任何文件');
    return { files, directories, bytes, warnings };
  } finally {
    signal?.removeEventListener('abort', onAbort);
    if (cur?.fd !== undefined) fs.closeSync(cur.fd);
    input.destroy();
    gunzip?.destroy();
  }
}
