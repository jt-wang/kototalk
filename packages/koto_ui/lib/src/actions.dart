import 'package:flutter/material.dart';

import 'groups.dart';
import 'tokens.dart';

/// shadcn `Button`: crisp `rounded-md` (6px), pure zinc-950 / zinc-50 primary
/// fill or 1px-bordered secondary variant.
class Button extends StatelessWidget {
  const Button(
    this.label, {
    super.key,
    this.onPressed,
    this.primary = true,
    this.accent = false,
    this.destructive = false,
    this.expand = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool primary, accent, destructive, expand;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final fill = !primary
        ? c.group
        : destructive
        ? c.red
        : c.text;
    final ink = !primary
        ? (destructive ? c.red : c.text)
        : destructive
        ? Colors.white
        : c.onText;
    final baseStyle = Theme.of(context).textTheme.labelLarge;
    return FilledButton(
      onPressed: onPressed,
      style: FilledButton.styleFrom(
        minimumSize: Size(expand ? double.infinity : 0, expand ? 48 : 42),
        padding: const EdgeInsets.symmetric(horizontal: 18),
        shape: primary
            ? const StadiumBorder()
            : StadiumBorder(
                side: BorderSide(color: c.line, width: uiHairline),
              ),
        backgroundColor: fill,
        foregroundColor: ink,
        disabledBackgroundColor: c.surfaceSubtle,
        disabledForegroundColor: c.faint,
        textStyle: (baseStyle ?? const TextStyle()).copyWith(
          fontSize: UiType.body,
          fontWeight: FontWeight.w600,
        ),
        elevation: 0,
      ),
      child: Text(label),
    );
  }
}

/// shadcn ghost `Link` button.
class Link extends StatelessWidget {
  const Link(
    this.label, {
    super.key,
    this.onPressed,
    this.inline = false,
    this.destructive = false,
  });
  final String label;
  final VoidCallback? onPressed;
  final bool inline, destructive;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final baseStyle = Theme.of(context).textTheme.labelLarge;
    return TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        foregroundColor: destructive ? c.red : c.text,
        minimumSize: const Size(0, 34),
        padding: inline ? EdgeInsets.zero : const EdgeInsets.symmetric(horizontal: 10),
        tapTargetSize: inline ? MaterialTapTargetSize.shrinkWrap : null,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(UiRadius.control)),
        textStyle: (baseStyle ?? const TextStyle()).copyWith(
          fontSize: UiType.body,
          fontWeight: FontWeight.w500,
        ),
      ),
      child: Text(label, textAlign: TextAlign.end),
    );
  }
}

enum NoteTone { neutral, error, success }

/// Inline status line.
class Note extends StatelessWidget {
  const Note(
    this.text, {
    super.key,
    this.tone = NoteTone.neutral,
    this.busy = false,
    this.action,
    this.onAction,
  });

  final String text;
  final NoteTone tone;
  final bool busy;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final color = switch (tone) {
      NoteTone.neutral => c.muted,
      NoteTone.error => c.red,
      NoteTone.success => c.green,
    };
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: kMinInteractiveDimension),
      child: Row(
        children: [
          if (busy) ...[
            SizedBox.square(
              dimension: 15,
              child: CircularProgressIndicator(strokeWidth: 1.8, color: c.text),
            ),
            const SizedBox(width: UiSpace.s),
          ],
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: UiType.body, color: color, height: 1.45),
            ),
          ),
          if (action != null) ...[
            const SizedBox(width: UiSpace.s),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: MediaQuery.sizeOf(context).width / 2,
              ),
              child: Link(action!, onPressed: onAction),
            ),
          ],
        ],
      ),
    );
  }
}

/// Empty state.
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.title,
    this.body,
    this.action,
    this.onAction,
  });
  final String title;
  final String? body, action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: UiSpace.page,
        vertical: UiSpace.xl,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: UiType.item,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.2,
              color: c.text,
            ),
          ),
          if (body != null) ...[
            const SizedBox(height: UiSpace.xs),
            Text(
              body!,
              style: TextStyle(
                fontSize: UiType.body,
                color: c.muted,
                height: 1.5,
              ),
            ),
          ],
          if (action != null) ...[
            const SizedBox(height: UiSpace.l),
            Button(action!, onPressed: onAction),
          ],
        ],
      ),
    );
  }
}

/// Confirmation dialog.
Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  String? body,
  required String action,
  bool destructive = false,
}) async {
  final yes = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: body == null ? null : Text(body),
      actions: [
        Link('取消', onPressed: () => Navigator.pop(ctx, false)),
        Link(
          action,
          destructive: destructive,
          onPressed: () => Navigator.pop(ctx, true),
        ),
      ],
    ),
  );
  return yes == true;
}

