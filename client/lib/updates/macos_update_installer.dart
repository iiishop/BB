import 'dart:io';

import 'package:flutter/services.dart';

import 'release_policy.dart';
import 'update_contract.dart';

class MacosUpdateInstaller implements UpdateInstaller {
  const MacosUpdateInstaller({
    this._channel = const MethodChannel('bb/macos_update'),
    this._quit = exit,
  });

  final MethodChannel _channel;
  final Never Function(int) _quit;

  Future<Directory> cacheDirectory() async {
    final path = await _channel.invokeMethod<String>('cacheDirectory');
    if (path != null && Directory(path).isAbsolute) return Directory(path);
    throw StateError('无法读取 BB 的 macOS 更新暂存目录。');
  }

  @override
  Future<UpdatePlatformInfo> platformInfo() async {
    final info = await _channel.invokeMapMethod<String, Object?>(
      'platformInfo',
    );
    if (info
        case {
          'architecture': final String architecture,
          'version': final String version,
          'buildNumber': final int buildNumber,
        }
        when buildNumber > 0) {
      ReleaseVersion.parse(version);
      return UpdatePlatformInfo(
        os: 'macos',
        architecture: architecture,
        version: version,
        buildNumber: buildNumber,
      );
    }
    throw StateError('无法读取已安装 BB 的 macOS 版本。');
  }

  @override
  Future<UpdateInstallResult> install(VerifiedUpdate update) async {
    try {
      final installed = await _channel.invokeMethod<bool>('install', {
        'archive': update.file.absolute.path,
        'size': update.release.asset.size,
        'sha256': update.sha256,
        'version': update.release.version,
      });
      if (installed != true) throw StateError('macOS 更新未完成，请重试。');
    } on PlatformException catch (error) {
      throw StateError(error.message ?? 'macOS 更新未完成，请重试。');
    }
    // The gate remains held until the old process has exited.
    _quit(0);
  }
}
