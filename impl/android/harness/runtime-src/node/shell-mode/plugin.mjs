// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

/**
 * `shell-mode` —— 非 landlock 组合下的 `ctx.shell` 执行器。
 *
 * ## 为什么需要它
 *
 * 没有内核 Landlock（`DSH_SANDBOX_ANDROID=none`）时 profile 挂不了
 * `bash-sandbox`，只能挂 `bash-local`。但 `LocalBashExecutor` 的
 * `sandboxMode` 是 `undefined`（继承自 `ShellExecutor` 的默认 getter），而
 * `@deepseek-ai/dsh-permission-presets` 的 `PermissionPresetService` 构造函数
 * 硬检查 `ctx.shell.sandboxMode !== undefined`，否则直接抛错、整个 `permission`
 * 服务与 `settings/describe` 的 permission 命名空间都会消失（设置页「权限」行
 * 显示「读不到权限模式」）。
 *
 * 这里继承 `LocalBashExecutor`（spawn 机制、超时、输出预算全部不变），只把
 * `sandboxMode` 暴露成 `ctx.sandboxPolicy.defaultMode` —— 与 `bash-sandbox`
 * 的 `this.mode = ctx.sandboxPolicy.defaultMode` 保持同一个口径。`permission`
 * 预设（含 `read-only` / `workspace-write` / `danger-full-access` 三档）和
 * `settings/mutate` 因此恢复；会话权限投影由 permission-presets 写入，
 * `fs-sandbox` 仍按会话策略在可信 JS 里拦截文件写入，`approval` 策略同样生效。
 *
 * ## 诚实说明（不要把它读成内核隔离）
 *
 * 非 landlock 路径上，这个执行器跑的是 PRoot Debian 里的 bash，**没有内核
 * Landlock 围栏**：bash 进程本身不受内核级只读/写入限制（现状如此，本类不
 * 改变这一点）。它只是一个「如实报告默认模式」的执行器，让权限预设与审批
 * 配置能挂上；不要把这里的 `sandboxMode` 当成「命令已被内核沙箱限制」的证明。
 * 文件写入保护来自 `fs-sandbox` 的路径围栏（防误写，不防绕过）。
 */
import { LocalBashExecutor } from '@deepseek-ai/dsh-bash-local';

/** cordis 插件标识，与 profile 里的 row id 对应。 */
export const name = 'shell-mode';

/**
 * 暴露 `sandboxMode` 的本地 bash 执行器。
 *
 * 构造、配置校验、spawn 行为全部沿用父类；只补一个 getter。
 */
export class LocalShellModeExecutor extends LocalBashExecutor {
  /** 父类需要 `subprocess`；`sandboxPolicy` 是 `sandboxMode` getter 的真值来源。 */
  static inject = ['subprocess', 'sandboxPolicy'];

  /**
   * 当前部署默认的权限模式（`read-only` / `workspace-write` /
   * `danger-full-access`）。与 `bash-sandbox` 的 `mode` 取值来源一致。
   */
  get sandboxMode() {
    return this.ctx.sandboxPolicy.defaultMode;
  }
}

export default LocalShellModeExecutor;
