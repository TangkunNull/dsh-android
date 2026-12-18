// 内置安装器的单测：本地起一个最小 registry（node:http），真下载、真校验、
// 真解包、真落盘。
//
// 为什么不用假 fetch：这条路径最可能坏在「真字节」上 —— gzip 头、tar 的
// 512 字节对齐、integrity 的 base64 编码方式。桩掉传输层就只能测到自己写的
// 那半个协议。所以这里用真实的 socket，包体在 tools/mock-registry.mjs 里现打。

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import { createRequire } from 'node:module';

import { installPlugin, InstallerError, nodeModulesDirs, verifyResolvable } from '../src/installer/index.mjs';
import { parseSpec } from '../src/installer/spec.mjs';
import { selectVersion } from '../src/installer/registry.mjs';
import { extractTarGz, writeFailure } from '../src/installer/untar.mjs';
import { buildTar, startRegistry } from './mock-registry.mjs';

// ---- 测试素材 --------------------------------------------------------------
// tar/registry 的构造在 tools/mock-registry.mjs 里（端到端脚本共用同一份），
// 这里只保留与断言有关的部分。

function makeProfile() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-profile-'));
  fs.writeFileSync(path.join(dir, 'package.json'), `${JSON.stringify({
    name: 'dsh-profile-test',
    private: true,
    dependencies: {},
    dsh: { profile: { bundles: [] } },
  }, null, 2)}\n`);
  return dir;
}

const readManifest = (dir) => JSON.parse(fs.readFileSync(path.join(dir, 'package.json'), 'utf8'));
const installedDir = (dir, name) => path.join(dir, 'node_modules', name);
const exists = (p) => fs.existsSync(p);

/** 断言一次安装失败且错误码正确，同时目标目录没留下任何东西。 */
async function expectFailure(profileDir, registry, spec, code, check) {
  let error;
  try {
    await installPlugin(spec, { profileDir, registry });
  } catch (e) {
    error = e;
  }
  assert.ok(error, `expected ${spec} to fail with ${code}`);
  assert.equal(error.code, code, `expected ${code}, got ${error.code}: ${error.message}`);
  if (check) check(error);
  return error;
}

// ---- 正常路径 --------------------------------------------------------------

