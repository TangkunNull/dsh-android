// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull  https://github.com/TangkunNull/dsh-android

/**
 * 「Linux 沙箱」内置插件的 cordis 半边。
 *
 * ## 它是什么
 *
 * 把「这台设备上的 PRoot + Debian 沙箱现在是什么状态」登记成宿主服务
 * `linuxSandbox`：`ctx.provide('linuxSandbox', {...})`。下游（文件管理器、工具
 * 插件、设置界面）读这个服务就能回答「装好了吗 / 根在哪 / 工作区在哪」，而不是
 * 各自去猜路径、各自 `stat` 标记文件。
 *
 * ## 它不是什么（本阶段刻意留白）
 *
 * **不暴露**执行命令 / 文件读写。命令执行仍然走现有的 `DSH_SANDBOX_SHELL`
 * 垫片（终端与 AI bash 使用），文件管理器的接口在下一阶段单独设计后再加进来
 * ——先把只读状态这一层钉稳，比提前猜一套 API 更不容易返工。
 *
 * ## 为什么每次现读，不缓存
 *
 * 用户可能刚在设置页点了「删除」或安装刚跑完：`.dsh-ready` / `.dsh-base` 的
 * 存在与否就是唯一真值。缓存一次再靠失效通知，只会多出一份「服务说没装、
 * 磁盘上其实有」的假状态。两个 `existsSync`（只在有 rootfs 时）是几十微秒，
 * 而调用方都是按需问（打开面板 / 一次操作前），代价可以忽略。
 *
 * ## 环境变量（宿主 `HarnessService` 注入）
 *
 *   * `DSH_SANDBOX_ROOT`     rootfs 目录（标记文件 `.dsh-base` / `.dsh-ready` 在这里）
 *   * `DSH_SANDBOX_PROOT`    proot 二进制（`libdsh-proot.so`）
 *   * `DSH_SANDBOX_SHELL`    沙箱 shell 垫片（`libdsh-sandbox-shell.so`）
 *   * `DSH_WORKSPACE_ROOT`   模型可写的工作区
 *
 * 都不设时（桌面 / 测试）所有路径为空串，`ready` / `installed` 为 false ——
 * 没有根的沙箱不可能就绪，这是如实的答案而不是「抛异常」。
 *
 * ## 与 `@dsh-android/sandbox`（Landlock）的关系
 *
 * 两个插件互不相干：那个是内核级 Landlock 限制器（`ctx.sandbox`），这个只是
 * 描述用户态 PRoot + Debian 的安装状态。本插件**不碰** `ctx.sandbox`，也不
 * 改变任何执行路径。
 */
import { existsSync } from 'node:fs';
import path from 'node:path';

/** 插件标识。cordis 用它认人，与 profile 里的 `id` 一致。 */
const name = 'linux-sandbox';

/** 需要的服务：无。状态完全来自环境变量与磁盘标记。 */
const inject = [];

/** 发行版标识（与 rootfs 下载源一致）。 */
const DISTRO = 'debian-bookworm';

/** 解压 + 基础配置完成的标记（有它就能跳过下载重试 apt）。 */
const BASE_MARKER = '.dsh-base';

/** 唯一的 ready 判据（apt 装完 git / Python 之后才写）。 */
const READY_MARKER = '.dsh-ready';

/** 读一个环境变量路径；未设置 / 空串都当没有。 */
function envPath(key) {
  const v = process.env[key];
  return typeof v === 'string' ? v : '';
}

/** 某个标记文件是否存在于 rootfs 下。rootfs 为空时直接 false。 */
function hasMarker(rootfs, marker) {
  if (!rootfs) return false;
  try {
    return existsSync(path.join(rootfs, marker));
  } catch {
    // 权限 / 非法路径都按「没有这个标记」处理，不抛给调用方。
    return false;
  }
}

/**
 * 现读一次环境与标记，构造能力对象。
 *
 * 每次调用 `createCapability()` 都重新绑定环境变量；对象上的 getter 每次都
 * 重新 stat，所以拿到之后用户删除 / 安装沙箱也能立刻反映。
 */
function createCapability() {
  /** 当前环境快照（每个字段每次访问都现读）。 */
  const rootfs = () => envPath('DSH_SANDBOX_ROOT');
  const workspace = () => envPath('DSH_WORKSPACE_ROOT');
  const proot = () => envPath('DSH_SANDBOX_PROOT');
  const shell = () => envPath('DSH_SANDBOX_SHELL');

  /** `ready`：只有 `.dsh-ready` 存在才是 true。 */
  const isReady = () => hasMarker(rootfs(), READY_MARKER);

  /** `installed`：`.dsh-base` 或 `.dsh-ready` 任一存在（解压过就算装过）。 */
  const isInstalled = () => {
    const root = rootfs();
    return hasMarker(root, BASE_MARKER) || hasMarker(root, READY_MARKER);
  };

  /** 状态快照。`status()` / `snapshot()` / `getSnapshot()` 同一份形状。 */
  const status = () => {
    const root = rootfs();
    return {
      ready: isReady(),
      installed: isInstalled(),
      rootfs: root,
      workspace: workspace(),
      distro: DISTRO,
    };
  };

  return {
    /** 当前是否就绪（每次现读）。 */
    get ready() { return isReady(); },
    /** 是否装过（解压过基础环境或已就绪）。 */
    get installed() { return isInstalled(); },
    /** rootfs 绝对路径（未配置时为空串）。 */
    get rootfs() { return rootfs(); },
    /** 工作区绝对路径（未配置时为空串）。 */
    get workspace() { return workspace(); },
    /** proot 二进制路径（未配置时为空串）。 */
    get proot() { return proot(); },
    /** 沙箱 shell 垫片路径（未配置时为空串）。 */
    get shell() { return shell(); },
    /** 发行版标识。 */
    distro: DISTRO,
    /** 读一次当前状态。 */
    status,
    /** 与 `status()` 同形（与 webview 能力的 `snapshot` 风格一致）。 */
    snapshot: status,
    /** `useSyncExternalStore` 可直接用的同形方法。 */
    getSnapshot: status,
    /** 状态变化目前没有推送源（磁盘标记是唯一真值），返回空 disposer。 */
    subscribe: () => ({ dispose() {} }),
  };
}

/**
 * 挂载：把能力登记成宿主服务 `linuxSandbox`。
 *
 * `ctx.provide` 而不是 `ctx.set`：`provide` 返回 disposer，插件卸载时能力会
 * 一起摘掉。没有 ctx.provide 时安静返回 undefined（单测 / 非 cordis 环境）。
 */
function apply(ctx) {
  if (!ctx || typeof ctx.provide !== 'function') return undefined;
  return ctx.provide('linuxSandbox', createCapability());
}

export {
  name,
  inject,
  apply,
  createCapability,
  DISTRO,
  BASE_MARKER,
  READY_MARKER,
};
export default { name, inject, apply };
