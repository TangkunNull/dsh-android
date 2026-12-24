// 从**交付的那个 APK** 里取出 runtime.zip，真起一次 harness，确认 gateway 接上。
//
// 为什么还要单独一步：pack-runtime 的启动闸门验的是工作区里的 assets/runtime.zip，
// 而用户装的是 APK。两者之间还有一次 AGP 打包（Stored / 压缩、asset 改名、多打一份
// 旧文件），都能让「工作区能起」与「装到手机上能起」变成两件事。这里读的是 APK
// 里的那一份字节，不是工作区的那一份。
//
// 用法：node tools/apk-boot-check.mjs [apk 路径]
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

import { gateRuntimeBoot } from './pack-runtime.mjs';
import { readZipFile } from './pack-core.mjs';
import { checkCompat } from './check-compat.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const IMPL = path.resolve(HERE, '..');
const apk = path.resolve(process.argv[2] ?? path.join(IMPL, '..', 'dsh-android-0.1.44-release.apk'));

if (!fs.existsSync(apk)) {
  console.error(`找不到 APK：${apk}`);
  process.exit(2);
}

const work = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-apk-boot-'));
const zipPath = path.join(work, 'runtime.zip');

// `unzip -p` 只输出那一个条目的字节：不解压整包（80 MB），也不碰 APK 的其它内容。
const bytes = execFileSync('unzip', ['-p', apk, 'assets/runtime.zip'], { maxBuffer: 512 * 1024 * 1024 });
fs.writeFileSync(zipPath, bytes);

const hash = (buf) => execFileSync('sha256sum', { input: buf }).toString().trim().split(/\s+/)[0];
console.log(`APK        ${apk}`);
console.log(`runtime.zip ${bytes.length} bytes  sha256=${hash(bytes)}`);

// 闸门之前先核 buildId：APK 里装的是哪一版内核，必须与 compat 基线 / pack-report 一致。
const apkBuildId = JSON.parse(readZipFile(zipPath, 'runtime.json').toString('utf8')).buildId;
const compat = checkCompat();
const reportBuildId = compat.buildId;
const compatBuildId = JSON.parse(fs.readFileSync(path.join(IMPL, 'android/profile/layers/compat.json'), 'utf8'))
  .versions?.[JSON.parse(fs.readFileSync(path.join(IMPL, 'android/profile/layers/compat.json'), 'utf8')).defaultVersion]?.buildId;
console.log(`buildId    APK=${apkBuildId}  pack-report=${reportBuildId}  compat=${compatBuildId}`);
if (!compat.ok) {
  console.error('compat 一致性检查失败：');
  for (const err of compat.errors) console.error(`  - ${err}`);
  process.exitCode = 1;
} else if (apkBuildId !== reportBuildId || apkBuildId !== compatBuildId) {
  console.error('buildId 不一致：APK 里的 runtime.zip 不是当前 canonical 内核，请重新打包 APK');
  process.exitCode = 1;
}

const result = await gateRuntimeBoot({ zipPath, dir: path.join(work, 'gate') });
console.log(`启动闸门   ${result.ok ? 'OK' : 'FAIL'}  gateway ${result.gatewayMs ?? '?'} ms  `
  + `插件 ${result.plugins?.plugins ?? '?'} / active ${result.plugins?.active ?? '?'}  `
  + `耗时 ${(result.durationMs / 1000).toFixed(1)} s`);
if (!result.ok) {
  console.error(result.message);
  for (const line of result.tail) console.error(`  ${line}`);
  process.exitCode = 1;
} else {
  console.log('gateway attached（从 APK 里的 runtime.zip 真起了一次 harness）');
}
fs.rmSync(work, { recursive: true, force: true });
