// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.shell;

/**
 * Shizuku UserService 的接口：在 **Shizuku 的进程里**（shell 或 root 身份）执行
 * 一条命令。
 *
 * 为什么不是「直接在自己进程里 exec」：`Runtime.exec` 的权限就是本应用的 uid，
 * 既不能 `am start --display`，也不能 `input --display` —— 那两条正是虚拟屏的
 * 全部依赖。Shizuku 13 起也没有 `Shizuku.newProcess`（12.x 的接口在 13.0 被删掉），
 * 官方的替代方案就是这个 UserService。
 *
 * 返回值是 JSON 而不是 Parcelable：`ShellResult` 需要跨进程、跨版本稳定，
 * 一个手写 Parcelable 在字段变更时会出现「读出来的字段全错但不报错」的情况。
 */
interface IShellUserService {
    /**
     * @param command 交给 `/system/bin/sh -c` 的完整命令行。
     * @param timeoutMs 服务端自己的超时（毫秒）；<=0 表示不设超时。
     * @return JSON：`{exitCode, stdout, stderr, timedOut, truncated}`。
     */
    String exec(String command, int timeoutMs);
}
