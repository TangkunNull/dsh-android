// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。
/// 沙箱文件系统服务的 Dart 通道封装（「沙箱文件」与工作台「文件」页共用）。
///
/// 只有通道调用 + 模型解析，不做 UI。原生侧实现见
/// `ai.dsh.harness.sandbox.SandboxFs`，通道 `ai.dsh/host` 的 `sandboxFs*` 方法。
///
/// 统一契约：原生回包永远是普通 Map（`{ok:true,...}` / `{ok:false,error:"中文"}`）；
/// `ok:false` 在这里转成 [SandboxFsException]，通道不存在（桌面 / 测试）转成
/// 「当前平台不支持文件浏览」。**这里刻意不加 `.timeout()`**：`flutter_test` 的
/// 默认 messenger 返回永不完成的 Future，加 timeout 会在 teardown 留 pending Timer。
library sandbox_fs_client;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart';

/// 可浏览的三个根。
enum SandboxRoot {
  workspace('workspace', '工作区'),
  sandbox('sandbox', '沙箱系统'),
  storage('storage', '手机存储');

  const SandboxRoot(this.key, this.label);

  /// 传给原生通道的根 id。
  final String key;

  /// 界面显示的中文标签。
  final String label;
}

/// 目录项类型。未知字符串按 [other] 处理（向前兼容）。
enum SandboxFsType {
  dir('dir'),
  file('file'),
  symlink('symlink'),
  other('other');

  const SandboxFsType(this.key);

  final String key;

  static SandboxFsType parse(Object? value) {
    if (value is String) {
      for (final type in values) {
        if (type.key == value) return type;
      }
    }
    return other;
  }
}

int _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return 0;
}

bool _asBool(Object? value) => value == true;

String _asString(Object? value) => value is String ? value : '';

/// 目录项。
class SandboxFsEntry {
  final String name;

  /// 虚拟路径（根内绝对路径，如 `/etc/apt`），不是宿主真实路径。
  final String path;

  final SandboxFsType type;
  final int size;
  final int mtimeMs;

  /// 本身是符号链接但目标可解析（type 表示目标类型）。
  final bool symlink;

  const SandboxFsEntry({
    required this.name,
    required this.path,
    this.type = SandboxFsType.other,
    this.size = 0,
    this.mtimeMs = 0,
    this.symlink = false,
  });

  bool get isDir => type == SandboxFsType.dir;

  factory SandboxFsEntry.fromMap(Map<String, dynamic> map) => SandboxFsEntry(
        name: _asString(map['name']),
        path: _asString(map['path']),
        type: SandboxFsType.parse(map['type']),
        size: _asInt(map['size']),
        mtimeMs: _asInt(map['mtimeMs']),
        symlink: _asBool(map['symlink']),
      );

  Map<String, dynamic> toMap() => <String, dynamic>{
        'name': name,
        'path': path,
        'type': type.key,
        'size': size,
        'mtimeMs': mtimeMs,
        if (symlink) 'symlink': true,
      };
}

/// 单目录列表结果。
class SandboxListing {
  final String path;
  final List<SandboxFsEntry> entries;

  /// 条目超过原生上限（2000）时为 true。
  final bool truncated;

  const SandboxListing({
    required this.path,
    required this.entries,
    this.truncated = false,
  });

  factory SandboxListing.fromMap(Map<String, dynamic> map) {
    final entries = <SandboxFsEntry>[];
    final raw = map['entries'];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          entries.add(SandboxFsEntry.fromMap(item.cast<String, dynamic>()));
        }
      }
    }
    return SandboxListing(
      path: _asString(map['path']),
      entries: entries,
      truncated: _asBool(map['truncated']),
    );
  }
}

/// 文件预览。
class SandboxFilePreview {
  /// `text` | `image` | `unsupported`。
  final String kind;
  final String text;
  final String base64;
  final String mime;

  /// 文件字节数。
  final int bytes;
  final bool truncated;
  final String name;
  final int mtimeMs;
  final int size;
  final String reason;

  const SandboxFilePreview({
    required this.kind,
    this.text = '',
    this.base64 = '',
    this.mime = '',
    this.bytes = 0,
    this.truncated = false,
    this.name = '',
    this.mtimeMs = 0,
    this.size = 0,
    this.reason = '',
  });

  bool get isText => kind == 'text';
  bool get isImage => kind == 'image';
  bool get isUnsupported => kind == 'unsupported';

  /// 图片数据（[base64] 解码；非图片或空时返回空数组）。
  Uint8List get imageBytes {
    if (base64.isEmpty) return Uint8List(0);
    try {
      return base64Decode(base64);
    } catch (_) {
      return Uint8List(0);
    }
  }

