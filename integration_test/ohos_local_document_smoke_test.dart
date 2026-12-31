import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mg_read/core/content_library/content_library.dart';
import 'package:mg_read/core/local_documents/epub_local_document_parser.dart';
import 'package:mg_read/features/reader/application/reader_launch_request.dart';
import 'package:mg_read/features/reader/data/content_library_local_reader.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('OHOS parses local illustrated and fixed-layout EPUB files', (tester) async {
    if (Platform.operatingSystem != 'ohos') return;
    await tester.runAsync(() async {
      final directory = Directory('/data/storage/el2/base/haps/entry/files').createTempSync('epub-smoke-');
      addTearDown(() => directory.delete(recursive: true));
      const parser = EpubLocalDocumentParser();
      final library = await ContentLibrary.open(dataRoot: Directory('${directory.path}/library'));
      addTearDown(library.close);

      for (final comic in <bool>[false, true]) {
        final source = _writeEpub(directory, comic: comic);
        final output = Directory('${directory.path}/out-$comic');
        final parsed = await parser.parse(source: source, output: output);
        expect(parsed.title, 'Local smoke');
        expect(parsed.readingKind, comic ? LocalDocumentReadingKind.comic : LocalDocumentReadingKind.text);
        expect(parsed.resources, isNotEmpty);
        expect(await File('${output.path}/${parsed.resources.first.file}').exists(), isTrue);
        final blocks = <Map>[];
        for (final chapter in parsed.chapters) {
          final json = jsonDecode(await File('${output.path}/${chapter.contentFile}').readAsString()) as Map;
          blocks.addAll((json['blocks'] as List).cast<Map>());
        }
        expect(blocks.where((block) => block['type'] == 'image'), isNotEmpty);
        if (!comic) {
          expect(blocks.any((block) => (block['text'] as String? ?? '').contains('Local reading')), isTrue);
          expect(parsed.navigation, isNotEmpty);
        }
        final staged = await library.prepareLocalImport(
          LocalImportInput(fileName: 'book-$comic.epub', bytes: await source.length(), openRead: source.openRead),
        );
        expect(staged.status, LocalImportStatus.awaitingConfirmation, reason: staged.errorCode);
        final imported = await library.commitLocalImport(staged.id);
        expect(imported.status, LocalImportStatus.succeeded, reason: imported.errorCode);
        final request = await ContentLibraryLocalReader(library).launch(imported.itemId!.value);
        if (comic) {
          expect(request, isA<ComicReaderLaunchRequest>());
          final reader = request as ComicReaderLaunchRequest;
          final catalog = await reader.dataSource.loadChapterCatalog(reader.bookId);
          final chapter = await reader.dataSource.loadChapterContent(reader.bookId, catalog.items.first.id);
          expect(chapter.images, isNotEmpty);
          expect(await reader.dataSource.loadImageBytes(reader.bookId, chapter.chapterId, chapter.images.first.id), isNotEmpty);
          await (reader.dataSource as DisposableReaderDataSource).dispose();
        } else {
          expect(request, isA<NovelReaderLaunchRequest>());
          final reader = request as NovelReaderLaunchRequest;
          expect(reader.seed!.initialContent.paragraphs.any((p) => p.illustration != null), isTrue);
          await (reader.dataSource as DisposableReaderDataSource).dispose();
        }
      }
    });
  });
}

File _writeEpub(Directory directory, {required bool comic}) {
  final archive = Archive();
  void add(String name, String text) => archive.addFile(ArchiveFile.bytes(name, utf8.encode(text)));
  add('mimetype', 'application/epub+zip');
  add('META-INF/container.xml', '''<?xml version="1.0"?>
<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>
<rootfile full-path="OPS/package.opf" media-type="application/oebps-package+xml"/>
</rootfiles></container>''');
  add('OPS/package.opf', '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
<dc:identifier id="id">local-smoke</dc:identifier><dc:title>Local smoke</dc:title><dc:language>en</dc:language>
${comic ? '<meta property="rendition:layout">pre-paginated</meta>' : ''}
</metadata><manifest>
<item id="chapter" href="chapter.xhtml" media-type="application/xhtml+xml"/>
<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
<item id="image" href="page.png" media-type="image/png"/>
</manifest><spine><itemref idref="chapter"/></spine></package>''');
  add('OPS/chapter.xhtml', '''<?xml version="1.0"?>
<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter</title></head><body>
${comic ? '' : '<h1 id="start">Chapter</h1><p>Local reading <a href="#start">link</a>.</p>'}
<img src="page.png" alt="page"/></body></html>''');
  add('OPS/nav.xhtml', '''<?xml version="1.0"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
<head><title>Contents</title></head><body><nav epub:type="toc"><ol>
<li><a href="chapter.xhtml">Chapter</a></li></ol></nav></body></html>''');
  archive.addFile(
    ArchiveFile.bytes(
      'OPS/page.png',
      base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII='),
    ),
  );
  return File('${directory.path}/book-$comic.epub')..writeAsBytesSync(ZipEncoder().encode(archive), flush: true);
}
