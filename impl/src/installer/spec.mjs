// 安装 spec 的解析：只接受 registry 上能查到的 npm 包名。
//
// ── 为什么单独一个文件 ──────────────────────────────────────────────────────
// 「这个字符串能不能装」是内置安装器唯一一条可以**在联网之前**给出答案的判断。
// 手机上没有 git、没有构建链、app 数据目录挂 noexec（下载什么都跑不起来），
// 所以 pnpm 认的那一半 spec 形式在这里全部无法实现。与其让它们走到「下载失败」
// 或者更糟的「装了一半」，不如在解析阶段就带着原因拒绝 —— 界面拿到的是一句
// 用户能读懂的话，而不是一句 pnpm 的 stderr。
//
// ── 为什么要 InstallerError ─────────────────────────────────────────────────
// 错误类型放在这里而不是再开一个 errors.mjs：本模块是整条安装链的叶子，任何
// 模块都可以 import 它而不引入回环（index → install → registry → fetch → spec）。
// 错误码与 pnpm 路径的 `ManagementFailure` / `packageResult.kind` 同名，桥把两条
// 路径的结果拼成同一种帧，界面不需要知道包是哪个安装器装上的。

/** 一次安装里所有失败都带 code，桥与界面按 code 决定文案。 */
export class InstallerError extends Error {
  /**
   * @param {string} code 与 pnpm 路径对齐的失败码（见 docs/02-protocol.md）
   * @param {string} message 给用户看的一句话（中文），不要放英文 stderr
   * @param {object} [details] 附加字段（name / version / entry …），会原样挂在 error 上
   */
  constructor(code, message, details = {}) {
    super(message);
    this.name = 'InstallerError';
    this.code = code;
    Object.assign(this, details);
  }
}

/**
 * 带协议的 spec 前缀 → 拒绝原因。
 *
 * 顺序有意义：`git+https` 必须排在 `https` 前面，否则会被当成「远程 tarball」，
 * 虽然两者都拒绝，但给用户的理由不同（一个是「没有 git」，一个是「不装任意 URL」）。
 */
const UNSUPPORTED_PREFIXES = [
  ['git+', 'git 地址'],
  ['git:', 'git 地址'],
  ['git@', 'git 地址'],
  ['ssh:', 'git 地址'],
  ['github:', 'git 地址'],
  ['gitlab:', 'git 地址'],
  ['bitbucket:', 'git 地址'],
  ['gist:', 'git 地址'],
  ['https:', '远程 URL'],
  ['http:', '远程 URL'],
  ['file:', '本地目录'],
  ['link:', '本地目录'],
  ['portal:', '本地目录'],
  ['workspace:', '本地目录'],
  ['npm:', 'npm 别名'],
];

