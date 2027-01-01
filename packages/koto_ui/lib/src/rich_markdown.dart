import 'package:flutter/material.dart';

import 'tokens.dart';

/// Editorial-grade, CJK-safe Markdown renderer shared by KotoTalk AI
/// replies. Supports:
/// - Headings (`#`, `##`, `###`) with clean visual hierarchy
/// - Unordered (`-`, `*`, `•`) & ordered (`1.`) lists with hanging indents
/// - Blockquotes (`> `), fenced code blocks (`` ``` ``), horizontal rules (`---`),
///   and pipe tables (`| a | b |`)
/// - CJK-safe inline `**bold**` (handles `**业务模式转型：**`), `*italic*`,
///   `` `code` ``, `[label](url)`, and inline clickable `[mm:ss]` / `[h:mm:ss]`
///   timestamp pills (automatically deduplicating adjacent identical timestamps
///   such as `[14:58][14:58]`).
class RichAiMarkdown extends StatelessWidget {
  const RichAiMarkdown({
    super.key,
    required this.text,
    this.baseFontSize = 15,
    this.textColor,
    this.onTimestampTap,
    this.selectable = true,
  });

  final String text;
  final double baseFontSize;
  final Color? textColor;

  /// Called with the raw timestamp string (e.g. `"01:30"` or `"1:02:15"`) when
  /// the user taps an inline timestamp pill.
  final ValueChanged<String>? onTimestampTap;
  final bool selectable;

  static final _inlineRe = RegExp(
    r'(\*\*[^*\n]+?\*\*|`[^`\n]+?`|\*[^*\n]+?\*|\[(?:\d{1,2}:)?\d{1,2}:\d{2}\]|\[[^\]\n]+\]\((?:https?://[^\s)]+)\))',
  );

  static final _headingRe = RegExp(r'^(#{1,3})\s+(.+)$');
  static final _ulRe = RegExp(r'^(\s*)[-*•]\s+(.+)$');
  static final _olRe = RegExp(r'^(\s*)(\d+)[.)]\s+(.+)$');
  static final _hrRe = RegExp(r'^\s*([-*_])\1{2,}\s*$');
  static final _tableSepRe = RegExp(r'^\s*\|?(?:\s*:?-{2,}:?\s*\|)+\s*:?-{2,}:?\s*\|?\s*$');

