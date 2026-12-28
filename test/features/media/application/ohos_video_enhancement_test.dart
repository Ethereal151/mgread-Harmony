import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mg_read_video_player/src/api/models.dart';
import 'package:mg_read_video_player/src/backend/ohos_video_playback_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('native enhancement is applied and retained across video episodes', () async {
    const methods = MethodChannel('mgread/ohos_media');
    const events = MethodChannel('mgread/ohos_media/events');
    final calls = <MethodCall>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      if (call.method == 'video.open') {
        return <String, Object?>{'sessionId': (call.arguments as Map)['sessionId']};
      }
      return null;
    });
    final backend = OhosVideoPlaybackBackend();
    addTearDown(() async {
      await backend.dispose();
      messenger.setMockMethodCallHandler(methods, null);
      messenger.setMockMethodCallHandler(events, null);
    });
    final episode = VideoEpisode(id: '1', title: 'Episode', uri: 'https://example.com/video.mp4');
    await backend.open(episode, initialPosition: Duration.zero, play: false);
    await backend.setEnhancementMode(VideoEnhancementMode.ohosSuperResolution);
    expect(backend.state.value.enhancementMode, VideoEnhancementMode.ohosSuperResolution);
    await backend.open(episode, initialPosition: Duration.zero, play: false);
    final enhancement = calls.where((call) => call.method == 'setSuperResolution').toList();
    expect(enhancement, hasLength(2));
    expect((enhancement.last.arguments as Map)['enabled'], isTrue);
    await backend.setEnhancementMode(VideoEnhancementMode.off);
    expect((calls.last.arguments as Map)['enabled'], isFalse);
    await expectLater(backend.setEnhancementMode(VideoEnhancementMode.anime4kFast), throwsUnsupportedError);
  });
}
