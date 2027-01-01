import 'package:flutter/material.dart';

import 'tokens.dart';

/// Semantic branch slot for [MindMapBranch].
enum MindMapTone { accent, blue, green, amber }

/// One category branch in [VisualMindMap].
class MindMapBranch {
  const MindMapBranch({
    required this.title,
    required this.tone,
    required this.items,
  });

  final String title;
  final MindMapTone tone;
  final List<MindMapLeaf> items;
}

/// One leaf node inside a [MindMapBranch].
class MindMapLeaf {
  const MindMapLeaf({required this.text, this.meta});

  final String text;
  final String? meta;
}

/// Vercel / shadcn monochrome structured tree card: pure zinc hierarchy,
/// crisp 1px tree connectors, `rounded-md` count badges, and 1-tap plain-text
/// outline toggle + copy.
class VisualMindMap extends StatefulWidget {
  const VisualMindMap({
    super.key,
    required this.title,
    this.subtitle,
    required this.branches,
    required this.markdownOutline,
    this.onCopyOutline,
  });

  final String title;
  final String? subtitle;
  final List<MindMapBranch> branches;
  final String markdownOutline;
  final VoidCallback? onCopyOutline;

  @override
  State<VisualMindMap> createState() => _VisualMindMapState();
}

class _VisualMindMapState extends State<VisualMindMap> {
  bool _textMode = false;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final nonEmpty = [
      for (final b in widget.branches)
        if (b.items.isNotEmpty) b,
    ];

    return Container(
      decoration: BoxDecoration(
        color: c.group,
        borderRadius: BorderRadius.circular(UiRadius.group),
        border: Border.all(color: c.line, width: uiHairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(14, 9, 10, 9),
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              border: Border(bottom: BorderSide(color: c.line, width: uiHairline)),
            ),
            child: Row(
              children: [
                Icon(Icons.account_tree_outlined, size: 14, color: c.muted),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _textMode ? 'Markdown 大纲' : '结构图',
                    style: TextStyle(
                      fontSize: UiType.small,
                      fontWeight: FontWeight.w500,
                      color: c.text,
                    ),
                  ),
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(UiRadius.control),
                  onTap: () => setState(() => _textMode = !_textMode),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    child: Text(
                      _textMode ? '树状视图' : '纯文本',
                      style: TextStyle(
                        fontSize: UiType.small,
                        fontWeight: FontWeight.w500,
                        color: c.muted,
                      ),
                    ),
                  ),
                ),
                if (widget.onCopyOutline != null) ...[
                  const SizedBox(width: 4),
                  InkWell(
                    borderRadius: BorderRadius.circular(UiRadius.control),
                    onTap: widget.onCopyOutline,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                      decoration: BoxDecoration(
                        color: c.group,
                        borderRadius: BorderRadius.circular(UiRadius.control),
                        border: Border.all(color: c.line, width: uiHairline),
                      ),
                      child: Text(
                        '复制大纲',
                        style: TextStyle(
                          fontSize: UiType.small,
                          fontWeight: FontWeight.w500,
                          color: c.text,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (_textMode)
            Padding(
              padding: const EdgeInsets.all(14),
              child: SelectableText(
                widget.markdownOutline,
                style: TextStyle(
                  fontSize: UiType.body,
                  color: c.text,
                  height: 1.6,
                ),
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle,
                      borderRadius: BorderRadius.circular(UiRadius.control),
                      border: Border.all(color: c.line, width: uiHairline),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: UiType.body,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.2,
                            color: c.text,
                            height: 1.35,
                          ),
                        ),
                        if (widget.subtitle != null &&
                            widget.subtitle!.isNotEmpty) ...[
                          const SizedBox(height: 3),
                          Text(
                            widget.subtitle!,
                            style: TextStyle(
                              fontSize: UiType.small,
                              color: c.muted,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  for (final (bi, branch) in nonEmpty.indexed)
                    _BranchTreeRow(
                      branch: branch,
                      isLast: bi == nonEmpty.length - 1,
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _BranchTreeRow extends StatelessWidget {
  const _BranchTreeRow({required this.branch, required this.isLast});

  final MindMapBranch branch;
  final bool isLast;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 20,
            child: CustomPaint(
              painter: _TreeLinePainter(color: c.line, isLast: isLast, hubY: 13),
            ),
          ),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: isLast ? 0 : 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        branch.title,
                        style: TextStyle(
                          fontSize: UiType.small,
                          fontWeight: FontWeight.w600,
                          color: c.text,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius: BorderRadius.circular(UiRadius.control),
                          border: Border.all(color: c.line, width: uiHairline),
                        ),
                        child: Text(
                          '${branch.items.length}',
                          style: TextStyle(
                            fontSize: UiType.small,
                            fontWeight: FontWeight.w500,
                            color: c.muted,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  for (final (li, item) in branch.items.indexed)
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(
                            width: 16,
                            child: CustomPaint(
                              painter: _TreeLinePainter(
                                color: c.line,
                                isLast: li == branch.items.length - 1,
                                hubY: 17,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Container(
                              margin: EdgeInsets.only(
                                bottom: li == branch.items.length - 1 ? 0 : 6,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 11,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: c.group,
                                borderRadius: BorderRadius.circular(UiRadius.control),
                                border: Border.all(color: c.line, width: uiHairline),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    item.text,
                                    style: TextStyle(
                                      fontSize: UiType.body,
                                      color: c.text,
                                      height: 1.45,
                                    ),
                                  ),
                                  if (item.meta != null && item.meta!.isNotEmpty) ...[
                                    const SizedBox(height: 3),
                                    Text(
                                      item.meta!,
                                      style: TextStyle(
                                        fontSize: UiType.small,
                                        color: c.muted,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TreeLinePainter extends CustomPainter {
  const _TreeLinePainter({
    required this.color,
    required this.isLast,
    required this.hubY,
  });

  final Color color;
  final bool isLast;
  final double hubY;

  @override
  void paint(Canvas canvas, Size size) {
    const x = 6.0;
    final y = hubY.clamp(6.0, size.height);
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    canvas.drawLine(Offset(x, 0), Offset(x, isLast ? y - 5 : size.height), paint);
    final path = Path()
      ..moveTo(x, (y - 6).clamp(0.0, size.height))
      ..quadraticBezierTo(x, y, size.width, y);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _TreeLinePainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.isLast != isLast ||
      oldDelegate.hubY != hubY;
}
