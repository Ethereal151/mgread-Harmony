part of 'text_reader_view.dart';

Widget _readerIllustration(
  TextReaderIllustration illustration,
  double height,
) => SizedBox(
  height: height,
  child: Image(
    image: illustration.image,
    fit: BoxFit.contain,
    semanticLabel: illustration.description,
    errorBuilder: (context, error, stack) =>
        const Center(child: Icon(Icons.broken_image_outlined)),
  ),
);

/// 组合纵向滚动正文、评论占位和下一章入口。
extension _TextReaderVerticalContentWidgets on _TextReaderViewState {
  Future<void> _openTextLink(String chapterId, String href) async {
    final source = widget.dataSource;
    if (source is! TextReaderLinkDataSource) return;
    try {
      final target = await (source as TextReaderLinkDataSource).openTextLink(
        widget.bookId,
        chapterId,
        href,
      );
      if (!mounted || target == null) return;
      await _chapterInfoAtIndex(target.chapterIndex);
      if (!mounted) return;
      await _openChapter(
        target.chapterId,
        restoreProgress: target,
        dismissControls: true,
        showLoadingOverlay: true,
      );
    } on Object {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text(ReaderStrings.chapterUrlOpenFailed)),
        );
      }
    }
  }

  Widget _buildVerticalReader() {
    final List<TextParagraph> paragraphs = _content!.paragraphs;
    final bool showChapterComments =
        widget.extensions.commentFeed != null &&
        _preferences.showChapterComments;
    final bool showParagraphComments =
        widget.extensions.commentFeed != null &&
        _preferences.showParagraphComments;
    final int chapterSummaryIndex = paragraphs.length + 1;
    final int nextChapterIndex =
        chapterSummaryIndex + (showChapterComments ? 1 : 0);
    return GestureDetector(
      key: const ValueKey<String>('reader-content-surface'),
      behavior: HitTestBehavior.translucent,
      onTapUp: (_) {
        if (_readerInteractionBlocked) {
          if (_readerSettingsVisible) {
            _dismissReaderSettingsFromReader();
          } else {
            _dismissReaderControlsFromReader();
          }
          return;
        }
        _stopAutoReading();
        _setControlsVisible(!_controlsVisible);
      },
      child: SafeArea(
        child: NotificationListener<UserScrollNotification>(
          onNotification: (UserScrollNotification notification) {
            if (!_autoScrolling &&
                notification.direction != ScrollDirection.idle) {
              _stopAutoReading();
            }
            return false;
          },
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final double contentWidth =
                  (constraints.maxWidth - _preferences.horizontalPadding * 2)
                      .clamp(1, constraints.maxWidth.clamp(1, double.infinity));
              _prepareVerticalItemExtents(
                width: contentWidth,
                textDirection: Directionality.of(context),
                itemCount: nextChapterIndex + 1,
                hasParagraphComments: showParagraphComments,
                hasChapterComments: showChapterComments,
              );
              return ListView.builder(
                controller: _verticalController,
                physics: _readerInteractionBlocked
                    ? const NeverScrollableScrollPhysics()
                    : null,
                padding: EdgeInsets.fromLTRB(
                  _preferences.horizontalPadding,
                  _preferences.topPadding,
                  _preferences.horizontalPadding,
                  _preferences.bottomPadding,
                ),
                itemCount: nextChapterIndex + 1,
                itemExtentBuilder: (int index, _) => _verticalItemExtent(index),
                itemBuilder: (BuildContext context, int index) {
                  if (index == 0) {
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 28),
                      child: Text(
                        _content!.title,
                        style: _titleTextStyle,
                        textScaler: _textScaler,
                      ),
                    );
                  }
                  if (index <= paragraphs.length) {
                    final TextParagraph paragraph = paragraphs[index - 1];
                    if (paragraph.illustration case final illustration?) {
                      return Padding(
                        key: _paragraphKey(paragraph.id),
                        padding: EdgeInsets.only(
                          bottom: _preferences.paragraphSpacing,
                        ),
                        child: _readerIllustration(
                          illustration,
                          illustration.heightFor(
                            contentWidth,
                            contentWidth * 2,
                          ),
                        ),
                      );
                    }
                    final ReaderCommentTarget target =
                        ReaderCommentTarget.paragraph(
                          widget.bookId,
                          _content!.chapterId,
                          paragraph.id,
                        );
                    return Column(
                      key: _paragraphKey(paragraph.id),
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Padding(
                          padding: EdgeInsets.only(
                            bottom: _preferences.paragraphSpacing,
                          ),
                          child: ReaderBodyText(
                            text: paragraph.text,
                            links: paragraph.links,
                            onLink: (href) => unawaited(
                              _openTextLink(_content!.chapterId, href),
                            ),
                            style: _bodyTextStyle,
                            firstLineIndent: _preferences.firstLineIndent,
                            textScaler: _textScaler,
                            trailing: showParagraphComments
                                ? _inlineParagraphComment(
                                    target: target,
                                    onPressed: () => _showComments(
                                      target,
                                      title:
                                          ReaderCommentStrings.paragraphTitle,
                                    ),
                                  )
                                : null,
                          ),
                        ),
                      ],
                    );
                  }
                  if (showChapterComments && index == chapterSummaryIndex) {
                    return _buildChapterCommentSummary();
                  }
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: OutlinedButton(
                      key: const ValueKey<String>(
                        'reader-vertical-next-chapter',
                      ),
                      onPressed: () =>
                          unawaited(_nextChapter(showLoadingOverlay: true)),
                      child: const Text(ReaderStrings.nextChapter),
                    ),
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }
}
