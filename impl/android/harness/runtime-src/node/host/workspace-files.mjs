// `ctx.workspaceFiles` —— 只读的工作区文件服务。
//
// ── 为什么需要一个专门的模块，而不是让插件直接 require('node:fs') ──────────
// 插件是第三方代码，跑在与宿主同一个进程里。"给它 fs 它就能读 /proc/self/
// environ 拿到宿主的密钥" 不是理论风险：`DSH_HOME/.credentials.yaml` 就在
// 同一个沙箱里。所以这里只开三个只读动作（list / read / stat），并且把
// **根目录**固定成 `DSH_WORKSPACE_ROOT`。
//
// ── 越权防护（这一轮最容易被做错的地方）───────────────────────────────────
// 三道，缺一不可：
//   1. 词法：拒绝绝对路径与 `..` 段（快速失败，也挡住 `../../etc/passwd` 的
//      最直白写法）；
//   2. 规范化：`realpath()` —— `root/link` 指向 `/data` 时，词法检查完全看不出
//      问题，只有 realpath 会把它解开；
//   3. 包含性：realpath 之后必须以 `realRoot + sep` 开头（或正好等于 realRoot）。
//      用 `startsWith(realRoot)` 而不加分隔符是经典漏洞：`/work-evil` 的
//     前缀也是 `/work`。
// 另外：目标不存在时对**父目录**做 realpath —— 否则 `list('nope/../../..')`
// 会因为"目标不存在"跳过 realpath 而漏过检查。
import fsReal from 'node:fs';
import path from 'node:path';

/** 单次 read 的字节上限（1 MiB）。再大就不是"给插件看一眼"能解决的问题了。 */
export const WORKSPACE_MAX_READ_BYTES = 1024 * 1024;

/** 二进制探测窗口：前 8 KB 里出现 NUL 就当二进制。 */
const BINARY_SNIFF_BYTES = 8 * 1024;

export class WorkspaceFileError extends Error {
  constructor(message, { code = 'E_WORKSPACE', path: p = null } = {}) {
    super(message);
    this.name = 'WorkspaceFileError';
    this.code = code;
    this.path = p;
  }
}

const toPosix = (p) => p.split(path.sep).join('/');

/**
 * 只读工作区服务。
 *
 * @param {object} [opts]
 * @param {string|null} [opts.root]  根目录，默认 `process.env.DSH_WORKSPACE_ROOT`
 * @param {object} [opts.fs]         文件系统实现（测试可注入）
 */
