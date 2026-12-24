/// `KernelClient` 的通道契约与模型解析：9 个 `ai.dsh/host` 方法、状态/探测解析、
/// semver 比较与动作判定、600ms 轮询、错误转中文。
library kernel_client_test;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/kernel_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');

  late List<MethodCall> calls;
  late Map<String, dynamic> statusReply;
  late Map<String, dynamic> probeReply;
  late Map<String, dynamic> actionReply;
  late String logReply;
  late String? pickedUri;

  void mockHost() {
    calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'kernelStatus':
          return statusReply;
        case 'kernelProbe':
          return probeReply;
        case 'kernelLog':
          return <String, dynamic>{'log': logReply};
        case 'kernelPickLayerFile':
          return pickedUri;
        default:
          return actionReply;
      }
    });
  }

  setUp(() {
    statusReply = <String, dynamic>{
      'available': true,
      'jobId': 'u-1',
      'phase': 'downloading',
      'progress': 42,
      'message': '正在下载内核层包',
      'currentVersion': '0.3.0-rc.4',
      'currentBuildId': '1e8afb6c4568ea37',
      'targetVersion': '0.3.0-rc.5',
      'targetBuildId': '',
      'mirror': 'npmmirror',
      'bytesDownloaded': 1024 * 1024,
      'bytesTotal': 4 * 1024 * 1024,
      'logTail': <dynamic>['[kernel] start', '[kernel] 42%'],
      'error': '',
      'canRollback': true,
      'activeBytes': 189359104,
      'previousBytes': 188000000,
      'freeBytes': 2469629952,
      'updatedAt': 1700000000000,
    };
    probeReply = <String, dynamic>{
      'ok': true,
      'cachedAt': 1700000000000,
      'versions': <dynamic>['0.3.0-rc.6', '0.3.0-rc.4', '0.2.2-rc.1'],
      'distTags': <String, dynamic>{'latest': '0.3.0-rc.4', 'next': '0.3.0-rc.6'},
      'mirrors': <dynamic>[
        <String, dynamic>{
          'id': 'npmmirror',
          'name': 'npmmirror',
          'url': 'https://registry.npmmirror.com/',
          'latencyMs': 320,
          'ok': true,
          'error': null,
          'versions': <dynamic>['0.3.0-rc.6', '0.3.0-rc.4', '0.2.2-rc.1'],
          'distTags': <String, dynamic>{'latest': '0.3.0-rc.4', 'next': '0.3.0-rc.6'},
        },
        <String, dynamic>{
          'id': 'npmjs',
          'name': 'npm 官方',
          'url': 'https://registry.npmjs.org/',
          'latencyMs': 0,
          'ok': false,
          'error': 'timeout',
        },
      ],
      'currentVersion': '0.3.0-rc.4',
      'currentBuildId': '1e8afb6c4568ea37',
    };
    actionReply = <String, dynamic>{'accepted': true, 'jobId': 'u-2'};
    logReply = '[kernel] line 1\n[kernel] line 2\n';
    pickedUri = 'content://com.android.documentsui/document/0.3.0-rc.4.zip';
    mockHost();
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('status 解析全部字段与中文阶段文案', () async {
    final client = KernelClient();
    final status = await client.status();
    expect(status.available, true);
    expect(status.busy, true);
    expect(status.progress, 42);
    expect(status.phaseLabel, '正在下载内核层包');
    expect(status.currentVersion, '0.3.0-rc.4');
    expect(status.currentBuildId, '1e8afb6c4568ea37');
    expect(status.canRollback, true);
    expect(status.logTail, ['[kernel] start', '[kernel] 42%']);
    expect(status.bytesLabel, '1.0 MB / 4.0 MB');
    expect(status.sourceLabel, '内置');
    expect(status.activeBytes, 189359104);
    expect(status.previousBytes, 188000000);
    expect(status.freeBytes, 2469629952);
    expect(status.storageLabel, '当前层 180.6 MB · 上一版本 179.3 MB · 可用 2.3 GB');
    expect(calls.single.method, 'kernelStatus');
  });

  test('storageLabel 在原生不提供字节数时回落「由系统管理」', () {
    expect(const KernelStatus().storageLabel, '由系统管理');
    expect(const KernelStatus(activeBytes: 1024 * 1024).storageLabel, '当前层 1.0 MB');
    expect(const KernelStatus(freeBytes: 512 * 1024).storageLabel, '可用 512 KB');
  });

  test('status 缺字段/坏类型不抛异常', () async {
    statusReply = <String, dynamic>{
      'available': 'yes',
      'phase': 'failed',
      'progress': '999',
      'logTail': <dynamic>['ok', 7, null],
      'canRollback': 'true',
    };
    final status = await KernelClient().status();
    expect(status.available, true);
    expect(status.progress, 100);
    expect(status.failed, true);
    expect(status.canRollback, false);
    expect(status.logTail, ['ok']);
  });

  test('probe 解析镜像与延迟，失败源保留原因', () async {
    final result = await KernelClient().probe();
    expect(result.ok, true);
    expect(result.mirrors.length, 2);
    expect(result.mirrors[0].latencyMs, 320);
    expect(result.mirrors[0].ok, true);
    expect(result.mirrors[1].ok, false);
    expect(result.mirrors[1].error, 'timeout');
    expect(result.mirrors[1].probed, true);
    expect(result.mirrors[0].versions, ['0.3.0-rc.6', '0.3.0-rc.4', '0.2.2-rc.1']);
    expect(result.mirrors[0].distTags['next'], '0.3.0-rc.6');
    expect(result.hasLiveVersions, true);
    expect(result.versions, ['0.3.0-rc.6', '0.3.0-rc.4', '0.2.2-rc.1']);
    expect(result.distTags['latest'], '0.3.0-rc.4');
    expect(result.cachedAt, 1700000000000);
    expect(calls.single.method, 'kernelProbe');
  });

  test('9 个通道方法全部按契约调用', () async {
    final client = KernelClient();
    await client.status();
    await client.probe();
    final update = await client.startUpdate(
      version: '0.3.0-rc.4',
      mirror: 'https://registry.npmmirror.com/',
      confirmDowngrade: true,
    );
    expect(update.accepted, true);
    expect(update.jobId, 'u-2');
    expect(calls.last.method, 'kernelStartUpdate');
    expect(calls.last.arguments, <String, dynamic>{
      'version': '0.3.0-rc.4',
      'mirror': 'https://registry.npmmirror.com/',
      'confirmDowngrade': true,
    });

    expect(await client.pickLayerFile(), pickedUri);
    expect(calls.last.method, 'kernelPickLayerFile');

    final imported = await client.importLayer(pickedUri!);
    expect(imported.ok, true);
    expect(calls.last.method, 'kernelImportLayer');
    expect(calls.last.arguments, <String, dynamic>{'uri': pickedUri});

    expect((await client.cancel()).ok, true);
    expect(calls.last.method, 'kernelCancel');

    expect((await client.rollback()).accepted, true);
    expect(calls.last.method, 'kernelRollback');

    actionReply = <String, dynamic>{'freedBytes': 4096};
    final cleaned = await client.cleanup();
    expect(cleaned.freedBytes, 4096);
    expect(calls.last.method, 'kernelCleanup');

    expect(await client.log(), '[kernel] line 1\n[kernel] line 2\n');
    expect(calls.last.method, 'kernelLog');

    expect(calls.map((c) => c.method).length, 9);
  });

  test('原生 ok=false、PlatformException 与 MissingPluginException 均转中文', () async {
    final client = KernelClient();
    actionReply = <String, dynamic>{'ok': false, 'error': '可用空间不足 1.5 GB'};
    final refused = await client.startUpdate(version: '0.4.0-alpha.1');
    expect(refused.ok, false);
    expect(refused.error, '可用空间不足 1.5 GB');

    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'no-picker', message: '系统没有可用的文件选择器');
    });
    expect(() => client.pickLayerFile(), throwsA(isA<KernelClientException>()));
    final actionError = await client.cancel();
    expect(actionError.ok, false);
    expect(actionError.error, '系统没有可用的文件选择器');

    messenger.setMockMethodCallHandler(channel, (call) async {
      throw MissingPluginException('no implementation');
    });
    final unavailable = await client.status();
    expect(unavailable.available, false);
    expect(unavailable.phaseLabel, '当前平台不支持内核版本管理');
  });

  test('semver 比较与动作判定', () {
    expect(compareKernelVersion('0.3.0-rc.4', '0.2.2-rc.1'), greaterThan(0));
    expect(compareKernelVersion('0.3.0-rc.5', '0.3.0-rc.4'), greaterThan(0));
    expect(compareKernelVersion('0.3.0-rc.4', '0.4.0-alpha.1'), lessThan(0));
    expect(compareKernelVersion('0.3.0', '0.3.0-rc.4'), greaterThan(0));
    expect(compareKernelVersion('0.3.0-rc.10', '0.3.0-rc.2'), greaterThan(0));
    expect(kernelActionFor('0.3.0-rc.4', '0.3.0-rc.4'), 'current');
    expect(kernelActionFor('0.3.0-rc.4', '0.3.0-rc.5'), 'update');
    expect(kernelActionFor('0.3.0-rc.4', '0.2.2-rc.1'), 'downgrade');
    expect(kernelActionLabel('update'), '更新');
    expect(kernelActionLabel('downgrade'), '回退');
    expect(kernelActionLabel('replace'), '替换');
  });

  test('watchStatus 以 600ms 轮询并在空闲时结束', () async {
    var tick = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final done = tick++ >= 2;
      return <String, dynamic>{
        'available': true,
        'phase': done ? 'idle' : 'downloading',
        'progress': done ? 100 : tick * 20,
      };
    });
    final client = KernelClient(pollInterval: const Duration(milliseconds: 10));
    final seen = await client.watchStatus(stopWhenIdle: true).toList();
    expect(seen.length, 3);
    expect(seen.last.phase, 'idle');
  });

  test('内置镜像与 compat 版本基线齐全', () {
    expect(kKernelMirrors.map((m) => m.id), <String>[
      'auto', 'npmjs', 'npmmirror', 'tencent', 'huawei',
    ]);
    expect(kKernelVersionCatalog.map((v) => v.version), containsAll([
      '0.2.2-rc.1', '0.3.0-rc.4', '0.3.0-rc.5', '0.4.0-alpha.1',
    ]));
    expect(kKernelDistTags['latest'], '0.3.0-rc.4');
  });
}
