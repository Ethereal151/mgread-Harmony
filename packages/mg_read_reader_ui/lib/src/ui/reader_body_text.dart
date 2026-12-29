import 'package:flutter/widgets.dart';
import 'package:flutter/gestures.dart';

import '../api/models.dart';
import '../pagination/reader_text_layout.dart';

/// 小说正文和设置样张共用的对齐规则。分页和阅读锚点始终使用原文。
class ReaderBodyText extends StatelessWidget {
  const ReaderBodyText({
    super.key,
    required this.text,
    required this.style,
    required this.firstLineIndent,
    this.textScaler,
    this.endsWithSoftBreak = false,
    this.trailing,
    this.links = const [],
    this.onLink,
  }) : assert(!endsWithSoftBreak || trailing == null);

  final String text;
  final TextStyle style;
  final int firstLineIndent;
  final TextScaler? textScaler;
  final bool endsWithSoftBreak;
  final Widget? trailing;
  final List<TextReaderLink> links;
  final ValueChanged<String>? onLink;

  @override
  Widget build(BuildContext context) {
    final scaler = textScaler ?? MediaQuery.textScalerOf(context);
    final fontSize =
        style.fontSize ?? DefaultTextStyle.of(context).style.fontSize ?? 14;
    final em = scaler.scale(fontSize);
    final spacing =
        MediaQuery.maybeLetterSpacingOverrideOf(context) ??
        style.letterSpacing ??
        0;
    // SkParagraph collapses leading ideographic spaces when justifying. Reserve
    // their advance independently. WidgetSpan scales its child, unlike letterSpacing.
    final layoutStyle = style.copyWith(
      letterSpacing: spacing,
      wordSpacing: MediaQuery.maybeWordSpacingOverrideOf(context),
      locale: Localizations.maybeLocaleOf(context),
    );
    final indent = text.isEmpty
        ? 0.0
        : ReaderTextLayout.indentWidth(layoutStyle, scaler, firstLineIndent);
    final prefix = indent > 0 && em > 0
        ? WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: SizedBox(width: indent * fontSize / em, height: 0),
          )
        : null;

    if (links.isNotEmpty && onLink != null) {
      return _LinkedReaderText(
        text: text,
        links: links,
        onLink: onLink!,
        style: layoutStyle,
        scaler: scaler,
        prefix: prefix,
        trailing: trailing,
      );
    }

    Widget paragraph(String display, {int? visibleLines}) => Text.rich(
      TextSpan(
        children: [
          ?prefix,
          TextSpan(
            text: display,
            semanticsLabel: display == text ? null : text,
          ),
          if (trailing != null)
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: trailing!,
            ),
          // A full-width box wraps onto the first hidden line. The preceding
          // line now ends softly without copying text from the following page.
          if (visibleLines != null)
            const WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: SizedBox(width: double.infinity, height: 0),
            ),
        ],
      ),
      style: layoutStyle,
      textAlign: TextAlign.justify,
      textScaler: scaler,
      maxLines: visibleLines,
      semanticsLabel: visibleLines == null ? null : text,
    );

    // Only page cuts and long words/numbers need an extra layout. Keep the
    // common case (complete Chinese paragraphs) on the normal Text path.
    if (!endsWithSoftBreak && !_longRun.hasMatch(text)) return paragraph(text);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        if (!width.isFinite || width <= 0) return paragraph(text);
        // Count at the rendered width. SafeArea and system spacing overrides can
        // make a cached pagination line count shorter than the visible text.
        final painter = ReaderTextLayout(
          width: width,
          style: layoutStyle,
          direction: Directionality.of(context),
          scaler: scaler,
        ).layout(text, firstLineIndent: firstLineIndent);
        try {
          final lines = painter.computeLineMetrics();
          if (lines.isEmpty) return paragraph(text);
          // Allow the usual one- or two-character gap at a Chinese line end.
          bool tooLoose(double used) =>
              width - used > em * 2 && used < width * .8;
          // Keep a sparse line natural when the next word cannot fit. A
          // display-only hard break protects that line without changing the rest.
          StringBuffer? display;
          int start = 0;
          for (final line in lines) {
            if (line.hardBreak || !tooLoose(line.width)) continue;
            final position = painter.getPositionForOffset(
              Offset(
                line.left + line.width / 2,
                line.baseline - line.ascent / 2,
              ),
            );
            final end =
                painter.getLineBoundary(position).end -
                (prefix == null ? 0 : 1);
            if (end <= start || end >= text.length) continue;
            (display ??= StringBuffer()).writeln(text.substring(start, end));
            start = end;
          }
          display?.write(text.substring(start));
          return paragraph(
            display?.toString() ?? text,
            visibleLines: endsWithSoftBreak && !tooLoose(lines.last.width)
                ? lines.length
                : null,
          );
        } finally {
          painter.dispose();
        }
      },
    );
  }

  static final _longRun = RegExp(r'[!-~]{4,}');
}

class _LinkedReaderText extends StatefulWidget {
  const _LinkedReaderText({
    required this.text,
    required this.links,
    required this.onLink,
    required this.style,
    required this.scaler,
    this.prefix,
    this.trailing,
  });
  final String text;
  final List<TextReaderLink> links;
  final ValueChanged<String> onLink;
  final TextStyle style;
  final TextScaler scaler;
  final WidgetSpan? prefix;
  final Widget? trailing;

  @override
  State<_LinkedReaderText> createState() => _LinkedReaderTextState();
}

class _LinkedReaderTextState extends State<_LinkedReaderText> {
  final _recognizers = <String, TapGestureRecognizer>{};

  @override
  void dispose() {
    for (final recognizer in _recognizers.values) {
      recognizer.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final spans = <InlineSpan>[?widget.prefix];
    var cursor = 0;
    for (final link in widget.links) {
      final start = link.start.clamp(cursor, widget.text.length);
      final end = link.end.clamp(start, widget.text.length);
      if (start > cursor) {
        spans.add(TextSpan(text: widget.text.substring(cursor, start)));
      }
      if (end > start) {
        final recognizer = _recognizers.putIfAbsent(
          link.href,
          TapGestureRecognizer.new,
        )..onTap = () => widget.onLink(link.href);
        spans.add(
          TextSpan(
            text: widget.text.substring(start, end),
            style: const TextStyle(decoration: TextDecoration.underline),
            recognizer: recognizer,
          ),
        );
      }
      cursor = end;
    }
    if (cursor < widget.text.length) {
      spans.add(TextSpan(text: widget.text.substring(cursor)));
    }
    if (widget.trailing != null) {
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: widget.trailing!,
        ),
      );
    }
    return Text.rich(
      TextSpan(children: spans),
      style: widget.style,
      textAlign: TextAlign.justify,
      textScaler: widget.scaler,
    );
  }
}