/** `user/repo` 形式的 GitHub 简写（scoped 包已经在解析前分流，不会走到这里）。 */
const HOSTED_SHORTHAND = /^[^@/\s]+\/[^@/\s]+(?:#.*)?$/;

/**
 * npm 的包名规则（validate-npm-package-name 的一份保守实现）。
 *
 * 保守是刻意的：这里放过一个奇怪的名字，后面就会变成一条 URL 或者一个目录名。
 * 真正的新包不会用大写/空格/百分号，而老包名也都在这个集合里。
 */
const NAME_PATTERN = /^(?:@[a-z0-9-~][a-z0-9-._~]*\/)?[a-z0-9-~][a-z0-9-._~]*$/;

/** 一个看起来像「本地路径」的版本位（registry 上不存在这种版本）。 */
const PATH_LIKE = /^(?:\.{0,2}\/|~\/|[A-Za-z]:[\\/]|\\\\)/;

/**
 * 解析一条安装 spec。
 *
 * @param {string} input 用户输入（界面里的那一个输入框）
 * @returns {{raw: string, name: string, range: string}} range 缺省为 `latest`
 * @throws {InstallerError} `invalid-spec`（空 / 以 - 开头）或 `unsupported-spec`（带原因）
 */
export function parseSpec(input) {
  const raw = typeof input === 'string' ? input.trim() : '';
  if (raw.length === 0) {
    throw new InstallerError('invalid-spec', '需要包名，例如 dsh-plugin-weather 或 @scope/name@1.2.3');
  }
  // `-` 开头是 pnpm/npm 的选项位，放过去等于把用户输入当命令行参数。
  if (raw.startsWith('-')) {
    throw new InstallerError('invalid-spec', `包名不能以 - 开头：${raw}`);
  }

  const lower = raw.toLowerCase();
  for (const [prefix, kind] of UNSUPPORTED_PREFIXES) {
    if (!lower.startsWith(prefix)) continue;
    // `https://…#tag` 与 `https://…/repo.git` 都是 git，理由要说准。
    const kindText = /\.git(?:#|$)/.test(lower) ? 'git 地址' : kind;
    throw new InstallerError(
      'unsupported-spec',
      `${describeUnsupported(kindText)}：${raw}`,
      { spec: raw, reason: kindText },
    );
  }

  // 本地目录：`./x` `../x` `/x` `~/x` `C:\x` `\\server\x`
  if (PATH_LIKE.test(raw)) {
    throw new InstallerError(
      'unsupported-spec',
      `${describeUnsupported('本地目录')}：${raw}`,
      { spec: raw, reason: '本地目录' },
    );
  }
  // 反斜杠在 Android 上是合法文件名字符，但 tar 里它只会是恶意/损坏的路径。
  if (raw.includes('\\')) {
    throw new InstallerError(
      'unsupported-spec',
      `包名里不能有反斜杠：${raw}`,
      { spec: raw, reason: '本地目录' },
    );
  }

  const { name, range } = splitNameAndRange(raw);
  // `user/repo` 是 pnpm 的 GitHub 简写。它必须先于包名校验判定，否则用户
  // 看到的会是「不是合法的包名」—— 那没说清真正的原因。
  if (HOSTED_SHORTHAND.test(raw)) {
    throw new InstallerError(
      'unsupported-spec',
      `${describeUnsupported('git 地址')}：${raw}`,
      { spec: raw, reason: 'git 地址' },
    );
  }
  if (!NAME_PATTERN.test(name)) {
    throw new InstallerError(
      'unsupported-spec',
      `不是合法的 npm 包名：${name}`,
      { spec: raw, reason: '包名不合法' },
    );
  }

  const wanted = range.length === 0 ? 'latest' : range;
  if (PATH_LIKE.test(wanted) || wanted.includes('/') || wanted.includes(':') || wanted.includes('#')) {
    throw new InstallerError(
      'unsupported-spec',
      `版本位不是版本：${wanted}（这里只接受 semver 范围或 dist-tag）`,
      { spec: raw, reason: '版本位' },
    );
  }
  // 版本位的字符集卡在这里，具体能不能满足交给 semver（registry.mjs）。
  if (!/^[0-9A-Za-z.*^~<>=|+, -]+$/.test(wanted)) {
    throw new InstallerError(
      'unsupported-spec',
      `无法识别的版本范围：${wanted}`,
      { spec: raw, reason: '版本位' },
    );
  }
  return { raw, name, range: wanted };
}

/**
 * `name@range` / `@scope/name@range` / `name` 的切分。
 *
 * scoped 包名自带一个 `@`，所以不能简单 split('@')：`@scope/name@1.2.3` 要在
 * 第一个 `/` 之后再找 `@`，否则拿到的 name 是空串。
 *
 * @param {string} raw 已 trim 的 spec
 * @returns {{name: string, range: string}}
 */
function splitNameAndRange(raw) {
  if (raw.startsWith('@')) {
    const slash = raw.indexOf('/');
    if (slash < 0) return { name: raw, range: '' };
    const at = raw.indexOf('@', slash + 1);
    if (at < 0) return { name: raw, range: '' };
    return { name: raw.slice(0, at), range: raw.slice(at + 1) };
  }
  const at = raw.indexOf('@');
  if (at < 0) return { name: raw, range: '' };
  return { name: raw.slice(0, at), range: raw.slice(at + 1) };
}

/**
 * 给用户的一句话：为什么这一类 spec 装不了，以及能怎么做。
 *
 * 这段话会原样出现在安装对话框里（Flutter 侧 errorMessage），所以不写术语，
 * 写「这台设备做不到什么」。
 *
 * @param {string} kind `git 地址` / `远程 URL` / `本地目录` / `npm 别名`
 * @returns {string}
 */
export function describeUnsupported(kind) {
  switch (kind) {
    case 'git 地址':
      return '不支持 git 地址（手机上没有 git，内置安装器只从 npm registry 取包）';
    case '远程 URL':
      return '不支持直接装远程 URL（请用 registry 上的包名：name 或 name@version）';
    case '本地目录':
      return '不支持本地目录 / file: 链接（设备上无法把本机目录映射进 app 的私有目录）';
    case 'npm 别名':
      return '不支持 npm: 别名（请直接写目标包名）';
    default:
      return '暂不支持这种安装地址';
  }
}