  List<InlineSpan> _parseInline(
    BuildContext context,
    String line, {
    double? fontSize,
    Color? color,
    FontWeight? weight,
  }) {
    final c = UiColors.of(context);
    final size = fontSize ?? baseFontSize;
    final bodyColor = color ?? textColor ?? c.text.withValues(alpha: 0.92);
    final strongColor = color ?? textColor ?? c.text;
    final spans = <InlineSpan>[];
    var cursor = 0;
    String? lastTs;
    var hasPrecedingProse = false;

    void addPlain(String s) {
      if (s.isEmpty) return;
      if (s.trim().isNotEmpty) {
        lastTs = null;
        hasPrecedingProse = true;
      }
      spans.add(
        TextSpan(
          text: s,
          style: TextStyle(
            fontSize: size,
            height: 1.58,
            fontWeight: weight,
            color: bodyColor,
          ),
        ),
      );
    }

    for (final m in _inlineRe.allMatches(line)) {
      if (m.start > cursor) {
        addPlain(line.substring(cursor, m.start));
      }
      final tok = m.group(0)!;
      if (tok.startsWith('**') && tok.endsWith('**') && tok.length > 4) {
        lastTs = null;
        hasPrecedingProse = true;
        spans.add(
          TextSpan(
            text: tok.substring(2, tok.length - 2),
            style: TextStyle(
              fontSize: size,
              height: 1.58,
              fontWeight: FontWeight.w600,
              color: strongColor,
            ),
          ),
        );
      } else if (tok.startsWith('`') && tok.endsWith('`') && tok.length > 2) {
        lastTs = null;
        hasPrecedingProse = true;
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 2),
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: c.line, width: uiHairline),
              ),
              child: Text(
                tok.substring(1, tok.length - 1),
                style: TextStyle(
                  fontSize: (size - 2).clamp(11, 15).toDouble(),
                  height: 1.3,
                  color: strongColor,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        );
      } else if (tok.startsWith('*') && tok.endsWith('*') && tok.length > 2) {
        lastTs = null;
        hasPrecedingProse = true;
        spans.add(
          TextSpan(
            text: tok.substring(1, tok.length - 1),
            style: TextStyle(
              fontSize: size,
              height: 1.58,
              fontStyle: FontStyle.italic,
              color: bodyColor,
            ),
          ),
        );
      } else if (tok.startsWith('[') && tok.endsWith(')')) {
        // Markdown link [label](url) -> render clean label in restrained blue.
        final closeBracket = tok.indexOf('](');
        final label = closeBracket > 1 ? tok.substring(1, closeBracket) : tok;
        lastTs = null;
        hasPrecedingProse = true;
        spans.add(
          TextSpan(
            text: label,
            style: TextStyle(
              fontSize: size,
              height: 1.58,
              color: c.blue,
              decoration: TextDecoration.underline,
              decorationColor: c.blue.withValues(alpha: 0.45),
            ),
          ),
        );
      } else if (tok.startsWith('[') && tok.endsWith(']')) {
        final ts = tok.substring(1, tok.length - 1);
        // Deduplicate back-to-back identical timestamps like [14:58][14:58].
        if (ts != lastTs) {
          if (hasPrecedingProse && lastTs == null) {
            spans.add(const TextSpan(text: ' '));
          }
          lastTs = ts;
          spans.add(
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: Padding(
                padding: const EdgeInsets.only(right: 5, top: 1, bottom: 1),
                child: _InlineTimestampPill(
                  label: ts,
                  onTap: onTimestampTap == null ? null : () => onTimestampTap!(ts),
                ),
              ),
            ),
          );
        }
      }
      cursor = m.end;
    }

    if (cursor < line.length) {
      addPlain(line.substring(cursor));
    }
    if (spans.isEmpty) {
      addPlain(line);
    }
    return spans;
  }

  List<String> _splitTableRow(String line) {
    var s = line.trim();
    if (s.startsWith('|')) s = s.substring(1);
    if (s.endsWith('|')) s = s.substring(0, s.length - 1);
    return s.split('|').map((cell) => cell.trim()).toList();
  }

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final normalized = text.replaceAll('\r\n', '\n').trim();
    if (normalized.isEmpty) return const SizedBox.shrink();

    final lines = normalized.split('\n');
    final blocks = <Widget>[];
    var i = 0;

    while (i < lines.length) {
      final raw = lines[i];
      final trimmed = raw.trim();

      if (trimmed.isEmpty) {
        if (blocks.isNotEmpty) blocks.add(const SizedBox(height: 8));
        i++;
        continue;
      }

      // 1. Fenced code block (```)
      if (trimmed.startsWith('```')) {
        final codeLines = <String>[];
        i++;
        while (i < lines.length && !lines[i].trim().startsWith('```')) {
          codeLines.add(lines[i]);
          i++;
        }
        if (i < lines.length) i++; // consume closing fence
        blocks.add(
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 10),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(UiRadius.control),
              border: Border.all(color: c.line, width: uiHairline),
            ),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Text(
                codeLines.join('\n'),
                style: TextStyle(
                  fontSize: UiType.small,
                  height: 1.5,
                  color: c.text,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        );
        continue;
      }

      // 2. Horizontal rule (--- / ***)
      if (_hrRe.hasMatch(trimmed)) {
        blocks.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Divider(
              height: uiHairline,
              thickness: uiHairline,
              color: c.line,
            ),
          ),
        );
        i++;
        continue;
      }

      // 3. Heading (# / ## / ###)
      final hMatch = _headingRe.firstMatch(trimmed);
      if (hMatch != null) {
        final level = hMatch.group(1)!.length;
        final headingText = hMatch.group(2)!.trim();
        if (blocks.isNotEmpty) blocks.add(const SizedBox(height: 12));
        final hSize = level == 1
            ? (baseFontSize + 4)
            : (level == 2 ? (baseFontSize + 2) : (baseFontSize + 0.5));
        blocks.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text.rich(
                  TextSpan(
                    children: _parseInline(
                      context,
                      headingText,
                      fontSize: hSize,
                      color: textColor ?? c.text,
                      weight: FontWeight.w700,
                    ),
                  ),
                ),
                if (level <= 2) ...[
                  const SizedBox(height: 6),
                  Divider(
                    height: uiHairline,
                    thickness: uiHairline,
                    color: c.line.withValues(alpha: 0.7),
                  ),
                ],
              ],
            ),
          ),
        );
        i++;
        continue;
      }

      // 4. Pipe table (header + separator + body rows)
      if (trimmed.contains('|') &&
          i + 1 < lines.length &&
          _tableSepRe.hasMatch(lines[i + 1])) {
        final header = _splitTableRow(trimmed);
        i += 2;
        final rows = <List<String>>[];
        while (i < lines.length && lines[i].trim().contains('|')) {
          rows.add(_splitTableRow(lines[i]));
          i++;
        }
        final colCount = header.length;
        blocks.add(
          Container(
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
              color: c.group,
              borderRadius: BorderRadius.circular(UiRadius.control),
              border: Border.all(color: c.line, width: uiHairline),
            ),
            clipBehavior: Clip.antiAlias,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Table(
                defaultColumnWidth: const IntrinsicColumnWidth(),
                border: TableBorder.symmetric(
                  inside: BorderSide(color: c.line, width: uiHairline),
                ),
                children: [
                  TableRow(
                    decoration: BoxDecoration(color: c.surfaceSubtle),
                    children: [
                      for (var col = 0; col < colCount; col++)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                          child: Text.rich(
                            TextSpan(
                              children: _parseInline(
                                context,
                                header[col],
                                fontSize: UiType.small,
                                color: c.text,
                                weight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  for (final row in rows)
                    TableRow(
                      children: [
                        for (var col = 0; col < colCount; col++)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 8,
                            ),
                            child: Text.rich(
                              TextSpan(
                                children: _parseInline(
                                  context,
                                  col < row.length ? row[col] : '',
                                  fontSize: UiType.small,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
        );
        continue;
      }

      // 5. Blockquote (> ...)
      if (trimmed.startsWith('>')) {
        final quoteLines = <String>[];
        while (i < lines.length && lines[i].trim().startsWith('>')) {
          final q = lines[i].trim().replaceFirst(RegExp(r'^>\s?'), '');
          if (q.isNotEmpty) quoteLines.add(q);
          i++;
        }
        blocks.add(
          Container(
            margin: const EdgeInsets.only(bottom: 10),
            padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(color: c.blue.withValues(alpha: 0.6), width: 3),
              ),
              color: c.surfaceSubtle.withValues(alpha: 0.55),
              borderRadius: const BorderRadius.only(
                topRight: Radius.circular(6),
                bottomRight: Radius.circular(6),
              ),
            ),
            child: Text.rich(
              TextSpan(
                children: _parseInline(
                  context,
                  quoteLines.join('\n'),
                  fontSize: baseFontSize - 0.5,
                  color: c.muted,
                ),
              ),
            ),
          ),
        );
        continue;
      }

      // 6. Unordered list item (- / * / •)
      final ulMatch = _ulRe.firstMatch(raw);
      if (ulMatch != null) {
        final indent = ulMatch.group(1)!.length >= 2 ? 14.0 : 0.0;
        final body = ulMatch.group(2)!.trim();
        blocks.add(
          Padding(
            padding: EdgeInsets.only(left: indent, bottom: 9),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 9, left: 2, right: 10),
                  child: Container(
                    width: indent > 0 ? 4 : 5,
                    height: indent > 0 ? 4 : 5,
                    decoration: BoxDecoration(
                      color: indent > 0 ? c.muted : c.faint,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(children: _parseInline(context, body)),
                  ),
                ),
              ],
            ),
          ),
        );
        i++;
        continue;
      }

      // 7. Ordered list item (1. / 2))
      final olMatch = _olRe.firstMatch(raw);
      if (olMatch != null) {
        final indent = olMatch.group(1)!.length >= 2 ? 14.0 : 0.0;
        final numStr = olMatch.group(2)!;
        final body = olMatch.group(3)!.trim();
        blocks.add(
          Padding(
            padding: EdgeInsets.only(left: indent, bottom: 9),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 24,
                  child: Text(
                    '$numStr.',
                    style: TextStyle(
                      fontSize: baseFontSize - 1,
                      height: 1.62,
                      fontWeight: FontWeight.w600,
                      color: c.muted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(children: _parseInline(context, body)),
                  ),
                ),
              ],
            ),
          ),
        );
        i++;
        continue;
      }

      // 8. Normal paragraph
      blocks.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text.rich(TextSpan(children: _parseInline(context, trimmed))),
        ),
      );
      i++;
    }

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: blocks,
    );
    return selectable ? SelectionArea(child: content) : content;
  }
}

class _InlineTimestampPill extends StatelessWidget {
  const _InlineTimestampPill({required this.label, this.onTap});
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: c.blue.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: c.blue.withValues(alpha: 0.28),
          width: uiHairline,
        ),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          height: 1.2,
          fontWeight: FontWeight.w500,
          color: c.blue,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
    if (onTap == null) return pill;
    return InkWell(
      key: ValueKey('inline-ts-$label'),
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: pill,
    );
  }
}
