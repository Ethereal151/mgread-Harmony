import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mgread_ohos_media/mgread_ohos_media.dart';

import 'fixtures/ohos_audio_fixture.dart';

const _mediaSmokeUrl = String.fromEnvironment('OHOS_MEDIA_SMOKE_URL');
const _mediaSmokeHoldMs = int.fromEnvironment('OHOS_MEDIA_SMOKE_HOLD_MS', defaultValue: 500);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('OHOS AVPlayer opens and controls a short audio track', (WidgetTester tester) async {
    if (Platform.operatingSystem != 'ohos') return;
    final root = Directory('/data/storage/el2/base/haps/entry/files').createTempSync('audio-smoke-');
    addTearDown(() => root.delete(recursive: true));
    createOhosAudioFixture(root, seconds: 3);
    createOhosAudioFixture(root, seconds: 6);
    final server = await serveOhosAudioFixtures(root);
    addTearDown(() => server.close(force: true));
    final firstUri = _mediaSmokeUrl.isEmpty ? Uri.parse('http://127.0.0.1:${server.port}/audio-3.wav') : Uri.parse(_mediaSmokeUrl);
    final client = OhosMediaClient.instance;
    const sessionId = 'ohos-media-smoke';
    final result = await client.openAudio(
      sessionId: sessionId,
      uri: firstUri,
      headers: const <String, String>{},
      initialPosition: Duration.zero,
      play: false,
      trackId: 'smoke-track',
      title: 'MgRead OHOS smoke',
      artist: 'MgRead',
    );
    expect(result.sessionId, sessionId);
    final firstDuration = result.duration;
    expect(firstDuration, isNotNull);

    addTearDown(() => client.command('dispose', sessionId));
    await client.command('setRate', sessionId, arguments: const <String, Object?>{'rate': 1.25});
    await client.command('seek', sessionId, arguments: const <String, Object?>{'positionMs': 0});
    await client.command('play', sessionId);
    await tester.pump(Duration(milliseconds: _mediaSmokeHoldMs < 0 ? 0 : _mediaSmokeHoldMs));
    await client.command('pause', sessionId);

    final switched = await client.openAudio(
      sessionId: sessionId,
      uri: Uri.parse('http://127.0.0.1:${server.port}/audio-6.wav'),
      headers: const <String, String>{},
      initialPosition: Duration.zero,
      play: false,
      trackId: 'smoke-track-switched',
      title: 'MgRead OHOS switched track',
      artist: 'MgRead',
    );
    expect(switched.sessionId, sessionId);
    expect(switched.duration, isNotNull);
    expect(switched.duration, greaterThan(firstDuration!));
    await client.command('play', sessionId);
    await tester.pump(Duration(milliseconds: _mediaSmokeHoldMs < 0 ? 0 : _mediaSmokeHoldMs));
    await client.command('pause', sessionId);
  });
}
