import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:fl_clash/common/boot_record.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'windows_application_icon.dart';

const _platformProbeTimeout = Duration(seconds: 2);

class App {
  static App? _instance;
  late MethodChannel methodChannel;
  Function()? onExit;
  Function()? onPackagesChanged;
  final floatingKeyboard = ValueNotifier(false);

  App._internal() {
    methodChannel = const MethodChannel('$packageName/app');
    methodChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'exit':
          if (onExit != null) {
            await onExit!();
          }
        case 'packagesChanged':
          onPackagesChanged?.call();
        case 'floatingImeChanged':
          floatingKeyboard.value = call.arguments as bool;
        default:
          throw MissingPluginException();
      }
    });
  }

  factory App() {
    _instance ??= App._internal();
    return _instance!;
  }

  Future<bool?> moveTaskToBack() async {
    return methodChannel.invokeMethod<bool>('moveTaskToBack');
  }

  Future<bool> supportsAppUpdates() async {
    return await methodChannel.invokeMethod<bool>('supportsAppUpdates') ??
        false;
  }

  Future<void> installUpdateApk(String path, String version, int versionCode) {
    return methodChannel.invokeMethod<void>('installUpdateApk', {
      'path': path,
      'version': version,
      'versionCode': versionCode,
    });
  }

  Future<bool?> enterLightweightMode() async {
    return methodChannel.invokeMethod<bool>('enterLightweightMode');
  }

  Future<List<Package>> getPackages({
    List<String> knownPackages = const [],
  }) async {
    final packagesString = await methodChannel.invokeMethod<String>(
      'getPackages',
      {'knownPackages': knownPackages},
    );
    if (packagesString == null || packagesString.isEmpty) {
      return const [];
    }
    return Isolate.run(() => _parsePackages(packagesString));
  }

  Future<bool> isInstalledAppsPermissionGranted() async {
    return await methodChannel.invokeMethod<bool>(
          'isInstalledAppsPermissionGranted',
        ) ??
        true;
  }

  Future<bool> requestInstalledAppsPermission() async {
    return await methodChannel.invokeMethod<bool>(
          'requestInstalledAppsPermission',
        ) ??
        false;
  }

  /// Android 17 drops traffic between the app and the local network until the
  /// user grants this; earlier versions answer true.
  Future<bool> requestLocalNetworkPermission() async {
    return await methodChannel.invokeMethod<bool>(
          'requestLocalNetworkPermission',
        ) ??
        false;
  }

  Future<List<String>> getChinaPackageNames() async {
    final packageNamesString = await methodChannel.invokeMethod<String>(
      'getChinaPackageNames',
    );
    if (packageNamesString == null || packageNamesString.isEmpty) {
      return const [];
    }
    return Isolate.run(() => _parsePackageNames(packageNamesString));
  }

  final Map<String, ImageProvider?> _packageIcons = {};
  final Map<String, Future<ImageProvider?>> _packageIconTasks = {};
  final TaskPool _packageIconPool = TaskPool(maxConcurrentIconLoads);

  ImageProvider? getCachedPackageIcon(String packageName) {
    return _packageIcons[packageName];
  }

  Future<ImageProvider?> getPackageIcon(
    String packageName, {
    bool desktop = false,
  }) {
    if (_packageIcons.containsKey(packageName)) {
      return Future.value(_packageIcons[packageName]);
    }
    return _packageIconTasks[packageName] ??= _loadPackageIcon(
      packageName,
      desktop,
    );
  }

  Future<ImageProvider?> _loadPackageIcon(
    String packageName,
    bool desktop,
  ) async {
    var icon = await _requestPackageIcon(packageName, desktop);
    if (icon == null && !desktop && packageName.isNotEmpty) {
      icon = await getPackageIcon('');
    }
    _packageIcons[packageName] = icon;
    unawaited(_packageIconTasks.remove(packageName));
    return icon;
  }

  Future<ImageProvider?> _requestPackageIcon(
    String packageName,
    bool desktop,
  ) async {
    try {
      if (desktop) {
        final bytes = await _packageIconPool.run(
          () => Platform.isWindows
              ? loadWindowsApplicationIcon(packageName)
              : methodChannel.invokeMethod<Uint8List>(
                  'getApplicationIcon',
                  packageName,
                ),
        );
        return bytes == null || bytes.isEmpty ? null : MemoryImage(bytes);
      }
      final path = await _packageIconPool.run(
        () => methodChannel.invokeMethod<String>('getPackageIcon', {
          'packageName': packageName,
        }),
      );
      if (path == null || path.isEmpty) {
        return null;
      }
      return FileImage(File(path));
    } catch (error) {
      commonPrint.log('getPackageIcon error: $error');
      return null;
    }
  }

  @visibleForTesting
  void clearPackageIconCache() {
    _packageIcons.clear();
    _packageIconTasks.clear();
  }

  Future<bool?> tip(String? message) async {
    return methodChannel.invokeMethod<bool>('tip', {'message': '$message'});
  }

  Future<bool?> initShortcuts() async {
    return methodChannel.invokeMethod<bool>('initShortcuts', {
      'start': currentAppLocalizations.start,
      'stop': currentAppLocalizations.stop,
      'toggle': currentAppLocalizations.toggle,
    });
  }

  Future<bool?> updateExcludeFromRecents(bool value) async {
    return methodChannel.invokeMethod<bool>('updateExcludeFromRecents', {
      'value': value,
    });
  }

  /// Android only: the camera plugin asks for the permission on its own, but
  /// only while it builds a controller, which is after CameraX has already
  /// reported the camera list. Asking here keeps a fresh install from seeing an
  /// empty list.
  Future<bool?> requestCameraPermission() async {
    if (!Platform.isAndroid) return true;
    try {
      return await methodChannel.invokeMethod<bool>('requestCameraPermission');
    } on MissingPluginException {
      return null;
    }
  }

  Future<bool?> openAppSettings() async {
    if (!Platform.isAndroid) return false;
    return methodChannel.invokeMethod<bool>('openAppSettings');
  }

  Future<AppExitInfo?> getLastExitInfo() async {
    try {
      final raw = await methodChannel
          .invokeMapMethod<String, Object?>('getLastExitInfo')
          .timeout(_platformProbeTimeout);
      return AppExitInfo.fromJson(raw);
    } catch (error) {
      commonPrint.log(
        'Failed to read the last process exit info: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      return null;
    }
  }
}

List<Package> _parsePackages(String raw) {
  final decoded = jsonDecode(raw) as List<dynamic>;
  return {for (final item in decoded) Package.fromJson(item)}.toList();
}

List<String> _parsePackageNames(String raw) {
  final decoded = jsonDecode(raw) as List<dynamic>;
  return [for (final item in decoded) item.toString()];
}

final app = system.isAndroid || system.isOhos ? App() : null;
