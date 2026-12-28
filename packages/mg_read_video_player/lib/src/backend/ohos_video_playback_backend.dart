/// OHOS AVPlayer implementation of the video backend contract.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:mgread_ohos_media/mgread_ohos_media.dart';

import '../api/contracts.dart';
import '../api/models.dart';

/// Creates a fresh OHOS AVPlayer video backend.
VideoPlaybackBackend createOhosVideoPlaybackBackend() =>
    OhosVideoPlaybackBackend();

/// Owns one OHOS surface-composition controller for the lifetime of the player
/// surface.  `initSurfaceOhosView` uses the engine's native XComponent surface
/// when HCPP is enabled and otherwise follows the engine's texture path; the
/// controller must not be recreated from `build`, because AVPlayer is already
/// bound to the XComponent surface returned by the native plugin.
final class _OhosVideoSurfaceView extends StatefulWidget {
  const _OhosVideoSurfaceView();

  @override
  State<_OhosVideoSurfaceView> createState() => _OhosVideoSurfaceViewState();
}

final class _OhosVideoSurfaceViewState extends State<_OhosVideoSurfaceView> {
  late final OhosViewController _controller;

  @override
  void initState() {
    super.initState();
    final id = platformViewsRegistry.getNextPlatformViewId();
    _controller = PlatformViewsService.initSurfaceOhosView(
      id: id,
      viewType: 'mgread_ohos_video_surface',
      layoutDirection: TextDirection.ltr,
    );
  }

  @override
  Widget build(BuildContext context) {
    return OhosViewSurface(
      controller: _controller,
      hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }
}

/// Video backend that renders through a permanent native XComponent surface.
final class OhosVideoPlaybackBackend implements VideoPlaybackBackend {
  /// Creates an OHOS backend using the process-scoped media channel.
  OhosVideoPlaybackBackend({OhosMediaClient? client})
    : _client = client ?? OhosMediaClient.instance;

  final OhosMediaClient _client;
  final ValueNotifier<VideoPlaybackBackendState> _state =
      ValueNotifier<VideoPlaybackBackendState>(
        const VideoPlaybackBackendState(),
      );
  StreamSubscription<OhosMediaEvent>? _events;
  String? _sessionId;
  int _generation = 0;
  // ignore: prefer_final_fields
  double _rate = 1;
  // ignore: prefer_final_fields
  double _volume = 100;
  VideoEnhancementMode _enhancementMode = VideoEnhancementMode.off;
  bool _disposed = false;

  @override
  ValueListenable<VideoPlaybackBackendState> get state => _state;

  @override
  Widget buildSurface({required BoxFit fit, Key? key}) {
    // Keep the native XComponent permanent and full-stage. The AVPlayer owns
    // the actual video scaling through SCALED_ASPECT; changing the HCPP node's
    // geometry after metadata arrives can detach the OHOS surface from its
    // compositor and produce a black frame.
    return KeyedSubtree(
      key: key,
      child: const SizedBox.expand(child: _OhosVideoSurfaceView()),
    );
  }

  @override
  Future<void> open(
    VideoEpisode episode, {
    required Duration initialPosition,
    required bool play,
  }) async {
    _ensureActive();
    final uri = episode.uri;
    if (uri == null) {
      throw StateError('The selected video episode has no playback resource.');
    }
    final generation = ++_generation;
    _emit(
      VideoPlaybackBackendState(
        duration: episode.durationHint ?? Duration.zero,
        rate: _rate,
        volume: _volume,
        buffering: true,
        enhancementMode: _enhancementMode,
      ),
    );
    await _closeNativeSession();
    if (!_isGenerationCurrent(generation)) return;
    final sessionId = _newSessionId();
    _sessionId = sessionId;
    _events = _client.events
        .where((event) => event.sessionId == sessionId)
        .listen((event) => _handleEvent(event, generation));
    try {
      final result = await _client.openVideo(
        sessionId: sessionId,
        uri: Uri.parse(uri),
        headers: episode.httpHeaders,
        resourceType: episode.resourceType.name,
        initialPosition: initialPosition,
        play: false,
      );
      if (!_isCurrent(generation)) return;
      if (_enhancementMode == VideoEnhancementMode.ohosSuperResolution) {
        try {
          await _command(
            'setSuperResolution',
            arguments: const {'enabled': true},
          );
        } on Object {
          // A different stream or device may not support native enhancement.
          _enhancementMode = VideoEnhancementMode.off;
          _emit(_state.value.copyWith(enhancementMode: _enhancementMode));
        }
        if (!_isCurrent(generation)) return;
      }
      _emit(
        _state.value.copyWith(
          duration: result.duration ?? _state.value.duration,
          buffering: false,
          clearError: true,
        ),
      );
      if (play) {
        // The native PlatformView is permanent and the AVPlayer is bound to its
        // XComponent surface before prepare. Keep one frame boundary here so
        // the initial surface layout has been committed before play.
        await WidgetsBinding.instance.endOfFrame.timeout(
          const Duration(milliseconds: 500),
          onTimeout: () {},
        );
        if (!_isCurrent(generation)) return;
        await _client.command('play', sessionId);
      }
    } on Object catch (error) {
      if (_isCurrent(generation)) {
        _emit(
          _state.value.copyWith(
            buffering: false,
            errorMessage: '$error',
            errorKind: VideoPlaybackBackendErrorKind.unknown,
          ),
        );
      }
      rethrow;
    }
  }

