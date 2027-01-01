import 'package:flutter/material.dart';

/// Voxt 10-step monochrome Paper & Ink design tokens adapted for Android M3.
/// Light: `#F7F7F7` paper canvas, `#FFFFFF` elevated white cards, `#EBEBEB`
/// hairline strokes, `#111111` ink primary actions.
/// Dark: `#151515` obsidian canvas, `#1C1C1C` elevated cards, `#2B2B2B`
/// hairline strokes, `#F2F2F2` ink primary actions.
@immutable
class UiColors extends ThemeExtension<UiColors> {
  const UiColors({
    required this.background,
    required this.raised,
    required this.group,
    required this.surfaceSubtle,
    required this.line,
    required this.text,
    required this.muted,
    required this.faint,
    required this.onText,
    required this.accent,
    required this.accentSoft,
    required this.onAccent,
    required this.red,
    required this.green,
    required this.blue,
    required this.amber,
  });

  /// Page canvas (`#FFFFFF` light / `#09090B` zinc-950 dark).
  final Color background;

  /// Floating popovers, sheets, command docks.
  final Color raised;

  /// Primary bordered card surface (`#FFFFFF` light / `#0E0E11` dark).
  final Color group;

  /// Muted inset surface (`#F4F4F5` zinc-100 light / `#18181B` zinc-900 dark).
  final Color surfaceSubtle;

  /// Crisp 1px border (`#E4E4E7` zinc-200 light / `#27272A` zinc-800 dark).
  final Color line;

  /// Primary ink (`#09090B` / `#FAFAFA`), muted (`zinc-500` / `zinc-400`), faint.
  final Color text, muted, faint;

  /// Inverse ink on primary dark/light filled surfaces.
  final Color onText;

  /// In shadcn/ui, primary accent IS pure monochrome inverse (`zinc-950` light,
  /// `zinc-50` dark) — never a loud Material primary colour.
  final Color accent;
  final Color accentSoft;
  final Color onAccent;

  /// Restrained semantic signals only.
  final Color red, green, blue, amber;

  /// Voxt 10-step monochrome light palette (`VoxtColor.swift` parity).
  static const light = UiColors(
    background: Color(0xFFF7F7F7),
    raised: Color(0xFFFFFFFF),
    group: Color(0xFFFFFFFF),
    surfaceSubtle: Color(0xFFF2F2F2),
    line: Color(0xFFEBEBEB),
    text: Color(0xFF111111),
    muted: Color(0xFF6E6E6E),
    faint: Color(0xFFA3A3A3),
    onText: Color(0xFFFFFFFF),
    accent: Color(0xFF111111),
    accentSoft: Color(0xFFF2F2F2),
    onAccent: Color(0xFFFFFFFF),
    red: Color(0xFFB91C1C),
    green: Color(0xFF16A34A),
    blue: Color(0xFF2B5BF6),
    amber: Color(0xFFD97706),
  );

  /// Voxt 10-step monochrome dark palette (`VoxtColor.swift` parity).
  static const dark = UiColors(
    background: Color(0xFF151515),
    raised: Color(0xFF1C1C1C),
    group: Color(0xFF1C1C1C),
    surfaceSubtle: Color(0xFF232323),
    line: Color(0xFF2B2B2B),
    text: Color(0xFFF2F2F2),
    muted: Color(0xFFA3A3A3),
    faint: Color(0xFF6B6B6B),
    onText: Color(0xFF151515),
    accent: Color(0xFFF2F2F2),
    accentSoft: Color(0xFF232323),
    onAccent: Color(0xFF151515),
    red: Color(0xFFF87171),
    green: Color(0xFF22C55E),
    blue: Color(0xFF819FFF),
    amber: Color(0xFFF59E0B),
  );

  static UiColors of(BuildContext context) =>
      Theme.of(context).extension<UiColors>() ??
      (Theme.of(context).brightness == Brightness.dark ? dark : light);

  @override
  UiColors copyWith({
    Color? background,
    Color? raised,
    Color? group,
    Color? surfaceSubtle,
    Color? line,
    Color? text,
    Color? muted,
    Color? faint,
    Color? onText,
    Color? accent,
    Color? accentSoft,
    Color? onAccent,
    Color? red,
    Color? green,
    Color? blue,
    Color? amber,
  }) => UiColors(
    background: background ?? this.background,
    raised: raised ?? this.raised,
    group: group ?? this.group,
    surfaceSubtle: surfaceSubtle ?? this.surfaceSubtle,
    line: line ?? this.line,
    text: text ?? this.text,
    muted: muted ?? this.muted,
    faint: faint ?? this.faint,
    onText: onText ?? this.onText,
    accent: accent ?? this.accent,
    accentSoft: accentSoft ?? this.accentSoft,
    onAccent: onAccent ?? this.onAccent,
    red: red ?? this.red,
    green: green ?? this.green,
    blue: blue ?? this.blue,
    amber: amber ?? this.amber,
  );

  @override
  UiColors lerp(UiColors? other, double t) {
    if (other == null) return this;
    Color l(Color a, Color b) => Color.lerp(a, b, t)!;
    return UiColors(
      background: l(background, other.background),
      raised: l(raised, other.raised),
      group: l(group, other.group),
      surfaceSubtle: l(surfaceSubtle, other.surfaceSubtle),
      line: l(line, other.line),
      text: l(text, other.text),
      muted: l(muted, other.muted),
      faint: l(faint, other.faint),
      onText: l(onText, other.onText),
      accent: l(accent, other.accent),
      accentSoft: l(accentSoft, other.accentSoft),
      onAccent: l(onAccent, other.onAccent),
      red: l(red, other.red),
      green: l(green, other.green),
      blue: l(blue, other.blue),
      amber: l(amber, other.amber),
    );
  }
}

extension UiContext on BuildContext {
  UiColors get colors => UiColors.of(this);
}

/// The four type sizes. Nothing is smaller than 12.
abstract final class UiType {
  static const title = 22.0;
  static const item = 16.0;
  static const body = 14.0;
  static const small = 12.0;
  static const values = <double>[small, body, item, title];
}

/// Voxt Mobile corner radii (`18pt` continuous cards + capsule primary buttons).
abstract final class UiRadius {
  static const control = 12.0;
  static const group = 16.0;
  static const card = 18.0;
  static const sheet = 22.0;
  static const pill = 999.0;
}

/// Spacing steps.
abstract final class UiSpace {
  static const xs = 4.0, s = 8.0, m = 12.0, l = 16.0, xl = 24.0;
  static const page = 16.0;
}

/// Crisp retina hairline border width (matches Voxt `0.5pt` card stroke).
const uiHairline = 0.5;
