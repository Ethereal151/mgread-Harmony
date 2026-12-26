/// Route-scoped screen-awake and application-brightness ownership for video.
///
/// Playing video holds the screen awake; pause, failure, backgrounding and
/// route disposal release it. Gesture brightness is application-local and is
/// always reset when the video route closes.
/// Samples the native device's direct-video-surface preference independently of
/// TV presentation mode; unsupported hosts keep the default backend output.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:novel_reader_ui/novel_reader_ui.dart';

import 'package:mg_read/platform/platform_capabilities.dart';

/// Reads a narrowly selected Android hardware compatibility policy.
Future<bool> readSourceVideoDirectSurfacePreference() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
  try {
    return await const MethodChannel(
          'mgread/device_profile',
        ).invokeMethod<bool>('prefersDirectVideoSurface').timeout(const Duration(seconds: 2)) ??
        false;
  } on Object {
    return false;
  }
}

@visibleForTesting
abstract interface class SourceVideoPlaybackPlatform {
  Future<void> setScreenAwake(bool active);

  Future<double> readApplicationBrightness();

  Future<void> setApplicationBrightness(double brightness);

  Future<void> resetApplicationBrightness();

  Future<double> readSystemVolume();

  Future<void> setSystemVolume(double volume);
}

final class SystemSourceVideoPlaybackPlatform implements SourceVideoPlaybackPlatform {
  SystemSourceVideoPlaybackPlatform({PlatformCapabilities? capabilities}) : _capabilities = capabilities ?? platformCapabilities;

  final PlatformCapabilities _capabilities;

  @override
  Future<void> setScreenAwake(bool active) {
    if (!_capabilities.supportsKeepScreenOn) return Future<void>.value();
    if (_capabilities.isOhos) {
      // Video window mode owns orientation and system bars. Do not reapply
      // reader immersive mode here: doing so hides the portrait status bar
      // underneath the top playback controls.
      return ReaderPlatform.instance.setVideoKeepScreenOn(active);
    }
    return WakelockPlus.toggle(enable: active);
  }

  @override
  Future<double> readApplicationBrightness() {
    if (!_capabilities.supportsApplicationBrightness) {
      return Future<double>.value(1);
    }
    return ScreenBrightness.instance.application;
  }

  @override
  Future<void> setApplicationBrightness(double brightness) {
    if (!_capabilities.supportsApplicationBrightness) {
      return Future<void>.value();
    }
    return ScreenBrightness.instance.setApplicationScreenBrightness(brightness.clamp(0.05, 1).toDouble());
  }

  @override
  Future<void> resetApplicationBrightness() {
    if (!_capabilities.supportsApplicationBrightness) {
      return Future<void>.value();
    }
    return ScreenBrightness.instance.resetApplicationScreenBrightness();
  }

  @override
  Future<double> readSystemVolume() async {
    if (!_capabilities.isAndroid && !_capabilities.isWindows) {
      throw UnsupportedError('System volume is not available on this platform.');
    }
    final value = await _systemVolumeChannel.invokeMethod<num>('getSystemVolume');
    return (value ?? 0).toDouble().clamp(0, 100);
  }

  @override
  Future<void> setSystemVolume(double volume) {
    if (!_capabilities.isAndroid && !_capabilities.isWindows) {
      return Future<void>.error(UnsupportedError('System volume is not available on this platform.'));
    }
    return _systemVolumeChannel.invokeMethod<void>('setSystemVolume', <String, Object>{'volume': volume.clamp(0, 100).toDouble()});
  }

  static const MethodChannel _systemVolumeChannel = MethodChannel('mgread/media_system_volume');
}

final class SourceVideoPlaybackPlatformController {
  SourceVideoPlaybackPlatformController() : _platform = SystemSourceVideoPlaybackPlatform();

  @visibleForTesting
  SourceVideoPlaybackPlatformController.withPlatform(this._platform);

  final SourceVideoPlaybackPlatform _platform;

  Future<void> _tail = Future<void>.value();
  bool _desiredAwake = false;
  bool _screenAwake = false;
  bool _wakeReleaseNeeded = false;
  double? _desiredBrightness;
  double? _appliedBrightness;
  bool _brightnessResetNeeded = false;
  double? _desiredSystemVolume;
  bool _closed = false;

  Future<void> setPlaybackActive(bool active) {
    if (_closed) return Future<void>.value();
    _desiredAwake = active;
    return _append(() async {
      if (_closed) return;
      final target = _desiredAwake;
      if (target && _screenAwake) return;
      if (!target && !_screenAwake && !_wakeReleaseNeeded) return;
      if (target) _wakeReleaseNeeded = true;
      if (Platform.operatingSystem == 'ohos') {
        await ReaderPlatform.instance.setVideoKeepScreenOn(target);
      } else {
        await _platform.setScreenAwake(target);
      }
      _screenAwake = target;
      if (!target) _wakeReleaseNeeded = false;
    });
  }

  Future<double?> readBrightness() async {
    if (_closed) return null;
    try {
      return (await _platform.readApplicationBrightness()).clamp(0.05, 1).toDouble();
    } on Object {
      return _appliedBrightness;
    }
  }

  Future<void> setBrightness(double brightness) {
    if (_closed) return Future<void>.value();
    _desiredBrightness = brightness.clamp(0.05, 1).toDouble();
    return _append(() async {
      if (_closed) return;
      final target = _desiredBrightness;
      if (target == null || target == _appliedBrightness) return;
      _brightnessResetNeeded = true;
      await _platform.setApplicationBrightness(target);
      _appliedBrightness = target;
    });
  }

  Future<double?> readSystemVolume() async {
    if (_closed) return null;
    try {
      return (await _platform.readSystemVolume()).clamp(0, 100).toDouble();
    } on Object {
      return null;
    }
  }

  Future<void> setSystemVolume(double volume) {
    if (_closed) return Future<void>.value();
    _desiredSystemVolume = volume.clamp(0, 100).toDouble();
    return _append(() async {
      if (_closed) return;
      final target = _desiredSystemVolume;
      if (target == null) return;
      await _platform.setSystemVolume(target);
    });
  }

  Future<void> restoreAndClose() {
    if (_closed) return _tail;
    _closed = true;
    _desiredAwake = false;
    return _append(() async {
      final operations = <Future<void>>[];
      if (_wakeReleaseNeeded || _screenAwake) {
        operations.add(_platform.setScreenAwake(false));
      }
      if (_brightnessResetNeeded) {
        operations.add(_platform.resetApplicationBrightness());
      }
      try {
        await Future.wait<void>(operations, eagerError: false);
      } finally {
        _screenAwake = false;
        _wakeReleaseNeeded = false;
        _appliedBrightness = null;
        _desiredBrightness = null;
        _brightnessResetNeeded = false;
        _desiredSystemVolume = null;
      }
    });
  }

  Future<void> _append(Future<void> Function() operation) {
    final next = _tail.then<void>((_) => operation(), onError: (_, _) => operation());
    _tail = next;
    return next;
  }
}
