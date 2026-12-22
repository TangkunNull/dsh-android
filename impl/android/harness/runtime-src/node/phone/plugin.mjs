// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

/**
 * 「手机助手」的 cordis 插件：把原生侧的能力注册成 14 个工具
 * （8 个无障碍工具 + 7 个虚拟屏工具）。
 *
 * 形状与上游工具插件一致（`export { name, inject, apply }` + `ctx.tools.register(
 * defineTool(...))`），参考 `@deepseek-ai/dsh-tool-todo`。
 *
 * ## 这一层的职责边界
 *
 * 它只做四件事：拼模型可见的 schema/描述、把参数翻译成服务端的形状、把错误码
 * 翻译成模型能行动的中文、把截图落成「图片块或文件路径」。**不**判断该不该执行
 * —— 受保护名单、总开关、无障碍状态都由原生侧判定，因为那些状态的唯一真值在
 * 那边；在 JS 里复述一遍，只会在两边不一致时给出「以为拦住了其实没拦」的假象。
 *
 * ## 系统性提示
 *
 * `systemPrompt.section` 里写的是**行为约束**（先读屏、敏感操作交还用户、
 * 三分钟规则），与工具描述互相补充：工具描述在每次调用可见，系统提示在整轮可见。
 * 两处都写，是因为模型可能在长会话里忘掉工具描述，而屏幕操作是不可撤销的。
 */

import { mkdirSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { callPhoneTool, readPhoneSettings } from './client.mjs';
import { createApprovalGate } from './approval.mjs';

/** 插件标识。cordis 用它在诊断里认人，与 profile 里的 `name` 一致。 */
const name = 'phone-control';

/**
 * 需要的服务：工具注册表 + 系统提示注册表 + 用户审批。
 *
 * `approval` 是**必需**的：确认档位为 each/session 时没有它就问不了用户，而
 * 「问不了就当同意」是这一层最不能有的行为。组合里缺它时插件不会加载，比加载了
 * 却悄悄放行好 —— 后者用户完全看不出来。
 */
const inject = ['tools', 'systemPrompt', 'approval'];


/**
 * 系统提示段落顺序。
 *
 * 不调 `ctx.systemPrompt.getSectionOrder(...)`：那张中央表里没有我们的键，
 * 传未知键会得到 `undefined`，而 `section()` 明确拒绝非有限数。取 3050 是刻意的
 * —— 紧挨 `TOOL_COMPUTER_USE`(3000) 之后、`MCP_SERVERS`(3100) 之前：同一类
 * 「操作真实界面」的约束应该连在一起读。
 */
const SECTION_ORDER = 3050;

/** 所有工具共享的行为约束（写进系统提示）。 */
const SAFETY_SECTION = [
  '你在操作一台真实的 Android 手机。屏幕操作不可撤销，遵守以下规则：',
  '1. 动手前先 phone_screen 读一次界面，按返回的节点定位控件；不要凭记忆点坐标。',
  '2. 坐标一律以 phone_screen 返回的 screen.width / screen.height 为基准（物理像素，左上角原点）。',
  '3. 密码、短信验证码、支付确认、系统设置（含权限、无障碍、开发者选项）永远交还用户本人完成：',
  '   不要代填、不要代按、不要用截图去读这些界面。遇到这类界面就停下来说明原因。',
  '4. phone_screen 返回里的 confirm 是用户选择的确认档位：each 表示每一步都会弹审批，',
  '   session 表示本会话已经批准过一次，always 表示不再询问。审批由宿主界面弹出，',
  '   你不需要在对话里再问一遍；被拒绝时工具会返回 phone-approval-denied，不要重试同一个动作。',
  '5. 连续 3 分钟没有新的操作请求就视为任务结束，不要继续试探界面。',
  '6. 虚拟屏（virtual_*）里跑的是另一个应用，坐标基准是虚拟屏的 width/height，不是手机主屏；',
  '   只做过 virtual_open 之后才能用 virtual_tap / virtual_swipe / virtual_text。',
  '   中文输入由内置「DSH 输入法」提交，需要输入框真的获得焦点：ime-commit-timeout 时先点一下输入框再试一次，',
  '   不要连续重试；ime-unavailable 说明用户还没启用它，停下来告知即可。',
  '7. 虚拟屏依赖 shell 通道（Shizuku 或无线调试）。返回 phone-shell-unavailable 时，',
  '   说明用户还没配置 —— 停下来告知怎么配，不要换着姿势重试。',
].join('\n');

/**
 * 每个工具描述尾部都会带的三条规则。
 *
 * 为什么逐条重复而不只写进系统提示：工具描述是**每次调用**都随 schema 一起发给
 * 模型的，系统提示只在会话开头组装一次。长会话里模型最容易忘的就是「先看一眼
 * 再点」和「这不归我干」，而这两条错了的代价不可撤销。
 */
const RULES = '规则：① 先 phone_screen 确认当前界面，不要凭记忆点坐标；'
  + '② 坐标以 phone_screen 返回的 screen.width/screen.height 为基准（物理像素，左上角原点）；'
  + '③ 密码、验证码、支付与系统设置不得代做，遇到就停手交还用户。';

/**
 * 虚拟屏工具共享的三条规则。
 *
 * 与 [RULES] 分开写而不是拼在一起：虚拟屏的坐标基准**不是**物理屏幕，而是虚拟屏
 * 自己的 width/height。两套坐标混着说，模型最容易犯的错就是把主屏坐标点进小窗。
 */
const VIRTUAL_RULES = '规则：① 坐标一律以 virtual_screen 返回的 width/height 为基准（虚拟屏像素，左上角原点），'
  + '不是手机物理屏幕的坐标；② 看不到画面或不确定当前界面时，先调 virtual_screen 看一眼，不要凭记忆点；'
  + '③ 没有可用 shell 通道时这些工具会返回 phone-shell-unavailable，'
  + '此时应提示用户去「设置 → 手机助手 → 虚拟屏」安装 Shizuku 或做无线调试配对，不要反复重试。';

/** 把 JS 值渲染成模型看到的文本块。 */
function textBlock(text) {
  return [{ type: 'text', text }];
}

/** 服务端返回的 `data` 直接序列化：字段名就是契约，不再翻译一层。 */
function jsonBlock(value) {
  return [{ type: 'text', text: JSON.stringify(value) }];
}

/**
 * 截图落盘目录：优先 `DSH_WORKSPACE_ROOT`（宿主给的模型可写树），否则
 * `<DSH_WORK_DIR>/workspace`。与 profile 的 sandbox-policy 用的是同一个根，
 * 所以写进去的文件模型后续能用 fs 工具读到。
 */
function screenshotDir() {
  const root = process.env.DSH_WORKSPACE_ROOT
    || path.join(process.env.DSH_WORK_DIR ?? process.cwd(), 'workspace');
  const dir = path.join(root, 'phone');
  mkdirSync(dir, { recursive: true });
  return dir;
}

/**
 * 截图结果的图片块。
 *
 * 两种投递方式，按可用性降级：
 *   1. `ctx.attachments.saveImage` —— 图片进入附件库，模型真的「看见」这张图；
 *   2. 落盘到 workspace，返回路径 —— 模型可以用 `read_image` 再读，或直接告诉
 *      用户文件在哪。
 *
 * 为什么一定要有第二种：设备上 attachments 依赖的图片处理链（sharp）在
 * Android 上没有预编译产物，`saveImage` 可能直接抛。那时返回一张「看不见的图」
 * 比返回路径更糟 —— 模型会以为自己看过了。
 */
async function saveScreenshot(ctx, data) {
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const file = path.join(screenshotDir(), `shot-${stamp}.png`);
  const bytes = Buffer.from(String(data.dataBase64 ?? ''), 'base64');
  if (bytes.length === 0) throw new Error('截图返回为空（dataBase64 缺失）');
  writeFileSync(file, bytes);
  const value = {
    path: file,
    width: Number(data.width) || 0,
    height: Number(data.height) || 0,
    bytes: bytes.length,
    mediaType: 'image/png',
  };
  const attachments = typeof ctx.get === 'function' ? ctx.get('attachments') : undefined;
  if (attachments !== undefined && typeof attachments.saveImage === 'function') {
    try {
      const ref = await attachments.saveImage({
        data: bytes,
        mediaType: 'image/png',
        name: 'phone-screenshot.png',
      });
      value.attachment = {
        attachmentId: ref.attachmentId,
        mediaType: ref.mediaType,
        bytes: ref.bytes,
        width: ref.width,
        height: ref.height,
        ...(ref.name === undefined ? {} : { name: ref.name }),
      };
    } catch (error) {
      // 不抛：截图已经落盘，路径仍然有用。把原因带回给模型，便于它换用 read_image。
      value.attachmentError = String(error?.message ?? error);
    }
  }
  return value;
}

/** 截图工具的输出投影：有附件就发图片块，没有就给路径 + 说明。 */
function screenshotBlocks(value) {
  const header = `截图 ${value.width}x${value.height}px（${value.bytes} 字节），已保存到 ${value.path}`;
  if (value.attachment === undefined) {
    const why = value.attachmentError === undefined ? '' : `（附件服务不可用：${value.attachmentError}）`;
    return textBlock(`${header}${why}\n需要看图时用 read_image 读这个路径。`);
  }
  return [
    { type: 'text', text: header },
    { type: 'image', attachment: value.attachment },
  ];
}

/**
 * 把虚拟屏的一帧落盘（`workspace/phone/virtual-*.png`）并尽量挂成图片附件。
 *
 * 与 [saveScreenshot] 共用同一套降级策略，区别只有一个：虚拟屏的返回里没有
 * `width/height` 之外的信息，`foreground` 这类元数据要原样带回给模型
 * （它决定了模型下一步「该点哪里」）。
 */
async function saveVirtualFrame(ctx, data) {
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const file = path.join(screenshotDir(), `virtual-${stamp}.png`);
  const bytes = Buffer.from(String(data.dataBase64 ?? ''), 'base64');
  if (bytes.length === 0) throw new Error('虚拟屏返回为空（dataBase64 缺失）');
  writeFileSync(file, bytes);
  const value = {
    path: file,
    width: Number(data.width) || 0,
    height: Number(data.height) || 0,
    bytes: bytes.length,
    displayId: Number(data.displayId) || 0,
    displayPath: String(data.displayPath ?? ''),
    foreground: String(data.foreground ?? ''),
    mediaType: 'image/png',
  };
  const attachments = typeof ctx.get === 'function' ? ctx.get('attachments') : undefined;
  if (attachments !== undefined && typeof attachments.saveImage === 'function') {
    try {
      const ref = await attachments.saveImage({
        data: bytes,
        mediaType: 'image/png',
        name: 'virtual-screen.png',
      });
      value.attachment = {
        attachmentId: ref.attachmentId,
        mediaType: ref.mediaType,
        bytes: ref.bytes,
        width: ref.width,
        height: ref.height,
        ...(ref.name === undefined ? {} : { name: ref.name }),
      };
    } catch (error) {
      value.attachmentError = String(error?.message ?? error);
    }
  }
  return value;
}

/** 虚拟屏截图的输出投影：有附件就发图片块，没有就给路径 + 元数据。 */
function virtualScreenshotBlocks(value) {
  const header = `虚拟屏 ${value.width}x${value.height}px（display ${value.displayId}，`
    + `${value.displayPath || '未知路径'}），前台 ${value.foreground || '未知'}`
    + `；画面已保存到 ${value.path}`;
  if (value.attachment === undefined) {
    const why = value.attachmentError === undefined ? '' : `（附件服务不可用：${value.attachmentError}）`;
    return textBlock(`${header}${why}\n需要看图时用 read_image 读这个路径。`);
  }
  return [
    { type: 'text', text: header },
    { type: 'image', attachment: value.attachment },
  ];
}

/**
 * 插件入口。
 *
 * @param {any} ctx cordis 上下文（已注入 `tools` 与 `systemPrompt`）。
 */
function apply(ctx) {
  /**
   * 审批闸门。`resolveApproval` 每次现取：服务可能因热重载而换过实例，
   * 在 apply 时抓一个引用会对着一个已 dispose 的对象发请求。
   */
  const gate = createApprovalGate({
    readSettings: () => readPhoneSettings(),
    resolveApproval: () => (typeof ctx.get === 'function' ? ctx.get('approval') : ctx.approval),
    // 前台包名只用于审批文案。读失败（无障碍没开、运行时刚重启）返回空串，
    // 绝不让它变成一次失败 —— 见 approval.mjs 的说明。
    foreground: async () => {
      const data = await callPhoneTool('foreground', {}, { timeoutMs: 5_000 });
      return typeof data?.package === 'string' ? data.package : '';
    },
  });

  /** 会改变手机状态的调用先过闸门。只读类工具在闸门内部直接放行。 */
  const allow = (tool, args, exec) => gate.ensure({ tool, args, exec });

  ctx.systemPrompt.section({
    name: 'tool:phone-control',
    order: SECTION_ORDER,
    text: SAFETY_SECTION,
  });

  ctx.tools.register(defineTool({
    name: 'phone_screen',
    description:
      '读取当前手机屏幕：返回屏幕尺寸与扁平化的控件列表（id/text/desc/bounds/clickable/editable/className/package）。'
      + '这是所有屏幕操作的起点。返回里的 confirm 是用户的确认档位（each/session/always），'
      + 'each 时先和用户确认再动手。敏感信息（银行卡号、身份证号、手机号）已打码。'
      + RULES,
    parameters: {
      includeScreenshot: {
        type: 'boolean',
        description: '同时截一张图（会多花时间与上下文；只在文字节点不足以判断时使用）',
      },
    },
    output: {
      schema: { type: 'json' },
      render: (_args, value) => {
        const blocks = jsonBlock(value);
        const attachment = value?.screenshot?.attachment;
        if (attachment === undefined) return blocks;
        return [...blocks, { type: 'image', attachment }];
      },
    },
    timeoutMs: 30_000,
    isConcurrencySafe: () => false,
    async execute(args) {
      const data = await callPhoneTool('screen', { includeScreenshot: args.includeScreenshot === true });
      if (args.includeScreenshot !== true) return data;
      // 读屏成功之后才补截图；截图失败**不能**把读屏一起判失败 —— 用户要的是界面
      // 内容，而截图在 Android 10 或投影模式下本来就不可用。失败原因随结果返回，
      // 模型据此决定要不要改用别的判断方式。
      try {
        const shot = await callPhoneTool('screenshot', {});
        return { ...data, screenshot: await saveScreenshot(ctx, shot) };
      } catch (error) {
        return { ...data, screenshotError: String(error?.message ?? error) };
      }
    },
  }));

  ctx.tools.register(defineTool({
    name: 'phone_tap',
    description: `点击屏幕坐标。${RULES}`,
    parameters: {
      x: { type: 'integer', required: true, description: '横坐标（像素）' },
      y: { type: 'integer', required: true, description: '纵坐标（像素）' },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 20_000,
    isConcurrencySafe: () => false,
    async execute(args, exec) {
      await allow('phone_tap', args, exec);
      return callPhoneTool('tap', { x: args.x, y: args.y });
    },
  }));

  ctx.tools.register(defineTool({
    name: 'phone_swipe',
    description: `从一点滑到另一点（滚动、翻页、拖拽）。滑动距离小于 100px 时很多 ROM 不认，滚不动就先加大距离。${RULES}`,
    parameters: {
      from: {
        type: 'object',
        additionalProperties: false,
        required: true,
        properties: {
          x: { type: 'integer', required: true, description: '起点横坐标' },
          y: { type: 'integer', required: true, description: '起点纵坐标' },
        },
      },
      to: {
        type: 'object',
        additionalProperties: false,
        required: true,
        properties: {
          x: { type: 'integer', required: true, description: '终点横坐标' },
          y: { type: 'integer', required: true, description: '终点纵坐标' },
        },
      },
      durationMs: {
        type: 'integer',
        description: '手势时长，默认 300ms；小于 20ms 会被钳到 20ms',
      },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 20_000,
    isConcurrencySafe: () => false,
    async execute(args, exec) {
      await allow('phone_swipe', args, exec);
      return callPhoneTool('swipe', {
        from: args.from,
        to: args.to,
        durationMs: args.durationMs ?? 300,
      });
    },
  }));

  ctx.tools.register(defineTool({
    name: 'phone_text',
    description:
      '往当前获得焦点的输入框写入文本（ACTION_SET_TEXT）。中文、emoji 与任意 Unicode 都可以：'
      + '先试无障碍写入，输入框拒绝时自动改用内置的「DSH 输入法」提交（会短暂切换输入法再切回）。'
      + '先用 phone_tap 点中输入框；写入会**替换**原有内容，不是追加。'
      + '返回里的 via 说明走了哪条路（accessibility / ime）。'
      + '返回 ime-unavailable 表示 DSH 输入法没在系统设置里启用 —— 让用户去「设置 → 手机助手 → 高级」点那一行，不要换着姿势重试。'
      + '密码、验证码、支付金额不要用这个工具代填 —— 交还用户。'
      + RULES,
    parameters: {
      text: { type: 'string', required: true, description: '要写入的完整文本' },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 20_000,
    isConcurrencySafe: () => false,
    async execute(args, exec) {
      if (typeof args.text !== 'string') throw new Error('text 必须是字符串');
      await allow('phone_text', args, exec);
      return callPhoneTool('text', { text: args.text });
    },
  }));

  ctx.tools.register(defineTool({
    name: 'phone_key',
    description:
      '发送系统按键：back（返回）/ home（回桌面）/ recents（最近任务）/ enter（在输入框上回车）。'
      + 'delete 不支持（没有全局退格，且会丢光标）；需要删字时用 phone_text 整段重写。'
      + RULES,
    parameters: {
      key: {
        type: 'string',
        required: true,
        enum: ['back', 'home', 'recents', 'enter', 'delete'],
        description: '按键名。delete 会被明确拒绝并给出替代方案',
      },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 20_000,
    isConcurrencySafe: () => false,
    async execute(args, exec) {
      await allow('phone_key', args, exec);
      return callPhoneTool('key', { key: args.key });
    },
  }));

  ctx.tools.register(defineTool({
    name: 'phone_screenshot',
    description:
      '截取当前屏幕。成功时返回图片（或图片文件路径）；失败会说明原因：'
      + 'Android 11 及以上默认走无障碍截图，直接截、不弹窗；Android 10 及以下首次会自动'
      + '弹一次系统录屏授权并保持（用户拒绝或超时返回 projection-denied / projection-timeout，'
      + '可再问用户是否允许录屏）。'
      + '禁止在密码、验证码、支付、系统设置界面截图 —— 这些界面交还用户。'
      + RULES,
    parameters: {},
    output: { schema: { type: 'json' }, render: (_args, value) => screenshotBlocks(value) },
    timeoutMs: 25_000,
    isConcurrencySafe: () => false,
    async execute() {
      const data = await callPhoneTool('screenshot', {});
      return saveScreenshot(ctx, data);
    },
  }));

  ctx.tools.register(defineTool({
    name: 'phone_open_app',
    description:
      '按包名或应用名启动一个应用。受保护名单里的应用（系统设置、安装器、支付与银行）'
      + '不允许启动，会返回 phone-app-protected。不知道包名先用 phone_apps。'
      + RULES,
    parameters: {
      app: { type: 'string', required: true, description: '包名（com.example.app）或应用显示名' },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 20_000,
    isConcurrencySafe: () => false,
    async execute(args, exec) {
      await allow('phone_open_app', args, exec);
      // 受保护名单的二次拦截在原生侧（PhoneAppLauncher.open）：审批通过 ≠ 允许
      // 启动受保护应用。放在审批**之后**是刻意的 —— 用户先看到「要启动微信」，
      // 点允许，再由原生拒绝并说明原因；反过来则是「没问就直接拒」，用户无从判断。
      return callPhoneTool('open_app', { app: args.app });
    },
  }));

  ctx.tools.register(defineTool({
    name: 'phone_apps',
    description:
      '列出当前可以启动的应用（名称 + 包名）。受保护名单里的应用不会出现在结果里。'
      + '这是 phone_open_app 的输入来源。'
      + RULES,
    parameters: {},
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 20_000,
    isConcurrencySafe: () => true,
    async execute() {
      return callPhoneTool('apps', {});
    },
  }));

  // ── 虚拟屏 ───────────────────────────────────────────────────────────────
  //
  // 这一组全部依赖 shell 通道（Shizuku 或自连无线调试）。原生侧在没有通道时返回
  // phone-shell-unavailable，描述里必须写清楚，否则模型会把「没配通道」误判成
  // 「应用打不开」并反复重试。

  ctx.tools.register(defineTool({
    name: 'virtual_open',
    description:
      '在虚拟屏（小窗）里打开一个应用，返回虚拟屏尺寸、displayId 与实际走通的创建路径。'
      + '虚拟屏是独立于手机主屏的一块屏，里面的应用只有你能操作（用户也能在小窗界面看）。'
      + '受保护应用（系统设置、安装器、支付与银行类）会被拒绝并返回 phone-app-protected。'
      + '需要 shell 通道（Shizuku 或无线调试）；没有时返回 phone-shell-unavailable。'
      + VIRTUAL_RULES,
    parameters: {
      app: { type: 'string', required: true, description: '包名（com.example.app）或应用显示名' },
      width: { type: 'integer', description: '虚拟屏宽度（像素），默认 1080' },
      height: { type: 'integer', description: '虚拟屏高度（像素），默认 1920' },
      dpi: { type: 'integer', description: '虚拟屏密度，默认 420' },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 45_000,
    isConcurrencySafe: () => false,
    async execute(args, exec) {
      await allow('virtual_open', args, exec);
      return callPhoneTool('virtual_open', {
        app: args.app,
        ...(args.width === undefined ? {} : { width: args.width }),
        ...(args.height === undefined ? {} : { height: args.height }),
        ...(args.dpi === undefined ? {} : { dpi: args.dpi }),
      }, { timeoutMs: 40_000 });
    },
  }));

  ctx.tools.register(defineTool({
    name: 'virtual_close',
    description:
      '关闭虚拟屏，释放它占用的显示与内存。做完一件事就关掉，不要长期占着一块 1080x1920 的屏。'
      + VIRTUAL_RULES,
    parameters: {},
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 15_000,
    isConcurrencySafe: () => false,
    async execute(_args, exec) {
      await allow('virtual_close', {}, exec);
      return callPhoneTool('virtual_close', {});
    },
  }));

  ctx.tools.register(defineTool({
    name: 'virtual_screen',
    description:
      '读取虚拟屏当前画面：返回 PNG（图片附件或文件路径）+ 虚拟屏尺寸 + 当前前台包名。'
      + '这是虚拟屏里所有操作的起点。返回 foreground 可能与 virtual_open 的包名不同 —— '
      + '应用自己跳了页面或跳到了别的应用，据此判断刚才那一下有没有点对。'
      + VIRTUAL_RULES,
    parameters: {},
    output: { schema: { type: 'json' }, render: (_args, value) => virtualScreenshotBlocks(value) },
    timeoutMs: 40_000,
    isConcurrencySafe: () => false,
    async execute() {
      const data = await callPhoneTool('virtual_screen', {}, { timeoutMs: 35_000 });
      return saveVirtualFrame(ctx, data);
    },
  }));

  ctx.tools.register(defineTool({
    name: 'virtual_tap',
    description:
      '点击虚拟屏里的坐标。坐标以 virtual_screen 返回的 width/height 为基准，不是手机主屏坐标。'
      + VIRTUAL_RULES,
    parameters: {
      x: { type: 'integer', required: true, description: '虚拟屏横坐标（像素）' },
      y: { type: 'integer', required: true, description: '虚拟屏纵坐标（像素）' },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 25_000,
    isConcurrencySafe: () => false,
    async execute(args, exec) {
      await allow('virtual_tap', args, exec);
      return callPhoneTool('virtual_tap', { x: args.x, y: args.y });
    },
  }));

  ctx.tools.register(defineTool({
    name: 'virtual_swipe',
    description:
      '在虚拟屏里从一点滑到另一点（滚动、翻页、拖拽）。距离小于 100px 时很多 ROM 不认。'
      + VIRTUAL_RULES,
    parameters: {
      from: {
        type: 'object',
        additionalProperties: false,
        required: true,
        properties: {
          x: { type: 'integer', required: true, description: '起点横坐标' },
          y: { type: 'integer', required: true, description: '起点纵坐标' },
        },
      },
      to: {
        type: 'object',
        additionalProperties: false,
        required: true,
        properties: {
          x: { type: 'integer', required: true, description: '终点横坐标' },
          y: { type: 'integer', required: true, description: '终点纵坐标' },
        },
      },
      durationMs: { type: 'integer', description: '手势时长，默认 300ms' },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 25_000,
    isConcurrencySafe: () => false,
    async execute(args, exec) {
      await allow('virtual_swipe', args, exec);
      return callPhoneTool('virtual_swipe', {
        from: args.from,
        to: args.to,
        durationMs: args.durationMs ?? 300,
      });
    },
  }));

  ctx.tools.register(defineTool({
    name: 'virtual_text',
    description:
      '往虚拟屏里当前获得焦点的输入框输入文本（先 virtual_tap 点中输入框）。'
      + 'ASCII 走 `input text` 快路径；中文、emoji 与任意 Unicode 由内置的「DSH 输入法」提交'
      + '（切过去 → 提交 → 切回原输入法，约 1 秒）。返回里的 via 说明走了哪条路（shell / ime）。'
      + '中文提交要求小窗里的输入框**真的拿到了输入焦点**：返回 ime-commit-timeout 时先 virtual_screen 看一眼，'
      + '再 virtual_tap 点中输入框重试一次；返回 ime-unavailable 就让用户去「设置 → 手机助手 → 高级」启用 DSH 输入法。'
      + VIRTUAL_RULES,
    parameters: {
      text: { type: 'string', required: true, description: '要输入的文本（任意 Unicode）' },
    },
    output: { schema: { type: 'json' }, render: (_args, value) => jsonBlock(value) },
    timeoutMs: 25_000,
    isConcurrencySafe: () => false,
    async execute(args) {
      if (typeof args.text !== 'string') throw new Error('text 必须是字符串');
      return callPhoneTool('virtual_text', { text: args.text });
    },
  }));
}

export { apply, inject, name };
