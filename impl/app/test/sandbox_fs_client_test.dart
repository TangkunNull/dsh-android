// SPDX-License-Identifier: AGPL-3.0-only
/// SandboxFsClient 的通道封装单测（mock `ai.dsh/host`）。
library sandbox_fs_client_test;

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dsh_native/sandbox_fs_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance!.defaultBinaryMessenger;
  const channel = MethodChannel('ai.dsh/host');
  const client = SandboxFsClient();

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('SandboxRoot 有 key 与中文标签', () {
    expect(SandboxRoot.workspace.key, 'workspace');
    expect(SandboxRoot.workspace.label, '工作区');
    expect(SandboxRoot.sandbox.key, 'sandbox');
    expect(SandboxRoot.sandbox.label, '沙箱系统');
    expect(SandboxRoot.storage.key, 'storage');
    expect(SandboxRoot.storage.label, '手机存储');
  });

  test('list 解析条目并按未知类型回落 other', () async {
    MethodCall? seen;
    messenger.setMockMethodCallHandler(channel, (call) async {
      seen = call;
      return <String, dynamic>{
        'ok': true,
        'path': '/etc',
        'truncated': false,
        'entries': <Map<String, dynamic>>[
          <String, dynamic>{
            'name': 'apt',
            'path': '/etc/apt',
            'type': 'dir',
            'size': 4096,
            'mtimeMs': 1700000000000,
          },
          <String, dynamic>{
            'name': 'awk',
            'path': '/etc/awk',
            'type': 'file',
            'size': 12,
            'mtimeMs': 1700000000001,
            'symlink': true,
          },
          <String, dynamic>{'name': 'weird', 'path': '/etc/weird', 'type': 'fifo'},
        ],
      };
    });

    final listing = await client.list(SandboxRoot.sandbox, '/etc');
    expect(seen!.method, 'sandboxFsList');
    expect(seen!.arguments, <String, dynamic>{'root': 'sandbox', 'path': '/etc'});
    expect(listing.path, '/etc');
    expect(listing.truncated, false);
    expect(listing.entries.length, 3);
    expect(listing.entries[0].isDir, true);
    expect(listing.entries[0].size, 4096);
    expect(listing.entries[1].symlink, true);
    expect(listing.entries[1].type, SandboxFsType.file);
    // 未知 type → other；缺省 size/mtimeMs 为 0，symlink 为 false。
    expect(listing.entries[2].type, SandboxFsType.other);
    expect(listing.entries[2].size, 0);
    expect(listing.entries[2].mtimeMs, 0);
    expect(listing.entries[2].symlink, false);
  });

  test('read 解析文本与图片预览', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'sandboxFsRead') {
        final args = (call.arguments as Map).cast<String, dynamic>();
        if (args['path'] == '/a.txt') {
          return <String, dynamic>{
            'ok': true,
            'kind': 'text',
            'text': 'hello',
            'bytes': 5,
            'truncated': false,
            'name': 'a.txt',
            'mtimeMs': 100,
            'size': 5,
          };
        }
        return <String, dynamic>{
          'ok': true,
          'kind': 'image',
          'base64': base64Encode(<int>[1, 2, 3]),
          'mime': 'image/png',
          'bytes': 3,
          'name': 'a.png',
        };
      }
      return null;
    });

    final text = await client.read(SandboxRoot.workspace, '/a.txt');
    expect(text.isText, true);
    expect(text.text, 'hello');
    expect(text.size, 5);
    expect(text.truncated, false);

    final image = await client.read(SandboxRoot.workspace, '/a.png');
    expect(image.isImage, true);
    expect(image.mime, 'image/png');
    expect(image.base64, base64Encode(<int>[1, 2, 3]));
    expect(image.imageBytes, <int>[1, 2, 3]);
  });

  test('stat 解析 linkTarget，非链接时为 null', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = (call.arguments as Map).cast<String, dynamic>();
      if (args['path'] == '/bin') {
        return <String, dynamic>{
          'ok': true,
          'name': 'bin',
          'path': '/bin',
          'type': 'dir',
          'size': 10,
          'mtimeMs': 5,
          'symlink': true,
          'linkTarget': 'usr/bin',
        };
      }
      return <String, dynamic>{
        'ok': true,
        'name': 'f.txt',
        'path': '/f.txt',
        'type': 'file',
        'size': 3,
        'mtimeMs': 6,
        'symlink': false,
      };
    });

    final bin = await client.stat(SandboxRoot.sandbox, '/bin');
    expect(bin.isDir, true);
    expect(bin.symlink, true);
    expect(bin.linkTarget, 'usr/bin');

    final file = await client.stat(SandboxRoot.workspace, '/f.txt');
    expect(file.type, SandboxFsType.file);
    expect(file.linkTarget, null);
  });

  test('mkdir / rename / delete 参数与返回值', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'sandboxFsMkdir':
          return <String, dynamic>{
            'ok': true,
            'path': '/newdir',
            'name': 'newdir',
          };
        case 'sandboxFsRename':
          return <String, dynamic>{
            'ok': true,
            'path': '/renamed',
            'oldPath': '/newdir',
          };
        case 'sandboxFsDelete':
          return <String, dynamic>{'ok': true, 'path': '/renamed'};
        default:
          return null;
      }
    });

    final created =
        await client.mkdir(SandboxRoot.workspace, '/', 'newdir');
    expect(created, '/newdir');
    expect(calls[0].arguments, <String, dynamic>{
      'root': 'workspace',
      'parentPath': '/',
      'name': 'newdir',
    });

    final renamed =
        await client.rename(SandboxRoot.workspace, '/newdir', 'renamed');
    expect(renamed, '/renamed');
    expect(calls[1].arguments, <String, dynamic>{
      'root': 'workspace',
      'path': '/newdir',
      'newName': 'renamed',
    });

    await client.delete(SandboxRoot.workspace, '/renamed');
    expect(calls[2].method, 'sandboxFsDelete');
    expect(calls[2].arguments, <String, dynamic>{
      'root': 'workspace',
      'path': '/renamed',
    });
  });

  test('ok:false 抛带中文原因的 SandboxFsException', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      return <String, dynamic>{'ok': false, 'error': '该路径超出允许范围'};
    });
    expect(
      () => client.list(SandboxRoot.workspace, '/../etc'),
      throwsA(
        isA<SandboxFsException>().having(
          (e) => e.message,
          'message',
          '该路径超出允许范围',
        ),
      ),
    );
  });

  test('ok:false 缺 error 字段给通用中文原因', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      return <String, dynamic>{'ok': false};
    });
    expect(
      () => client.read(SandboxRoot.workspace, '/a'),
      throwsA(isA<SandboxFsException>().having((e) => e.message, 'message', '操作失败')),
    );
  });

  test('通道缺失 / 平台异常给可读信息，不吞成 null', () async {
    // 未注册 mock handler → MissingPluginException。
    expect(
      () => client.list(SandboxRoot.sandbox, '/'),
      throwsA(
        isA<SandboxFsException>().having(
          (e) => e.message,
          'message',
          '当前平台不支持文件浏览',
        ),
      ),
    );

    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'boom', message: '原生炸了');
    });
    expect(
      () => client.stat(SandboxRoot.workspace, '/'),
      throwsA(isA<SandboxFsException>().having((e) => e.message, 'message', '原生炸了')),
    );
  });
}
