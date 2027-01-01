import 'package:flutter/material.dart';

import 'groups.dart';
import 'tokens.dart';

/// One choice in [pickOption]. A disabled choice shows [detail] as the
/// reason it cannot be picked.
class Choice<T> {
  const Choice(this.value, this.label, {this.detail, this.enabled = true});
  final T value;
  final String label;
  final String? detail;
  final bool enabled;
}

/// A bottom sheet listing [choices] as rows, the [selected] one checked.
/// Returns the picked value, or null when dismissed. Long lists get a search
/// field that matches labels and values.
Future<T?> pickOption<T>(
  BuildContext context, {
  required String title,
  required List<Choice<T>> choices,
  T? selected,
}) => showModalBottomSheet<T>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  builder: (_) => _ChoiceSheet<T>(title: title, choices: choices, selected: selected),
);

class _ChoiceSheet<T> extends StatefulWidget {
  const _ChoiceSheet({required this.title, required this.choices, required this.selected});
  final String title;
  final List<Choice<T>> choices;
  final T? selected;

  @override
  State<_ChoiceSheet<T>> createState() => _ChoiceSheetState<T>();
}

class _ChoiceSheetState<T> extends State<_ChoiceSheet<T>> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final searchable = widget.choices.length > 12;
    final q = _query.trim().toLowerCase();
    final shown = [
      for (final choice in widget.choices)
        if (q.isEmpty || choice.label.toLowerCase().contains(q) || '${choice.value}'.toLowerCase().contains(q)) choice,
    ];
    final list = ListView(
      shrinkWrap: !searchable,
      padding: const EdgeInsets.fromLTRB(UiSpace.l, 0, UiSpace.l, UiSpace.xl),
      children: [
        if (shown.isEmpty)
          Padding(
            padding: const EdgeInsets.all(UiSpace.l),
            child: Text(
              '没有匹配的选项',
              style: TextStyle(fontSize: UiType.body, color: c.muted),
            ),
          )
        else
          Group(
            children: [
              for (final choice in shown)
                Cell(
                  key: ValueKey('choice-${choice.value}'),
                  title: choice.label,
                  detail: choice.detail,
                  enabled: choice.enabled,
                  trailing: choice.value == widget.selected ? Icon(Icons.check_rounded, size: 20, color: c.text) : null,
                  onTap: () => Navigator.pop(context, choice.value),
                ),
            ],
          ),
      ],
    );
    // The sheet sits above the keyboard, so search results stay visible.
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: SizedBox(
        height: searchable ? (MediaQuery.sizeOf(context).height - keyboard) * 0.8 : null,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(UiSpace.page, 0, UiSpace.page, UiSpace.m),
              child: Text(
                widget.title,
                style: TextStyle(fontSize: UiType.item, fontWeight: FontWeight.w600, color: c.text),
              ),
            ),
            if (searchable)
              Padding(
                padding: const EdgeInsets.fromLTRB(UiSpace.l, 0, UiSpace.l, UiSpace.m),
                child: TextField(
                  key: const ValueKey('choice-search'),
                  decoration: const InputDecoration(hintText: '搜索', prefixIcon: Icon(Icons.search_rounded, size: 20)),
                  onChanged: (v) => setState(() => _query = v),
                ),
              ),
            if (searchable) Expanded(child: list) else Flexible(child: list),
          ],
        ),
      ),
    );
  }
}

/// A text field as one row of a [Group]: the label above the input, no fill
/// or border of its own since the group is the surface.
class FieldCell extends StatelessWidget {
  const FieldCell({
    super.key,
    required this.label,
    this.controller,
    this.initialValue,
    this.hint,
    this.secret = false,
    this.enabled = true,
    this.maxLines = 1,
    this.trailing,
    this.onChanged,
    this.onSubmitted,
  });

  final String label;
  final TextEditingController? controller;
  final String? initialValue, hint;
  final bool secret, enabled;
  final int maxLines;
  final Widget? trailing;
  final ValueChanged<String>? onChanged, onSubmitted;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(UiSpace.l, 10, UiSpace.s, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(fontSize: UiType.small, color: c.muted),
          ),
          Row(
            children: [
              Expanded(
                child: TextFormField(
                  controller: controller,
                  initialValue: controller == null ? initialValue : null,
                  enabled: enabled,
                  obscureText: secret,
                  autocorrect: !secret,
                  enableSuggestions: !secret,
                  minLines: 1,
                  maxLines: secret ? 1 : maxLines,
                  style: TextStyle(fontSize: UiType.item, color: enabled ? c.text : c.faint),
                  decoration: InputDecoration(
                    hintText: hint,
                    filled: false,
                    isDense: true,
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                  onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
                  onChanged: onChanged,
                  onFieldSubmitted: onSubmitted,
                ),
              ),
              ?trailing,
            ],
          ),
        ],
      ),
    );
  }
}

/// A short explanation under a [Group], lined up with its rows' text.
class GroupFooter extends StatelessWidget {
  const GroupFooter(this.text, {super.key, this.error = false});
  final String text;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(UiSpace.l, UiSpace.s, UiSpace.l, 0),
      child: Text(
        text,
        style: TextStyle(fontSize: UiType.small, color: error ? c.red : c.muted, height: 1.5),
      ),
    );
  }
}
