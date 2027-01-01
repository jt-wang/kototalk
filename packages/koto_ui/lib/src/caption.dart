import 'package:flutter/painting.dart';

/// The floating caption bar's look, the same in light and dark mode because
/// it sits over another app. CaptionOverlay.kt in koto_caption_bar draws
/// the bar natively with these values; a Flutter preview of the bar (in
/// settings, say) uses them so the two match.
abstract final class UiCaption {
  /// Bar background at full opacity; the user's opacity setting scales it.
  static const bar = Color(0xFF141414);
  /// The main line (the translation, or the only line).
  static const main = Color(0xFFFFFFFF);
  /// The original line above it, and a main line that may still change.
  static const secondary = Color(0xAAFFFFFF);
  /// Status text such as 正在连接.
  static const status = Color(0xC8FFFFFF);
  /// The 没翻出来 mark under a line that has no translation.
  static const missed = Color(0x8CFFFFFF);
  static const radius = 16.0;
}