  factory SandboxFilePreview.fromMap(Map<String, dynamic> map) {
    final kind = _asString(map['kind']);
    return SandboxFilePreview(
      kind: kind.isEmpty ? 'unsupported' : kind,
      text: _asString(map['text']),
      base64: _asString(map['base64']),
      mime: _asString(map['mime']),
      bytes: _asInt(map['bytes']),
      truncated: _asBool(map['truncated']),
      name: _asString(map['name']),
      mtimeMs: _asInt(map['mtimeMs']),
      size: _asInt(map['size']),
      reason: _asString(map['reason']),
    );
  }
}

/// 属性面板用的文件元信息。
class SandboxFsStat {
  final String name;
  final String path;
  final SandboxFsType type;
  final int size;
  final int mtimeMs;
  final bool symlink;

  /// 符号链接原始目标（非链接时为 null）。
  final String? linkTarget;

  const SandboxFsStat({
    required this.name,
    required this.path,
    this.type = SandboxFsType.other,
    this.size = 0,
    this.mtimeMs = 0,
    this.symlink = false,
    this.linkTarget,
  });

  bool get isDir => type == SandboxFsType.dir;

  factory SandboxFsStat.fromMap(Map<String, dynamic> map) {
    final target = map['linkTarget'];
    return SandboxFsStat(
      name: _asString(map['name']),
      path: _asString(map['path']),
      type: SandboxFsType.parse(map['type']),
      size: _asInt(map['size']),
      mtimeMs: _asInt(map['mtimeMs']),
      symlink: _asBool(map['symlink']),
      linkTarget: target is String && target.isNotEmpty ? target : null,
    );
  }
}

/// 原生返回 `ok:false` 或通道不可用时抛出的可读异常（中文 message）。
class SandboxFsException implements Exception {
  final String message;

  const SandboxFsException(this.message);

  @override
  String toString() => message;
}

/// `ai.dsh/host` 上沙箱文件的六个方法。
class SandboxFsClient {
  const SandboxFsClient({this.channel = const MethodChannel('ai.dsh/host')});

  final MethodChannel channel;

  Future<SandboxListing> list(SandboxRoot root, String path) async {
    final map = await _invoke('sandboxFsList', <String, dynamic>{
      'root': root.key,
      'path': path,
    });
    return SandboxListing.fromMap(map);
  }

  Future<SandboxFilePreview> read(SandboxRoot root, String path) async {
    final map = await _invoke('sandboxFsRead', <String, dynamic>{
      'root': root.key,
      'path': path,
    });
    return SandboxFilePreview.fromMap(map);
  }

  Future<SandboxFsStat> stat(SandboxRoot root, String path) async {
    final map = await _invoke('sandboxFsStat', <String, dynamic>{
      'root': root.key,
      'path': path,
    });
    return SandboxFsStat.fromMap(map);
  }

  /// 新建目录，返回新目录的虚拟路径。
  Future<String> mkdir(SandboxRoot root, String parentPath, String name) async {
    final map = await _invoke('sandboxFsMkdir', <String, dynamic>{
      'root': root.key,
      'parentPath': parentPath,
      'name': name,
    });
    return _asString(map['path']);
  }

  /// 同目录改名，返回新路径。
  Future<String> rename(SandboxRoot root, String path, String newName) async {
    final map = await _invoke('sandboxFsRename', <String, dynamic>{
      'root': root.key,
      'path': path,
      'newName': newName,
    });
    return _asString(map['path']);
  }

  /// 递归删除（不跟随符号链接）。
  Future<void> delete(SandboxRoot root, String path) async {
    await _invoke('sandboxFsDelete', <String, dynamic>{
      'root': root.key,
      'path': path,
    });
  }

  Future<Map<String, dynamic>> _invoke(
    String method,
    Map<String, dynamic> args,
  ) async {
    final Map<String, dynamic>? map;
    try {
      map = await channel.invokeMapMethod<String, dynamic>(method, args);
    } on MissingPluginException {
      throw const SandboxFsException('当前平台不支持文件浏览');
    } on PlatformException catch (e) {
      final message = e.message;
      throw SandboxFsException(
        message != null && message.isNotEmpty
            ? message
            : '文件操作失败（${e.code}）',
      );
    }
    if (map == null) {
      throw const SandboxFsException('原生侧没有返回结果');
    }
    final ok = map['ok'];
    if (ok != true) {
      final error = map['error'];
      throw SandboxFsException(
        error is String && error.isNotEmpty ? error : '操作失败',
      );
    }
    return map;
  }
}