  @override
  Future<void> play() => _command('play');

  @override
  Future<void> pause() => _command('pause');

  @override
  Future<void> seek(Duration position) => _command(
    'seek',
    arguments: <String, Object?>{
      'positionMs': position.inMilliseconds.clamp(0, 0x7fffffff),
    },
  );

  @override
  Future<void> setRate(double rate) => _command(
    'setRate',
    arguments: <String, Object?>{'rate': rate.clamp(0.5, 3.0)},
  )..then<void>((_) => _rate = rate.clamp(0.5, 3.0));

  @override
  Future<void> setVolume(double volume) => _command(
    'setVolume',
    arguments: <String, Object?>{'volume': (volume / 100).clamp(0.0, 1.0)},
  )..then<void>((_) => _volume = volume.clamp(0.0, 100.0));

  /// Enables the device's native super-resolution processing when supported.
  Future<void> setEnhancementMode(VideoEnhancementMode mode) async {
    if (mode == VideoEnhancementMode.anime4kFast) {
      throw UnsupportedError('Anime4K is unavailable on HarmonyOS.');
    }
    await _command(
      'setSuperResolution',
      arguments: {'enabled': mode != VideoEnhancementMode.off},
    );
    _enhancementMode = mode;
    _emit(_state.value.copyWith(enhancementMode: mode));
  }

  Future<void> _command(
    String method, {
    Map<String, Object?> arguments = const <String, Object?>{},
  }) {
    _ensureActive();
    final sessionId = _sessionId;
    if (sessionId == null) throw StateError('No video episode is open.');
    return _client.command(method, sessionId, arguments: arguments);
  }

  void _handleEvent(OhosMediaEvent event, int generation) {
    if (!_isGenerationCurrent(generation)) return;
    final value = event.value;
    final milliseconds = value is num ? value.toInt() : 0;
    switch (event.kind) {
      case 'videoSize':
        // Native SCALED_ASPECT owns resizing. Keep the mounted surface stable.
        return;
      case 'playing':
        _emit(_state.value.copyWith(playing: value == true, buffering: false));
      case 'position':
        _emit(
          _state.value.copyWith(position: Duration(milliseconds: milliseconds)),
        );
      case 'duration':
        _emit(
          _state.value.copyWith(duration: Duration(milliseconds: milliseconds)),
        );
      case 'buffering':
        _emit(_state.value.copyWith(buffering: value == true));
      case 'buffered':
        _emit(
          _state.value.copyWith(
            bufferedPosition: Duration(milliseconds: milliseconds),
          ),
        );
      case 'bufferingPercent':
        // OHOS reports a percentage separately from the playable duration.
        // Keep the last duration-based position until a duration estimate is
        // available; the buffering flag remains the authoritative state.
        break;
      case 'completed':
        _emit(
          _state.value.copyWith(
            completed: true,
            playing: false,
            buffering: false,
          ),
        );
      case 'interrupted':
        if (value == true) {
          _emit(_state.value.copyWith(playing: false, buffering: false));
        }
      case 'firstFrame':
        _emit(_state.value.copyWith(firstFrameReady: true, buffering: false));
      case 'volume':
        _emit(
          _state.value.copyWith(
            volume: ((value as num?)?.toDouble() ?? 1) * 100,
          ),
        );
      case 'rate':
        _emit(
          _state.value.copyWith(rate: (value as num?)?.toDouble() ?? _rate),
        );
      case 'state':
        final state = '$value';
        if (state == 'playing') {
          _emit(_state.value.copyWith(playing: true, buffering: false));
        } else if (state == 'paused' ||
            state == 'completed' ||
            state == 'stopped') {
          _emit(_state.value.copyWith(playing: false, buffering: false));
        }
      case 'error':
        _emit(
          _state.value.copyWith(
            buffering: false,
            errorMessage: event.message ?? 'OHOS 视频播放失败。',
            errorKind: VideoPlaybackBackendErrorKind.unknown,
          ),
        );
    }
  }

  Future<void> _closeNativeSession() async {
    final sessionId = _sessionId;
    _sessionId = null;
    await _events?.cancel();
    _events = null;
    if (sessionId != null) {
      await _client.command('dispose', sessionId);
    }
  }

  String _newSessionId() =>
      'ohos-video-${DateTime.now().microsecondsSinceEpoch}-$_generation';

  bool _isCurrent(int generation) =>
      !_disposed && generation == _generation && _sessionId != null;

  bool _isGenerationCurrent(int generation) =>
      !_disposed && generation == _generation;

  void _emit(VideoPlaybackBackendState value) {
    if (_disposed) return;
    _state.value = value;
  }

  void _ensureActive() {
    if (_disposed) throw StateError('Video backend is disposed.');
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    final sessionId = _sessionId;
    _sessionId = null;
    await _events?.cancel();
    _events = null;
    if (sessionId != null) {
      await _client.command('dispose', sessionId);
    }
    _state.dispose();
  }
}
