import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mgread_ohos_media/mgread_ohos_media.dart';

import 'fixtures/ohos_audio_fixture.dart';

// When OHOS_AUDIO_BACKGROUND_READY=true appears, send Home with HDC, then
// resume EntryAbility before this hold expires. The test checks lifecycle and
// advancing positions while the application is backgrounded.
const _backgroundHoldMs = int.fromEnvironment('OHOS_AUDIO_BACKGROUND_HOLD_MS', defaultValue: 35000);
const _requireLifecycle = bool.fromEnvironment('OHOS_AUDIO_BACKGROUND_REQUIRE_LIFECYCLE', defaultValue: true);

final class _LifecycleProbe with WidgetsBindingObserver {
  AppLifecycleState? state;
  final states = <AppLifecycleState>[];
  final backgroundPositions = <int>[];

  bool get isBackground => state == AppLifecycleState.paused || state == AppLifecycleState.hidden;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    this.state = state;
    states.add(state);
    debugPrint('OHOS_AUDIO_LIFECYCLE=${state.name}');
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('OHOS AVSession keeps audio position advancing while the app is backgrounded', (tester) async {
    if (Platform.operatingSystem != 'ohos') return;
    final directory = await Directory.systemTemp.createTemp('mgread-audio-background-');
    addTearDown(() async => directory.delete(recursive: true));
    createOhosAudioFixture(directory, seconds: 90);
    final server = await serveOhosAudioFixtures(directory);
    addTearDown(() async => server.close(force: true));
    final client = OhosMediaClient.instance;
    const sessionId = 'ohos-audio-background-smoke';
    final positions = <int>[];
    final lifecycle = _LifecycleProbe();
    WidgetsBinding.instance.addObserver(lifecycle);
    final subscription = client.events.where((event) => event.sessionId == sessionId && event.kind == 'position').listen((event) {
      if (event.value is num) {
        final position = (event.value! as num).toInt();
        positions.add(position);
        if (lifecycle.isBackground) lifecycle.backgroundPositions.add(position);
      }
    });
    addTearDown(() async {
      WidgetsBinding.instance.removeObserver(lifecycle);
      await subscription.cancel();
      await client.command('dispose', sessionId);
    });

    await client.openAudio(
      sessionId: sessionId,
      uri: Uri(scheme: 'http', host: InternetAddress.loopbackIPv4.address, port: server.port, path: '/audio-90.wav'),
      headers: const <String, String>{},
      initialPosition: Duration.zero,
      play: true,
      loop: _requireLifecycle,
      trackId: 'background-smoke-track',
      title: 'MgRead background smoke',
      artist: 'MgRead',
    );
    if (_requireLifecycle) {
      for (var attempt = 0; attempt < 60 && !positions.any((position) => position > 0); attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      expect(positions.any((position) => position > 0), isTrue, reason: 'Playback must start before backgrounding.');
    }
    debugPrint('OHOS_AUDIO_BACKGROUND_READY=true');
    await tester.pump(const Duration(milliseconds: 500));
    await Future<void>.delayed(Duration(milliseconds: _backgroundHoldMs < 0 ? 0 : _backgroundHoldMs));
    debugPrint('OHOS_AUDIO_BACKGROUND_MAX_POSITION=${positions.isEmpty ? 0 : positions.reduce((a, b) => a > b ? a : b)}');
    expect(positions.any((position) => position > 0), isTrue);
    if (_requireLifecycle) {
      debugPrint('OHOS_AUDIO_BACKGROUND_STATES=${lifecycle.states.map((state) => state.name).join(',')}');
      debugPrint('OHOS_AUDIO_BACKGROUND_POSITIONS=${lifecycle.backgroundPositions.join(',')}');
      expect(lifecycle.states.any((state) => state == AppLifecycleState.paused || state == AppLifecycleState.hidden), isTrue);
      expect(lifecycle.states.last, AppLifecycleState.resumed);
      expect(lifecycle.backgroundPositions.toSet().length, greaterThan(1));
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
