import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Creates a deterministic PCM tone inside the application's test sandbox.
File createOhosAudioFixture(Directory directory, {required int seconds}) {
  const sampleRate = 22050;
  final samples = sampleRate * seconds;
  final data = ByteData(44 + samples * 2);
  final bytes = data.buffer.asUint8List();
  void tag(int offset, String value) => bytes.setRange(offset, offset + value.length, value.codeUnits);
  tag(0, 'RIFF');
  data.setUint32(4, 36 + samples * 2, Endian.little);
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, sampleRate, Endian.little);
  data.setUint32(28, sampleRate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  tag(36, 'data');
  data.setUint32(40, samples * 2, Endian.little);
  for (var i = 0; i < samples; i++) {
    data.setInt16(44 + i * 2, (math.sin(2 * math.pi * 440 * i / sampleRate) * 3000).round(), Endian.little);
  }
  return File('${directory.path}/audio-$seconds.wav')..writeAsBytesSync(bytes, flush: true);
}

/// Serves only the generated files, including byte ranges requested by AVPlayer.
Future<HttpServer> serveOhosAudioFixtures(Directory directory) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    final response = request.response;
    try {
      final name = request.uri.pathSegments.length == 1 ? request.uri.pathSegments.single : '';
      if (!RegExp(r'^audio-[1-9][0-9]*\.wav$').hasMatch(name) || !const <String>['GET', 'HEAD'].contains(request.method)) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      final file = File('${directory.path}/$name');
      if (!file.existsSync()) {
        response.statusCode = HttpStatus.notFound;
        return;
      }
      final length = file.lengthSync();
      var start = 0;
      var end = length - 1;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
        if (match == null) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          return;
        }
        start = int.parse(match.group(1)!);
        end = match.group(2)!.isEmpty ? end : math.min(int.parse(match.group(2)!), end);
        if (start > end) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
          return;
        }
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$length');
      }
      response.headers.contentType = ContentType('audio', 'wav');
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.contentLength = end - start + 1;
      if (request.method == 'GET') await response.addStream(file.openRead(start, end + 1));
    } finally {
      await response.close();
    }
  });
  return server;
}