test('装一个无依赖的纯 JS 包：文件落盘、profile 记精确版本', async (t) => {
  const registry = await startRegistry([{ name: 'dsh-plugin-plain', version: '1.2.3' }]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  const report = await installPlugin('dsh-plugin-plain', { profileDir, registry: registry.url });

  assert.deepEqual(report.root, { name: 'dsh-plugin-plain', version: '1.2.3' });
  assert.deepEqual(report.installed, [{
    name: 'dsh-plugin-plain', version: '1.2.3', direct: true, path: 'node_modules/dsh-plugin-plain', nested: false,
  }]);
  assert.deepEqual(report.warnings, []);

  const dir = installedDir(profileDir, 'dsh-plugin-plain');
  assert.ok(exists(path.join(dir, 'package.json')));
  assert.ok(exists(path.join(dir, 'index.js')));
  assert.equal(readManifest(profileDir).dependencies['dsh-plugin-plain'], '1.2.3');

  // staging 目录必须清干净：node_modules 里只剩装好的包。
  const leftovers = fs.readdirSync(path.join(profileDir, 'node_modules')).filter((n) => n.startsWith('.dsh-install-'));
  assert.deepEqual(leftovers, []);
});

test('一层依赖：扁平装进同一个 node_modules，profile 只记根包', async (t) => {
  const registry = await startRegistry([
    { name: 'dsh-plugin-parent', version: '2.0.0', dependencies: { 'dsh-plugin-child': '^1.0.0' } },
    { name: 'dsh-plugin-child', version: '1.4.0' },
  ]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  const report = await installPlugin('dsh-plugin-parent@2', { profileDir, registry: registry.url });

  assert.equal(report.installed.length, 2);
  const versions = Object.fromEntries(report.installed.map((p) => [p.name, p.version]));
  assert.deepEqual(versions, { 'dsh-plugin-parent': '2.0.0', 'dsh-plugin-child': '1.4.0' });
  assert.ok(exists(path.join(installedDir(profileDir, 'dsh-plugin-child'), 'package.json')));

  const deps = readManifest(profileDir).dependencies;
  assert.deepEqual(deps, { 'dsh-plugin-parent': '2.0.0' });
});

test('已经装着同一个版本时重复安装是幂等的', async (t) => {
  const registry = await startRegistry([{ name: 'dsh-plugin-plain', version: '1.0.0' }]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await installPlugin('dsh-plugin-plain', { profileDir, registry: registry.url });
  const tarballsBefore = registry.requests.filter((u) => u.startsWith('/tarballs/')).length;
  const again = await installPlugin('dsh-plugin-plain', { profileDir, registry: registry.url });
  const tarballsAfter = registry.requests.filter((u) => u.startsWith('/tarballs/')).length;

  assert.equal(again.installed[0].version, '1.0.0');
  assert.equal(tarballsAfter, tarballsBefore, 'the second pass must not download again');
});

test('可选依赖跳过、peer 只记警告', async (t) => {
  const registry = await startRegistry([{
    name: 'dsh-plugin-opt',
    version: '1.0.0',
    optionalDependencies: { 'never-served': '^9.0.0' },
    peerDependencies: { 'peer-of-mine': '^3.0.0' },
  }]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  const report = await installPlugin('dsh-plugin-opt', { profileDir, registry: registry.url });

  assert.deepEqual(report.installed.map((p) => p.name), ['dsh-plugin-opt']);
  const codes = report.warnings.map((w) => w.code).sort();
  assert.deepEqual(codes, ['optional-skipped', 'peer-dependency']);
  // 可选依赖不取 packument：没有它的请求。
  assert.equal(registry.requests.filter((u) => u === '/never-served').length, 0);
});

// ---- 失败路径 --------------------------------------------------------------

test('integrity 不匹配 → integrity，且不留半截目录', async (t) => {
  const registry = await startRegistry([{
    name: 'dsh-plugin-bad-sum',
    version: '1.0.0',
    // 声明一个和实际字节对不上的 sha512。
    integrity: `sha512-${Buffer.alloc(64, 7).toString('base64')}`,
  }]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await expectFailure(profileDir, registry.url, 'dsh-plugin-bad-sum', 'integrity', (e) => {
    assert.match(e.message, /校验失败/);
  });
  assert.equal(exists(installedDir(profileDir, 'dsh-plugin-bad-sum')), false);
  assert.deepEqual(readManifest(profileDir).dependencies, {});
  const leftovers = fs.readdirSync(path.join(profileDir, 'node_modules')).filter((n) => n.startsWith('.dsh-install-'));
  assert.deepEqual(leftovers, []);
});

test('路径穿越的 tar → unsafe-entry，且包外什么都不写', async (t) => {
  const evilTar = buildTar([
    { name: 'package/package.json', content: JSON.stringify({ name: 'dsh-plugin-evil', version: '1.0.0' }) },
    { name: '../../escaped.txt', content: 'pwned' },
  ]);
  const registry = await startRegistry([{ name: 'dsh-plugin-evil', version: '1.0.0', tar: evilTar }]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await expectFailure(profileDir, registry.url, 'dsh-plugin-evil', 'unsafe-entry', (e) => {
    assert.match(e.message, /越界路径/);
  });

  const nm = path.join(profileDir, 'node_modules');
  assert.equal(exists(installedDir(profileDir, 'dsh-plugin-evil')), false);
  // 目标目录的父级、再父级都不能有那个文件。
  assert.equal(exists(path.join(profileDir, 'escaped.txt')), false);
  assert.equal(exists(path.join(path.dirname(profileDir), 'escaped.txt')), false);
  assert.deepEqual(fs.readdirSync(nm).filter((n) => n.startsWith('.dsh-install-')), []);
});

test('tar 里的符号链接 → unsafe-entry（不去解析它指向哪）', async (t) => {
  const tar = buildTar([
    { name: 'package/package.json', content: JSON.stringify({ name: 'dsh-plugin-link', version: '1.0.0' }) },
    { name: 'package/passwd', type: '2', linkname: '/etc/passwd' },
  ]);
  const registry = await startRegistry([{ name: 'dsh-plugin-link', version: '1.0.0', tar }]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await expectFailure(profileDir, registry.url, 'dsh-plugin-link', 'unsafe-entry', (e) => {
    assert.match(e.message, /符号链接/);
    assert.equal(e.entry, 'package/passwd');
  });
});

test('有 postinstall 的包 → native-build-unsupported，不下载也不落盘', async (t) => {
  const registry = await startRegistry([{
    name: 'dsh-plugin-native',
    version: '1.0.0',
    scripts: { postinstall: 'node-gyp rebuild' },
  }]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await expectFailure(profileDir, registry.url, 'dsh-plugin-native', 'native-build-unsupported', (e) => {
    assert.match(e.message, /dsh-plugin-native@1\.0\.0/);
    assert.match(e.message, /postinstall/);
    assert.deepEqual(e.scripts, ['postinstall']);
  });
  assert.equal(registry.requests.filter((u) => u.startsWith('/tarballs/')).length, 0, 'must reject before downloading');
  assert.equal(exists(installedDir(profileDir, 'dsh-plugin-native')), false);
});

test('gypfile:true 同样拒绝（脚本列表里报 gypfile）', async (t) => {
  const registry = await startRegistry([{ name: 'dsh-plugin-gyp', version: '1.0.0', gypfile: true }]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await expectFailure(profileDir, registry.url, 'dsh-plugin-gyp', 'native-build-unsupported', (e) => {
    assert.deepEqual(e.scripts, ['gypfile']);
  });
});

test('git / 本地目录 / file: → unsupported-spec（联网之前）', async (t) => {
  const registry = await startRegistry([{ name: 'whatever', version: '1.0.0' }]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  const cases = [
    ['git+https://github.com/a/b.git', /git/],
    ['github:a/b', /git/],
    ['a/b#semver:^1', /git/],
    ['./local-dir', /本地目录/],
    ['/tmp/some-dir', /本地目录/],
    ['file:../x', /本地目录/],
    ['https://example.com/x.tgz', /远程 URL/],
  ];
  for (const [spec, pattern] of cases) {
    await expectFailure(profileDir, registry.url, spec, 'unsupported-spec', (e) => {
      assert.match(e.message, pattern);
    });
  }
  assert.deepEqual(registry.requests, [], 'no request must leave the device');
});

// ---- 嵌套布局 --------------------------------------------------------------
// npm 语义：顶层空位优先（hoist），冲突装到依赖方自己的 node_modules 下，
// 查询顺序由近及远（Node 的 NODE_MODULES_PATHS）。

test('同名不同版本 → 不再报冲突，嵌套到依赖方自己的 node_modules', async (t) => {
  const registry = await startRegistry([
    { name: 'root-conflict', version: '1.0.0', dependencies: { 'shared-dep': '^1.0.0', 'other-conflict': '^1.0.0' } },
    { name: 'other-conflict', version: '1.0.0', dependencies: { 'shared-dep': '^2.0.0' } },
    { name: 'shared-dep', version: '1.5.0' },
    { name: 'shared-dep', version: '2.1.0' },
  ]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  const report = await installPlugin('root-conflict', { profileDir, registry: registry.url });

  // 根要 ^1、other 要 ^2：^1 先到，占顶层；^2 只能装进 other 自己下面。
  const layout = Object.fromEntries(report.installed.map((p) => [p.path, p.version]));
  assert.deepEqual(layout, {
    'node_modules/root-conflict': '1.0.0',
    'node_modules/shared-dep': '1.5.0',
    'node_modules/other-conflict': '1.0.0',
    'node_modules/other-conflict/node_modules/shared-dep': '2.1.0',
  });
  assert.equal(report.stats.nested, 1, '只有冲突的那一个实例是嵌套的');

  // 磁盘上的树与报告一致：顶层是 1.5.0，嵌套的是 2.1.0。
  const nested = path.join(profileDir, 'node_modules', 'other-conflict', 'node_modules', 'shared-dep');
  assert.equal(readManifest(installedDir(profileDir, 'shared-dep')).version, '1.5.0');
  assert.equal(readManifest(nested).version, '2.1.0');
  assert.ok(exists(path.join(nested, 'index.js')), '嵌套的那份也要真的解包出来');
  // profile 只记根包（依赖由 node_modules 的布局表达）。
  assert.deepEqual(readManifest(profileDir).dependencies, { 'root-conflict': '1.0.0' });
});

test('去重：同版本被多个依赖方要，全树只装一份（顶层复用）', async (t) => {
  const registry = await startRegistry([
    { name: 'root-dedupe', version: '1.0.0', dependencies: { 'dep-a': '^1.0.0', 'dep-b': '^1.0.0' } },
    { name: 'dep-a', version: '1.0.0', dependencies: { 'shared-lib': '^1.0.0' } },
    { name: 'dep-b', version: '1.0.0', dependencies: { 'shared-lib': '^1.0.0' } },
    { name: 'shared-lib', version: '1.2.0' },
  ]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  const report = await installPlugin('root-dedupe', { profileDir, registry: registry.url });

  const shared = report.installed.filter((p) => p.name === 'shared-lib');
  assert.equal(shared.length, 1, '同一版本只能有一份');
  assert.equal(shared[0].path, 'node_modules/shared-lib');
  assert.equal(report.stats.reused, 1, '第二个依赖方走的是复用分支');
  // 只下载一次 tarball：复用不是"再解一次"。
  const tarballs = registry.requests.filter((u) => u === '/tarballs/shared-lib/1.2.0.tgz');
  assert.equal(tarballs.length, 1);
  assert.equal(exists(path.join(profileDir, 'node_modules', 'dep-a', 'node_modules', 'shared-lib')), false);
});

test('去重：已嵌套的同版本实例按「就近」复用，不再重复装一份', async (t) => {
  // 树：root → alpha、alpha-inner@2、lib@1
  //     alpha → lib@2、alpha-inner@1
  //     alpha-inner@1 → lib@2
  // alpha-inner@1 会被塞进 alpha 的 node_modules；它要的 lib@2 正好在上一层
  // （node_modules/alpha/node_modules/lib）—— 这是"同版本已嵌套就近复用"。
  const registry = await startRegistry([
    { name: 'root-near', version: '1.0.0', dependencies: { alpha: '^1.0.0', 'alpha-inner': '^2.0.0', lib: '^1.0.0' } },
    { name: 'alpha', version: '1.0.0', dependencies: { lib: '^2.0.0', 'alpha-inner': '^1.0.0' } },
    { name: 'alpha-inner', version: '1.0.0', dependencies: { lib: '^2.0.0' } },
    { name: 'alpha-inner', version: '2.0.0' },
    { name: 'lib', version: '1.0.0' },
    { name: 'lib', version: '2.0.0' },
  ]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  const report = await installPlugin('root-near', { profileDir, registry: registry.url });
  const layout = Object.fromEntries(report.installed.map((p) => [p.path, p.version]));

  assert.deepEqual(layout, {
    'node_modules/root-near': '1.0.0',
    'node_modules/alpha': '1.0.0',
    'node_modules/alpha-inner': '2.0.0',
    'node_modules/lib': '1.0.0',
    'node_modules/alpha/node_modules/lib': '2.0.0',
    'node_modules/alpha/node_modules/alpha-inner': '1.0.0',
  }, '只有两份 lib（1 与 2 各一），alpha-inner@1 复用 alpha 那一层的 lib@2');
  assert.equal(
    exists(path.join(profileDir, 'node_modules', 'alpha', 'node_modules', 'alpha-inner', 'node_modules', 'lib')),
    false,
    '不应再套一层 lib@2',
  );
  assert.equal(report.stats.reused, 1);
});

test('嵌套安装是幂等的：再装一次不重新下载、不改布局', async (t) => {
  const registry = await startRegistry([
    { name: 'root-idem', version: '1.0.0', dependencies: { 'shared-dep': '^1.0.0', 'other-idem': '^1.0.0' } },
    { name: 'other-idem', version: '1.0.0', dependencies: { 'shared-dep': '^2.0.0' } },
    { name: 'shared-dep', version: '1.5.0' },
    { name: 'shared-dep', version: '2.1.0' },
  ]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await installPlugin('root-idem', { profileDir, registry: registry.url });
  const before = registry.requests.filter((u) => u.startsWith('/tarballs/')).length;
  const again = await installPlugin('root-idem', { profileDir, registry: registry.url });
  const after = registry.requests.filter((u) => u.startsWith('/tarballs/')).length;

  assert.equal(after, before, '第二遍不应再下载任何一个 tarball');
  assert.equal(again.installed.length, 4);
  const nested = path.join(profileDir, 'node_modules', 'other-idem', 'node_modules', 'shared-dep');
  assert.equal(readManifest(nested).version, '2.1.0', '嵌套的位置必须还在');
});

test('装第二个插件不会顶掉第一个插件用的顶层版本', async (t) => {
  // 这是「多插件共存」最关键的一条：解析必须看见**磁盘上已有的**树。看不见的话
  // 新插件要 shared@2 会放到顶层，把 A 正在用的 shared@1 顶掉 —— 装 B 悄悄弄坏
  // A，用户只会在 A 渲染成空白时发现，而且从错误里看不出和刚才的安装有关。
  const registry = await startRegistry([
    { name: 'plugin-keep-a', version: '1.0.0', dependencies: { 'shared-util': '^1.0.0' } },
    { name: 'plugin-keep-b', version: '1.0.0', dependencies: { 'shared-util': '^2.0.0' } },
    { name: 'shared-util', version: '1.4.2' },
    { name: 'shared-util', version: '2.1.0' },
  ]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await installPlugin('plugin-keep-a', { profileDir, registry: registry.url });
  assert.equal(readManifest(installedDir(profileDir, 'shared-util')).version, '1.4.2');

  const report = await installPlugin('plugin-keep-b', { profileDir, registry: registry.url });

  // 顶层仍是 A 的 1.4.2；B 的 2.1.0 只在 B 自己的 node_modules 里。
  assert.equal(readManifest(installedDir(profileDir, 'shared-util')).version, '1.4.2', '顶层不能被顶掉');
  const bNested = path.join(installedDir(profileDir, 'plugin-keep-b'), 'node_modules', 'shared-util');
  assert.equal(readManifest(bNested).version, '2.1.0');
  assert.deepEqual(report.installed.map((p) => [p.path, p.version]), [
    ['node_modules/plugin-keep-b', '1.0.0'],
    ['node_modules/plugin-keep-b/node_modules/shared-util', '2.1.0'],
  ], '报告只列这次要保证的树（A 的东西不算）');
  // 报告里那个"已经在了"的顶层版本不会被重新下载。
  assert.equal(registry.requests.filter((u) => u === '/tarballs/shared-util/1.4.2.tgz').length, 1);

  // 从 A 的位置真的能解析到 1.4.2（不是靠"目录还在"这种间接证据）。
  const fromA = createRequire(path.join(installedDir(profileDir, 'plugin-keep-a'), 'index.js'));
  assert.equal(path.dirname(fromA.resolve('shared-util')), installedDir(profileDir, 'shared-util'));
  // 从 B 的位置能解析到 2.1.0。
  const fromB = createRequire(path.join(installedDir(profileDir, 'plugin-keep-b'), 'index.js'));
  assert.equal(path.dirname(fromB.resolve('shared-util')), bNested);
});

test('直接安装同名包的新版本 → 换掉顶层那份，不是在里面再嵌一层', async (t) => {
  // 升级路径：顶层已经有 upg@1，用户装 upg@2。npm 的行为是**替换**顶层的实例。
  // 如果把它当"冲突"处理，就会得到 node_modules/upg/node_modules/upg ——
  // 一个装得进去但谁也加载不到的树（require 永远先命中外面那份）。
  const registryV1 = await startRegistry([{ name: 'upg', version: '1.0.0' }]);
  const registryV2 = await startRegistry([{ name: 'upg', version: '2.0.0' }]);
  t.after(() => Promise.all([registryV1.close(), registryV2.close()]));
  const profileDir = makeProfile();

  await installPlugin('upg@1.0.0', { profileDir, registry: registryV1.url });
  const report = await installPlugin('upg@2.0.0', { profileDir, registry: registryV2.url });

  assert.deepEqual(report.installed.map((p) => [p.path, p.version]), [['node_modules/upg', '2.0.0']]);
  assert.equal(readManifest(installedDir(profileDir, 'upg')).version, '2.0.0');
  assert.equal(exists(path.join(profileDir, 'node_modules', 'upg', 'node_modules')), false, '不能嵌一层同名包');
  assert.equal(readManifest(profileDir).dependencies.upg, '2.0.0');
});

test('环依赖（A→B→A 每层换版本）→ dependency-cycle，终止而不是无限嵌', async (t) => {
  // cyc-a@1 → cyc-b@^2 → cyc-a@^3 → cyc-b@^4 → … 每层都换版本，可见链上永远
  // 没有满足的实例，于是只能一层层往下嵌。40 个版本足够撞到 MAX_DEPTH。
  const definitions = [];
  for (let i = 0; i < 40; i += 1) {
    const name = i % 2 === 0 ? 'cyc-a' : 'cyc-b';
    const other = i % 2 === 0 ? 'cyc-b' : 'cyc-a';
    definitions.push({ name, version: `${i + 1}.0.0`, dependencies: { [other]: `^${i + 2}.0.0` } });
  }
  definitions.push({ name: 'cyc-root', version: '1.0.0', dependencies: { 'cyc-a': '^1.0.0' } });
  const registry = await startRegistry(definitions);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await expectFailure(profileDir, registry.url, 'cyc-root', 'dependency-cycle', (e) => {
    assert.match(e.message, /依赖(成环|嵌套超过)/);
    assert.ok(Array.isArray(e.chain), '错误里要带上解析链，用户才知道是哪几层');
  });
  // 解析阶段就中止：一个 tarball 都没下，node_modules 里也没有留下任何东西
  // （连 node_modules 目录本身都还没建 —— 解析失败发生在 mkdir 之前）。
  assert.equal(registry.requests.filter((u) => u.startsWith('/tarballs/')).length, 0);
  assert.deepEqual(readManifest(profileDir).dependencies, {});
  const nm = path.join(profileDir, 'node_modules');
  assert.deepEqual(
    exists(nm) ? fs.readdirSync(nm).filter((n) => n.startsWith('.dsh-install-')) : [],
    [],
  );
});

test('入口解析不出来 → broken-package，并整棵树回滚', async (t) => {
  // 注意 `main` 指错但要**没有 index.js**：Node 的 LOAD_AS_DIRECTORY 在 main 失
  // 败后会退回 index.js，所以带着 index.js 的"坏 main"其实装得好好的（只会打一
  // 条 DEP0128 警告）。真正的坏包是"唯一入口就是那个不存在的文件"。
  const brokenTar = buildTar([
    {
      name: 'package/package.json',
      content: JSON.stringify({ name: 'broken-dep', version: '1.0.0', main: 'missing-entry.js' }),
    },
    { name: 'package/README.md', content: '# broken\n' },
  ]);
  const registry = await startRegistry([
    { name: 'root-broken', version: '1.0.0', dependencies: { 'broken-dep': '^1.0.0' } },
    { name: 'broken-dep', version: '1.0.0', tar: brokenTar },
  ]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await expectFailure(profileDir, registry.url, 'root-broken', 'broken-package', (e) => {
    assert.match(e.message, /broken-dep@1\.0\.0/);
    assert.match(e.message, /回滚/);
    assert.equal(e.reason, 'resolve-failed');
    assert.ok(e.path, '要带上装到哪个路径');
  });

  // 整棵树回滚：根包也不能留着（半棵树与没装等价）。
  assert.equal(exists(installedDir(profileDir, 'root-broken')), false, '根包也要回滚');
  assert.equal(exists(installedDir(profileDir, 'broken-dep')), false);
  assert.deepEqual(readManifest(profileDir).dependencies, {});
  assert.deepEqual(
    fs.readdirSync(path.join(profileDir, 'node_modules')).filter((n) => n.startsWith('.dsh-install-')),
    [],
  );
});

test('replace 失败时不留半截：旧版本被换掉后失败，回滚把它换回来', async (t) => {
  // 先在 profile 里放一个 v1，再装 v2 但 v2 是坏包 —— 回滚必须把 v1 还回来，
  // 而不是留个空目录（那是"插件突然消失"的成因）。
  const registryV1 = await startRegistry([{ name: 'rollback-dep', version: '1.0.0' }]);
  const brokenTar = buildTar([
    {
      name: 'package/package.json',
      content: JSON.stringify({ name: 'rollback-dep', version: '2.0.0', main: 'gone.js' }),
    },
  ]);
  const registryV2 = await startRegistry([
    { name: 'rollback-dep', version: '2.0.0', tar: brokenTar },
  ]);
  t.after(() => Promise.all([registryV1.close(), registryV2.close()]));
  const profileDir = makeProfile();

  await installPlugin('rollback-dep@1.0.0', { profileDir, registry: registryV1.url });
  assert.equal(readManifest(installedDir(profileDir, 'rollback-dep')).version, '1.0.0');

  await expectFailure(profileDir, registryV2.url, 'rollback-dep@2.0.0', 'broken-package');
  const restored = installedDir(profileDir, 'rollback-dep');
  assert.ok(exists(path.join(restored, 'package.json')), '旧版本必须还在');
  assert.equal(readManifest(restored).version, '1.0.0', '回滚要把 v1 原样换回来');
  assert.equal(readManifest(profileDir).dependencies['rollback-dep'], '1.0.0');
});


test('没有匹配版本 → no-matching-version，并说出最新版', async (t) => {
  const registry = await startRegistry([{ name: 'dsh-plugin-old', version: '1.0.0' }]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await expectFailure(profileDir, registry.url, 'dsh-plugin-old@^9', 'no-matching-version', (e) => {
    assert.match(e.message, /最新版是 1\.0\.0/);
  });
});

test('registry 404 → not-found（不伪装成网络问题）', async (t) => {
  const registry = await startRegistry([]);
  t.after(() => registry.close());
  const profileDir = makeProfile();

  await expectFailure(profileDir, registry.url, 'does-not-exist', 'not-found');
});

test('profile 不存在时明确失败，不会凭空造一个 profile', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-noprofile-'));
  await expectFailure(dir, 'http://127.0.0.1:1/', 'x', 'profile-missing');
});

// ---- 纯函数 ----------------------------------------------------------------

test('nodeModulesDirs：由近及远，跳过本来就叫 node_modules 的段', () => {
  // 与 Node 的 NODE_MODULES_PATHS 同一顺序：嵌套位置先查，顶层最后。
  assert.deepEqual(nodeModulesDirs(''), ['node_modules']);
  assert.deepEqual(nodeModulesDirs('node_modules/a'), ['node_modules/a/node_modules', 'node_modules']);
  assert.deepEqual(nodeModulesDirs('node_modules/a/node_modules/b'), [
    'node_modules/a/node_modules/b/node_modules',
    'node_modules/a/node_modules',
    'node_modules',
  ]);
});

test('verifyResolvable：main 指错 → resolve-failed；没入口声明 → 跳过', () => {
  const profileDir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-verify-'));
  const write = (rel, manifest, files = {}) => {
    const dir = path.join(profileDir, ...rel.split('/'));
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(path.join(dir, 'package.json'), JSON.stringify(manifest));
    for (const [name, content] of Object.entries(files)) {
      fs.writeFileSync(path.join(dir, name), content);
    }
    return dir;
  };

  write('node_modules/good', { name: 'good', version: '1.0.0', main: 'index.js' }, { 'index.js': '' });
  const good = verifyResolvable({ name: 'good', path: 'node_modules/good' }, profileDir);
  assert.equal(good.ok, true);
  assert.ok(good.resolved.endsWith(path.join('good', 'index.js')));

  // 没有 index.js：唯一入口是那个不存在的 main（Node 的 main 失败后不会再有
  // 别的退路，`require.resolve` 直接抛 MODULE_NOT_FOUND）。
  write('node_modules/bad', { name: 'bad', version: '1.0.0', main: 'nope.js' }, { 'README.md': '' });
  const bad = verifyResolvable({ name: 'bad', path: 'node_modules/bad' }, profileDir);
  assert.equal(bad.ok, false);
  assert.equal(bad.reason, 'resolve-failed');

  // 纯类型 / 纯资源包：没有 main、没有 exports、也没有 index.js —— 没有可加载的
  // 入口，不算坏（真装到这种包时不能因为"解析不出来"就回滚整棵树）。
  write('node_modules/assets-only', { name: 'assets-only', version: '1.0.0' }, { 'style.css': '' });
  const none = verifyResolvable({ name: 'assets-only', path: 'node_modules/assets-only' }, profileDir);
  assert.equal(none.ok, true);
  assert.equal(none.skipped, true);

  // 嵌套位置：父 node_modules 是 `node_modules/a/node_modules`，解析必须命中
  // 这一份，而不是顶层那份。
  write('node_modules/a', { name: 'a', version: '1.0.0', main: 'index.js' }, { 'index.js': '' });
  write('node_modules/a/node_modules/deep', { name: 'deep', version: '2.0.0', main: 'index.js' }, { 'index.js': '' });
  const deep = verifyResolvable({ name: 'deep', path: 'node_modules/a/node_modules/deep' }, profileDir);
  assert.equal(deep.ok, true);
  assert.ok(deep.resolved.includes(`${path.sep}a${path.sep}node_modules${path.sep}deep${path.sep}`));
});

test('parseSpec：只接受 registry 上的包名', () => {
  assert.deepEqual(parseSpec('foo'), { raw: 'foo', name: 'foo', range: 'latest' });
  assert.deepEqual(parseSpec('foo@1.2.3'), { raw: 'foo@1.2.3', name: 'foo', range: '1.2.3' });
  assert.deepEqual(parseSpec('@scope/name'), { raw: '@scope/name', name: '@scope/name', range: 'latest' });
  assert.deepEqual(parseSpec('@scope/name@^2'), { raw: '@scope/name@^2', name: '@scope/name', range: '^2' });

  for (const bad of ['', '   ', '-x', 'git://h/r', 'git@h:r', 'workspace:*', 'npm:alias@1']) {
    assert.throws(() => parseSpec(bad), (e) => e instanceof InstallerError, `should reject ${JSON.stringify(bad)}`);
  }
});

test('selectVersion：dist-tag 优先，其次精确版本，最后 semver 范围', () => {
  const packument = {
    'dist-tags': { latest: '2.0.0', beta: '3.0.0-beta.1' },
    versions: { '1.0.0': {}, '1.5.0': {}, '2.0.0': {}, '3.0.0-beta.1': {} },
  };
  assert.equal(selectVersion(packument, 'latest'), '2.0.0');
  assert.equal(selectVersion(packument, 'beta'), '3.0.0-beta.1');
  assert.equal(selectVersion(packument, '1.5.0'), '1.5.0');
  assert.equal(selectVersion(packument, '^1.0.0'), '1.5.0');
  assert.throws(() => selectVersion(packument, '^9'), (e) => e.code === 'no-matching-version');
});

test('untar：pax 长路径能解出来（>100 字节的名字）', () => {
  const longDir = 'package/' + 'a'.repeat(60);
  const longName = `${longDir}/${'b'.repeat(80)}.js`;
  const tar = buildTar([
    { name: 'package/package.json', content: '{"name":"x"}' },
    { name: longName, content: 'module.exports = 1;\n' },
  ]);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-untar-'));
  // 这里测的是 tar 解析本身，不剥 npm 的 `package/` 前缀。
  const result = extractTarGz(zlib.gzipSync(tar), dir, { stripComponents: 0 });
  assert.equal(result.files, 2);
  assert.ok(exists(path.join(dir, longName)));
  assert.equal(fs.readFileSync(path.join(dir, longName), 'utf8'), 'module.exports = 1;\n');
});

test('写盘失败折成界面认识的码（空间/权限/其它）', () => {
  const enospc = Object.assign(new Error('no space left on device'), { code: 'ENOSPC' });
  assert.equal(writeFailure('/x', enospc).code, 'disk-full');
  const eacces = Object.assign(new Error('permission denied'), { code: 'EACCES' });
  assert.equal(writeFailure('/x', eacces).code, 'permission');
  const enotdir = Object.assign(new Error('not a directory'), { code: 'ENOTDIR' });
  const other = writeFailure('/x', enotdir);
  assert.equal(other.code, 'write-failed');
  assert.match(other.message, /ENOTDIR/);
});