/// shadcn `Badge` / `SelectTrigger` button (`rounded-md`, 1px border, pure zinc).
class PillChip extends StatelessWidget {
  const PillChip({
    super.key,
    required this.label,
    this.icon,
    this.active = false,
    this.dropdown = false,
    this.tint,
    this.onTap,
  });

  final String label;
  final IconData? icon;
  final bool active;
  final bool dropdown;
  final Color? tint;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final bg = active ? c.text : c.group;
    final fg = active ? c.onText : c.text;
    final border = active ? c.text : c.line;
    final iconColor = active ? c.onText : c.muted;
    return Material(
      color: bg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(UiRadius.control),
        side: BorderSide(color: border, width: uiHairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 14, color: iconColor),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: UiType.small,
                    fontWeight: FontWeight.w500,
                    color: fg,
                    height: 1.25,
                  ),
                ),
              ),
              if (dropdown && onTap != null) ...[
                const SizedBox(width: 4),
                Icon(
                  Icons.unfold_more_rounded,
                  size: 14,
                  color: active ? c.onText : c.muted,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// shadcn `Tabs` (`bg-muted p-1 rounded-lg` + `bg-background rounded-md` active tab).
class SegmentedOption<T> {
  const SegmentedOption({
    this.key,
    required this.value,
    required this.label,
    this.icon,
  });

  final Key? key;
  final T value;
  final String label;
  final IconData? icon;
}

class SegmentedToggle<T> extends StatelessWidget {
  const SegmentedToggle({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final T value;
  final List<SegmentedOption<T>> options;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(UiRadius.group),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final opt in options)
            _SegmentButton<T>(
              key: opt.key,
              option: opt,
              selected: opt.value == value,
              onTap: () => onChanged(opt.value),
            ),
        ],
      ),
    );
  }
}

class _SegmentButton<T> extends StatelessWidget {
  const _SegmentButton({
    super.key,
    required this.option,
    required this.selected,
    required this.onTap,
  });

  final SegmentedOption<T> option;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? c.group : Colors.transparent,
          borderRadius: BorderRadius.circular(UiRadius.control),
          border: selected ? Border.all(color: c.line, width: 0.5) : null,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (option.icon != null) ...[
              Icon(
                option.icon,
                size: 13,
                color: selected ? c.text : c.muted,
              ),
              const SizedBox(width: 5),
            ],
            Text(
              option.label,
              style: TextStyle(
                fontSize: UiType.small,
                fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
                color: selected ? c.text : c.muted,
                height: 1.2,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One verb action inside [FloatingActionDock].
class DockAction {
  const DockAction({
    this.key,
    required this.icon,
    required this.label,
    this.tooltip,
    this.onPressed,
    this.destructive = false,
    this.highlighted = false,
  });

  final Key? key;
  final IconData icon;
  final String label;
  final String? tooltip;
  final VoidCallback? onPressed;
  final bool destructive;
  final bool highlighted;
}

/// Vercel / shadcn floating command bar (`rounded-xl border shadow-lg`).
class FloatingActionDock extends StatelessWidget {
  const FloatingActionDock({super.key, required this.actions});

  final List<DockAction> actions;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    return SafeArea(
      top: false,
      child: Container(
        margin: const EdgeInsets.fromLTRB(UiSpace.m, UiSpace.s, UiSpace.m, UiSpace.m),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        decoration: BoxDecoration(
          color: c.raised,
          borderRadius: BorderRadius.circular(UiRadius.card),
          border: Border.all(color: c.line, width: uiHairline),
          boxShadow: uiCardShadows(context, strong: true),
        ),
        child: Row(
          children: [
            for (final action in actions)
              Expanded(
                child: Tooltip(
                  message: action.tooltip ?? action.label,
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      key: action.key,
                      borderRadius: BorderRadius.circular(UiRadius.control),
                      onTap: action.onPressed,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          vertical: 7,
                          horizontal: 2,
                        ),
                        decoration: action.highlighted && action.onPressed != null
                            ? BoxDecoration(
                                color: c.text,
                                borderRadius: BorderRadius.circular(UiRadius.control),
                              )
                            : null,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              action.icon,
                              size: 17,
                              color: action.onPressed == null
                                  ? c.faint
                                  : action.destructive
                                  ? c.red
                                  : action.highlighted
                                  ? c.onText
                                  : c.text,
                            ),
                            const SizedBox(height: 3),
                            Text(
                              action.label,
                              textAlign: TextAlign.center,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: UiType.small,
                                fontWeight: FontWeight.w500,
                                color: action.onPressed == null
                                    ? c.faint
                                    : action.destructive
                                    ? c.red
                                    : action.highlighted
                                    ? c.onText
                                    : c.text,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
