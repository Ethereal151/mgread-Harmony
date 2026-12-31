import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mg_read_video_player/mg_read_video_player.dart';
import 'package:integration_test/integration_test.dart';
import 'package:novel_reader_ui/novel_reader_ui.dart';
import 'package:mgread_ohos_media/mgread_ohos_media.dart';

import 'fixtures/ohos_video_fixture.dart';

// The default is a generated H.264 test pattern. A URL override exercises
// network sources independently of the local descriptor smoke test.
const _videoUrl = String.fromEnvironment('OHOS_VIDEO_SMOKE_URL');
const _videoResourceType = String.fromEnvironment('OHOS_VIDEO_SMOKE_RESOURCE_TYPE', defaultValue: 'video');
const _testSuperResolution = bool.fromEnvironment('OHOS_VIDEO_SMOKE_SUPER_RESOLUTION');
const _expectNoSuperResolution = bool.fromEnvironment('OHOS_VIDEO_SMOKE_EXPECT_SUPER_RESOLUTION_UNAVAILABLE');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('OHOS AVPlayer video renders a native surface and restores the window', (WidgetTester tester) async {
    if (Platform.operatingSystem != 'ohos') return;
    Directory? fixtureDirectory;
    addTearDown(() {
      final directory = fixtureDirectory;
      if (directory != null && directory.existsSync()) directory.deleteSync(recursive: true);
    });

    final window = ReaderPlatform.instance;
    await window.setReaderSystemUi(keepScreenOn: true, immersiveMode: false);
    await window.setVideoWindowMode(fullscreen: true);
    addTearDown(() async {
      await window.setVideoWindowMode(fullscreen: false);
      await window.setReaderSystemUi(keepScreenOn: false, immersiveMode: false);
    });

    final client = OhosMediaClient.instance;
    const sessionId = 'ohos-video-smoke';
    final firstFrame = Completer<void>();
    final buffered = Completer<void>();
    final events = <OhosMediaEvent>[];
    final subscription = client.events.where((event) => event.sessionId == sessionId).listen((event) {
      events.add(event);
      if (event.kind == 'error') debugPrint('OHOS video smoke error: ${event.message}');
      if (event.kind == 'firstFrame' && !firstFrame.isCompleted) {
        firstFrame.complete();
      }
      if (event.kind == 'buffered' && event.value is num && !buffered.isCompleted) {
        buffered.complete();
      }
    });
    addTearDown(subscription.cancel);
    addTearDown(() => client.command('dispose', sessionId));

    final surface = createOhosVideoPlaybackBackend();
    addTearDown(surface.dispose);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: surface.buildSurface(fit: BoxFit.contain),
      ),
    );
    await tester.pump();
    // Give the native XComponent time to attach before sending media commands.
    await Future<void>.delayed(const Duration(seconds: 1));

    var videoUri = Uri.tryParse(_videoUrl) ?? Uri();
    var resourceType = _videoResourceType;
    if (_videoUrl.isEmpty) {
      // The integration runner uses the entry ability sandbox. Avoid a platform
      // channel during fixture setup, which can stall in the test binding.
      final support = Directory('/data/storage/el2/base/haps/entry/files');
      if (!support.existsSync()) throw StateError('OHOS entry files directory unavailable');
      final key = DateTime.now().microsecondsSinceEpoch.toRadixString(16).padLeft(64, '0');
      final directory = Directory('${support.path}/video-downloads/$key');
      fixtureDirectory = directory;
      directory.createSync(recursive: true);
      final file = File('${directory.path}/video.mp4');
      file.writeAsBytesSync(base64Decode(ohosVideoFixtureBase64), flush: true);
      debugPrint('OHOS video smoke: fixture ready');
      videoUri = file.uri;
      resourceType = 'cachedFile';
    }
    debugPrint('OHOS video smoke: entering real async');
    await tester.runAsync(() async {
      debugPrint('OHOS video smoke: sending open');
      final opening = client.openVideo(
        sessionId: sessionId,
        uri: videoUri,
        headers: const <String, String>{},
        resourceType: resourceType,
        initialPosition: Duration.zero,
        play: false,
      );
      debugPrint('OHOS video smoke: open sent');
      final opened = await opening.timeout(const Duration(seconds: 45));
      expect(opened.sessionId, sessionId);
      expect(opened.duration, isNotNull);

      if (_testSuperResolution) {
        var unavailable = false;
        final elapsed = Stopwatch()..start();
        try {
          await client.command('setSuperResolution', sessionId, arguments: const {'enabled': true}).timeout(const Duration(seconds: 6));
        } on PlatformException catch (error) {
          expect(error.code, 'operation_failed');
          unavailable = true;
          debugPrint('OHOS video smoke: super resolution unavailable (${error.message})');
        }
        expect(elapsed.elapsed, lessThan(const Duration(seconds: 6)));
        if (_expectNoSuperResolution) expect(unavailable, isTrue);
        // Playback must still reach the first frame when enhancement is unavailable.
      }
      debugPrint('OHOS video smoke: configuring initialized player');
      await client.command('setRate', sessionId, arguments: const <String, Object?>{'rate': 1.25});
      await client.command('seek', sessionId, arguments: const <String, Object?>{'positionMs': 0});
      await client.command('play', sessionId).timeout(const Duration(seconds: 30));
      debugPrint('OHOS video smoke: playing');
      await firstFrame.future.timeout(const Duration(seconds: 30));
      // Local descriptors need no network buffer and may never emit CACHED_DURATION.
      if (_videoUrl.isNotEmpty) await buffered.future.timeout(const Duration(seconds: 30));
      await client.command('pause', sessionId);

      expect(events.any((event) => event.kind == 'playing'), isTrue);
      expect(events.any((event) => event.kind == 'firstFrame'), isTrue);
      if (_videoUrl.isNotEmpty) {
        final bufferedEvent = events.lastWhere((event) => event.kind == 'buffered');
        expect(bufferedEvent.value, isA<num>());
        expect((bufferedEvent.value! as num).toDouble(), greaterThanOrEqualTo(0));
      }
    });
    await tester.pump(const Duration(milliseconds: 200));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
