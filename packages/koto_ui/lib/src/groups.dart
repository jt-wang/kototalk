import 'package:flutter/material.dart';

import 'tokens.dart';

/// Vercel / shadcn elevation: flat cards use zero shadow; only floating command
/// bars / popovers get a crisp, tight shadow.
List<BoxShadow> uiCardShadows(BuildContext context, {bool strong = false}) {
  if (!strong) return const [];
  final dark = Theme.of(context).brightness == Brightness.dark;
  return [
    BoxShadow(
      color: Colors.black.withValues(alpha: dark ? 0.55 : 0.08),
      blurRadius: 16,
      offset: const Offset(0, 6),
    ),
    BoxShadow(
      color: Colors.black.withValues(alpha: dark ? 0.25 : 0.04),
      blurRadius: 4,
      offset: const Offset(0, 2),
    ),
  ];
}

/// Quiet uppercase-feel section label above a [Group].
class GroupLabel extends StatelessWidget {
  const GroupLabel(this.text, {super.key, this.dotColor});
  final String text;
  final Color? dotColor;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, UiSpace.l + 2, 2, UiSpace.s),
      child: Text(
        text,
        style: TextStyle(
          fontSize: UiType.small,
          fontWeight: FontWeight.w500,
          letterSpacing: 0.1,
          color: c.muted,
        ),
      ),
    );
  }
}

/// Crisp shadcn `Card`: flat surface with 1px `zinc-200` / `zinc-800` border,
/// `rounded-lg` (8px) corners, and full-bleed hairline row dividers.
class Group extends StatelessWidget {
  const Group({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(UiRadius.group),
        border: Border.all(color: c.line, width: uiHairline),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(UiRadius.group),
        child: ColoredBox(
          color: c.group,
          child: Material(
            color: Colors.transparent,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, child) in children.indexed) ...[
                  if (i > 0)
                    Divider(
                      height: uiHairline,
                      thickness: uiHairline,
                      color: c.line,
                    ),
                  child,
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One crisp row inside a [Group].
class Cell extends StatelessWidget {
  const Cell({
    super.key,
    required this.title,
    this.detail,
    this.value,
    this.warning,
    this.leading,
    this.trailing,
    this.onTap,
    this.onLongPress,
    this.chevron = false,
    this.switchValue,
    this.onSwitch,
    this.destructive = false,
    this.muted = false,
    this.enabled = true,
  });

  final String title;
  final String? detail, value, warning;
  final Widget? leading, trailing;
  final VoidCallback? onTap, onLongPress;
  final bool chevron;
  final bool? switchValue;
  final ValueChanged<bool>? onSwitch;
  final bool destructive;
  final bool muted;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final titleColor = !enabled || muted
        ? c.faint
        : destructive
        ? c.red
        : c.text;
    final titleText = Text(
      title,
      style: TextStyle(
        fontSize: UiType.body,
        fontWeight: FontWeight.w500,
        color: titleColor,
        height: 1.4,
      ),
    );
    final row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          14,
          10,
          switchValue == null ? 12 : 8,
          10,
        ),
        child: Row(
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: UiSpace.m)],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (value == null)
                    titleText
                  else
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        Expanded(child: titleText),
                        const SizedBox(width: UiSpace.m),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: MediaQuery.sizeOf(context).width * 0.45,
                          ),
                          child: Text(
                            value!,
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontSize: UiType.body,
                              color: c.muted,
                              fontWeight: FontWeight.w400,
                            ),
                          ),
                        ),
                      ],
                    ),
                  if (detail != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      detail!,
                      style: TextStyle(
                        fontSize: UiType.small,
                        color: c.muted,
                        height: 1.45,
                      ),
                    ),
                  ],
                  if (warning != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      warning!,
                      style: TextStyle(
                        fontSize: UiType.small,
                        color: c.red,
                        height: 1.45,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (switchValue != null)
              Switch.adaptive(
                value: switchValue!,
                activeTrackColor: c.text,
                onChanged: enabled ? onSwitch : null,
              )
            else if (trailing != null)
              Padding(
                padding: const EdgeInsets.only(left: UiSpace.s),
                child: trailing,
              )
            else if (chevron && enabled)
              Padding(
                padding: const EdgeInsets.only(left: UiSpace.xs),
                child: Icon(Icons.chevron_right_rounded, size: 17, color: c.faint),
              ),
          ],
        ),
      ),
    );
    final tap = !enabled
        ? null
        : onTap ??
            (switchValue != null && onSwitch != null
                ? () => onSwitch!(!switchValue!)
                : null);
    return Semantics(
      button: tap != null && switchValue == null,
      enabled: enabled,
      child: InkWell(
        onTap: tap,
        onLongPress: enabled ? onLongPress : null,
        child: row,
      ),
    );
  }
}
