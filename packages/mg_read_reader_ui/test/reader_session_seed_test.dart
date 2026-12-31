import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_reader_ui/novel_reader_ui.dart';

void main() {
  testWidgets('horizontal pages open links through the host source', (
    tester,
  ) async {
    final source = _SeedDataSource()..releaseFirstPage();
    await tester.pumpWidget(
      MaterialApp(
        home: TextReaderView(
          bookId: 'seed-book',
          dataSource: source,
          stateStore: _SeedStateStore(
            TextReaderPreferences.defaults.copyWith(
              navigationMode: ReaderNavigationMode.horizontalPages,
            ),
          ),
          chapterPreloadCount: 0,
          seed: ReaderSessionSeed(
            book: const ReaderBookInfo(id: 'seed-book', title: 'Book'),
            initialChapter: const ReaderChapterInfo(
              id: 'chapter-0',
              title: 'Chapter',
              index: 0,
            ),
            initialContent: TextChapterContent(
              chapterId: 'chapter-0',
              title: 'Chapter',
              paragraphs: const [
                TextParagraph(
                  id: 'link',
                  text: 'Linked',
                  links: [TextReaderLink(0, 6, '#target')],
                ),
              ],
            ),
            catalogTotal: 600,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final linkedText = find.byWidgetPredicate(
      (widget) =>
          widget is RichText &&
          widget.text.toPlainText(includePlaceholders: false) == 'Linked',
    );
    final paragraph = tester.renderObject<RenderParagraph>(linkedText.first);
    final start = paragraph.text.toPlainText().indexOf('Linked');
    final box = paragraph
        .getBoxesForSelection(
          TextSelection(baseOffset: start, extentOffset: start + 6),
        )
        .first;
    await tester.tapAt(paragraph.localToGlobal(box.toRect().center));
    await tester.pumpAndSettle();
    expect(source.openedLinks, [('chapter-0', '#target')]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final mode in ReaderNavigationMode.values) {
    testWidgets('illustrations remain visible and addressable in $mode', (
      tester,
    ) async {
      final source = _SeedDataSource()..releaseFirstPage();
      final controller = TextReaderController();
      final image = MemoryImage(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=',
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: TextReaderView(
            bookId: 'seed-book',
            controller: controller,
            dataSource: source,
            stateStore: _SeedStateStore(
              TextReaderPreferences.defaults.copyWith(navigationMode: mode),
            ),
            chapterPreloadCount: 0,
            seed: ReaderSessionSeed(
              book: const ReaderBookInfo(id: 'seed-book', title: 'Book'),
              initialChapter: _chapter(0),
              initialContent: TextChapterContent(
                chapterId: 'chapter-0',
                title: 'Chapter',
                paragraphs: [
                  const TextParagraph(id: 'before', text: 'Before'),
                  TextParagraph(
                    id: 'image',
                    text: '\uFFFC',
                    illustration: TextReaderIllustration(
                      image: image,
                      aspectRatio: .4,
                    ),
                  ),
                  const TextParagraph(id: 'after', text: 'After'),
                ],
              ),
              catalogTotal: 600,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Before'), findsWidgets);
      if (mode == ReaderNavigationMode.horizontalPages) {
        unawaited(controller.nextPage());
        await tester.pumpAndSettle();
      }
      expect(find.byType(Image), findsWidgets);
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    });
  }
  testWidgets(
    'seed renders before catalog I/O and defers 500-row completion until the catalog opens',
    (tester) async {
      final dataSource = _SeedDataSource();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TextReaderView(
              bookId: 'seed-book',
              dataSource: dataSource,
              stateStore: const _SeedStateStore(),
              chapterPreloadCount: 0,
              seed: ReaderSessionSeed(
                book: const ReaderBookInfo(id: 'seed-book', title: '种子书'),
                initialChapter: const ReaderChapterInfo(
                  id: 'chapter-0',
                  title: '第一章',
                  index: 0,
                ),
                initialContent: TextChapterContent(
                  chapterId: 'chapter-0',
                  title: '第一章',
                  paragraphs: <TextParagraph>[
                    TextParagraph(id: 'p-0', text: '种子首帧正文'),
                  ],
                ),
                catalogTotal: 600,
              ),
            ),
          ),
        ),
      );

      await _pumpUntil(
        tester,
        () => find.textContaining('种子首帧正文').evaluate().isNotEmpty,
      );
      expect(dataSource.bookLoads, 0);
      expect(dataSource.contentLoads, 0);
      await _pumpUntil(tester, () => dataSource.firstPageStarted.isCompleted);
      expect(dataSource.pageSizes, <int>[100]);
      expect(find.textContaining('种子首帧正文'), findsWidgets);

      dataSource.releaseFirstPage();
      await tester.pumpAndSettle();
      final surface = find.byKey(
        const ValueKey<String>('reader-content-surface'),
      );
      await tester.tapAt(tester.getCenter(surface));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('reader-toolbar-refresh-chapter')),
        findsNothing,
      );
      await tester.tap(find.text('目录'));
      await _pumpUntil(tester, () => dataSource.pageSizes.length == 2);
      await tester.pumpAndSettle();

      expect(dataSource.pageSizes, <int>[100, 500]);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() predicate) async {
  for (var attempt = 0; attempt < 120 && !predicate(); attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(predicate(), isTrue);
}

final class _SeedDataSource
    implements TextReaderDataSource, TextReaderLinkDataSource {
  final firstPageStarted = Completer<void>();
  final _firstPageRelease = Completer<void>();
  final pageSizes = <int>[];
  var bookLoads = 0;
  var contentLoads = 0;
  final openedLinks = <(String, String)>[];

  @override
  Future<ReaderProgress?> openTextLink(
    String bookId,
    String chapterId,
    String href,
  ) async {
    openedLinks.add((chapterId, href));
    return null;
  }

  void releaseFirstPage() => _firstPageRelease.complete();

  @override
  Future<ReaderBookInfo> loadBookInfo(String bookId) async {
    bookLoads++;
    return const ReaderBookInfo(id: 'seed-book', title: '不得读取');
  }

  @override
  Future<ChapterCatalogPage> loadChapterCatalog(
    String bookId, {
    String? cursor,
    int pageSize = 100,
  }) async {
    pageSizes.add(pageSize);
    if (cursor == null) {
      if (!firstPageStarted.isCompleted) firstPageStarted.complete();
      await _firstPageRelease.future;
      return ChapterCatalogPage(
        items: _chapters(0, 100),
        total: 600,
        hasMore: true,
        nextCursor: '99',
      );
    }
    return ChapterCatalogPage(
      items: _chapters(100, 600),
      total: 600,
      hasMore: false,
    );
  }

  @override
  Future<ReaderChapterInfo> loadChapterAtIndex(
    String bookId,
    int index,
  ) async => _chapter(index);

  @override
  Future<TextChapterContent> loadChapterContent(
    String bookId,
    String chapterId,
  ) async {
    contentLoads++;
    return TextChapterContent(
      chapterId: chapterId,
      title: chapterId,
      paragraphs: <TextParagraph>[
        TextParagraph(id: '$chapterId-p', text: '不得读取'),
      ],
    );
  }
}

List<ReaderChapterInfo> _chapters(int start, int end) => <ReaderChapterInfo>[
  for (var index = start; index < end; index++) _chapter(index),
];

ReaderChapterInfo _chapter(int index) => ReaderChapterInfo(
  id: 'chapter-$index',
  title: '第 ${index + 1} 章',
  index: index,
);

final class _SeedStateStore implements TextReaderStateStore {
  const _SeedStateStore([this.preferences]);
  final TextReaderPreferences? preferences;

  @override
  Future<void> addBookmark(ReaderBookmark bookmark) async {}

  @override
  Future<List<ReaderBookmark>> loadBookmarks(String bookId) async =>
      const <ReaderBookmark>[];

  @override
  Future<TextReaderPreferences?> loadPreferences() async => preferences;

  @override
  Future<ReaderProgress?> loadProgress(String bookId) async => null;

  @override
  Future<void> removeBookmark(String bookId, String bookmarkId) async {}

  @override
  Future<void> savePreferences(TextReaderPreferences preferences) async {}

  @override
  Future<void> saveProgress(String bookId, ReaderProgress progress) async {}
}