export function createWorkspaceFiles({ root = process.env.DSH_WORKSPACE_ROOT ?? null, fs = fsReal } = {}) {
  /** 根的 realpath。根不存在时保留 null：可用性由 `available` 报告。 */
  let realRoot = null;
  let rootError = null;
  if (root) {
    try {
      realRoot = fs.realpathSync(root);
    } catch (e) {
      rootError = e?.code === 'ENOENT' ? 'workspace root does not exist' : (e?.message || String(e));
    }
  } else {
    rootError = 'DSH_WORKSPACE_ROOT is not set';
  }

  const requireRoot = () => {
    if (realRoot) return realRoot;
    throw new WorkspaceFileError(rootError || 'workspace unavailable', { code: 'E_NO_WORKSPACE' });
  };

  /**
   * 把一个相对路径解析成根内的绝对路径，越界就抛。
   *
   * @param {string} rel
   * @param {object} [o]
   * @param {boolean} [o.mustExist] true = 目标本身必须存在（read/stat）
   * @returns {string} 真实路径（已解符号链接）
   */
  function resolveInside(rel, { mustExist = false } = {}) {
    const base = requireRoot();
    const raw = rel === undefined || rel === null || rel === '' ? '.' : rel;
    if (typeof raw !== 'string') {
      throw new WorkspaceFileError('path must be a string', { code: 'E_INVALID_PATH' });
    }
    if (raw.includes('\0')) {
      throw new WorkspaceFileError('path contains a NUL byte', { code: 'E_INVALID_PATH', path: raw });
    }
    // 绝对路径直接拒：没有任何合法理由需要它，而放行就要处理 `//`、盘符、
    // `file:` 前缀等一堆变体。
    if (path.isAbsolute(raw) || /^[a-zA-Z]:[\\/]/.test(raw)) {
      throw new WorkspaceFileError('absolute paths are not allowed', { code: 'E_PATH_ESCAPE', path: raw });
    }
    const lexical = path.resolve(base, raw);
    // 词法闸：先按字符串判一次，挡掉最直白的 `..`（也挡 Windows 反斜杠）。
    const relFromBase = path.relative(base, lexical);
    if (relFromBase.startsWith('..') || path.isAbsolute(relFromBase)) {
      throw new WorkspaceFileError('path escapes the workspace root', { code: 'E_PATH_ESCAPE', path: raw });
    }

    // 规范化闸：目标存在 → 解它自己；不存在 → 解最近的存在祖先。
    let probe = lexical;
    let real;
    for (let i = 0; i < 64; i += 1) {          // 64 层足够，同时防止环路
      try {
        real = fs.realpathSync(probe);
        if (probe !== lexical) {
          // realpath 只解到祖先，把剩下的相对段接回去（它们不可能再含 `..`，
          // 上面已经拒绝过）。
          real = path.join(real, path.relative(probe, lexical));
        }
        break;
      } catch (e) {
        if (e?.code !== 'ENOENT') throw new WorkspaceFileError(e?.message || String(e), { code: 'E_IO', path: raw });
        if (mustExist) {
          throw new WorkspaceFileError(`not found: ${raw}`, { code: 'E_NOT_FOUND', path: raw });
        }
        const parent = path.dirname(probe);
        if (parent === probe) {
          throw new WorkspaceFileError('cannot resolve path inside workspace', { code: 'E_PATH_ESCAPE', path: raw });
        }
        probe = parent;
      }
    }
    if (!real) throw new WorkspaceFileError('cannot resolve path inside workspace', { code: 'E_PATH_ESCAPE', path: raw });

    // 包含性闸：必须是根本身或以 `根 + 分隔符` 开头。
    if (real !== base && !real.startsWith(base + path.sep)) {
      throw new WorkspaceFileError('path escapes the workspace root (symlink target)', { code: 'E_PATH_ESCAPE', path: raw });
    }
    return real;
  }

  const entryOf = (name, abs) => {
    let st;
    try {
      st = fs.lstatSync(abs);
    } catch (e) {
      return null;
    }
    const type = st.isDirectory() ? 'dir' : st.isFile() ? 'file' : st.isSymbolicLink() ? 'symlink' : 'other';
    return {
      name,
      path: toPosix(path.relative(requireRoot(), abs)),
      type,
      size: st.isDirectory() ? 0 : st.size,
      mtimeMs: Math.round(st.mtimeMs ?? st.mtime?.getTime?.() ?? 0),
    };
  };

  const service = {
    /** 根目录绝对路径；不可用时 null。 */
    get root() {
      return realRoot ? toPosix(realRoot) : null;
    },
    /** 名字（路径基名），不可用时 null。 */
    get name() {
      return realRoot ? path.basename(realRoot) : null;
    },
    /** 能不能用：没有 DSH_WORKSPACE_ROOT 或根不存在都是 false，原因在 `reason`。 */
    get available() {
      return !!realRoot;
    },
    get reason() {
      return realRoot ? null : rootError;
    },
    /** 只读：显式告诉插件它拿不到写能力，别去试。 */
    readonly: true,

    /**
     * 把相对路径解析成根内**真实**绝对路径，越界就抛。
     *
     * 给宿主自己的兄弟服务用（`uiWorkspace.createDirectory` 要在建目录前
     * 复用同一套三道闸），**不挂给插件**：插件拿到的 `ctx.workspaceFiles`
     * 只有 list / read / stat 三个动作。
     *
     * @param {string} rel
     * @param {{mustExist?: boolean}} [o]
     * @returns {string}
     */
    resolveInside: (rel, o) => resolveInside(rel, o),

    /**
     * 列目录（不递归）。
     * @param {string} [rel] 相对根的路径，默认根
     * @returns {{path: string, entries: Array<{name,path,type,size,mtimeMs}>}}
     */
    list(rel = '.') {
      const abs = resolveInside(rel, { mustExist: true });
      let names;
      try {
        names = fs.readdirSync(abs);
      } catch (e) {
        if (e?.code === 'ENOTDIR') {
          throw new WorkspaceFileError(`not a directory: ${rel}`, { code: 'E_NOT_DIR', path: rel });
        }
        throw new WorkspaceFileError(e?.message || String(e), { code: 'E_IO', path: rel });
      }
      const entries = [];
      for (const n of names) {
        const e = entryOf(n, path.join(abs, n));
        if (e) entries.push(e);
      }
      // 目录在前、同类按名字：与文件管理器一致的稳定顺序（readdir 顺序不保证）。
      entries.sort((a, b) => (a.type === b.type ? (a.name < b.name ? -1 : a.name > b.name ? 1 : 0)
        : (a.type === 'dir' ? -1 : b.type === 'dir' ? 1 : 0)));
      return { path: toPosix(rel && rel !== '.' ? rel : '.'), entries };
    },

    /**
     * 读文本文件。
     * @param {string} rel
     * @returns {{path: string, text: string, bytes: number, truncated: boolean, encoding: 'utf8', limit: number}}
     */
    read(rel) {
      const abs = resolveInside(rel, { mustExist: true });
      let st;
      try {
        st = fs.statSync(abs);
      } catch (e) {
        throw new WorkspaceFileError(e?.message || String(e), { code: 'E_IO', path: rel });
      }
      if (st.isDirectory()) {
        throw new WorkspaceFileError(`is a directory: ${rel}`, { code: 'E_IS_DIR', path: rel });
      }
      const take = Math.min(st.size, WORKSPACE_MAX_READ_BYTES);
      const fd = fs.openSync(abs, 'r');
      let buf;
      try {
        buf = Buffer.alloc(take);
        const read = fs.readSync(fd, buf, 0, take, 0);
        buf = buf.subarray(0, read);
      } finally {
        fs.closeSync(fd);
      }
      const head = buf.subarray(0, Math.min(buf.length, BINARY_SNIFF_BYTES));
      if (head.includes(0)) {
        throw new WorkspaceFileError(`binary file (NUL byte): ${rel}`, { code: 'E_BINARY', path: rel });
      }
      const text = buf.toString('utf8');
      return {
        path: toPosix(rel),
        text,
        bytes: buf.length,
        truncated: st.size > buf.length,
        encoding: 'utf8',
        limit: WORKSPACE_MAX_READ_BYTES,
      };
    },

    /**
     * 元信息。
     * @param {string} rel
     * @returns {{path: string, name: string, type: string, size: number, mtimeMs: number}}
     */
    stat(rel) {
      const abs = resolveInside(rel, { mustExist: true });
      let st;
      try {
        st = fs.statSync(abs);
      } catch (e) {
        throw new WorkspaceFileError(e?.message || String(e), { code: 'E_IO', path: rel });
      }
      const type = st.isDirectory() ? 'dir' : st.isFile() ? 'file' : 'other';
      return {
        path: toPosix(rel),
        name: path.basename(abs),
        type,
        size: st.isDirectory() ? 0 : st.size,
        mtimeMs: Math.round(st.mtimeMs ?? st.mtime?.getTime?.() ?? 0),
      };
    },
  };
  return service;
}

export default { createWorkspaceFiles, WorkspaceFileError, WORKSPACE_MAX_READ_BYTES };
