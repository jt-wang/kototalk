import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'tokens.dart';

/// Status and navigation bar style for a page of this brightness. Wrap the
/// app in `AnnotatedRegion<SystemUiOverlayStyle>(value: uiOverlayStyle(...))`
/// from `MaterialApp.builder`, using `Theme.of(context).brightness`.
SystemUiOverlayStyle uiOverlayStyle(Brightness brightness) {
  final c = brightness == Brightness.dark ? UiColors.dark : UiColors.light;
  final icons = brightness == Brightness.dark ? Brightness.light : Brightness.dark;
  return SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: icons,
    statusBarBrightness: brightness,
    systemNavigationBarColor: c.background,
    systemNavigationBarIconBrightness: icons,
  );
}

/// The Material theme for one brightness, built from [UiColors]. Use
/// `theme: uiTheme(Brightness.light), darkTheme: uiTheme(Brightness.dark)`.
ThemeData uiTheme(Brightness brightness) {
  final c = brightness == Brightness.dark ? UiColors.dark : UiColors.light;
  final base = ThemeData(
    useMaterial3: true,
    brightness: brightness,
    scaffoldBackgroundColor: c.background,
    splashFactory: InkRipple.splashFactory,
    colorScheme: ColorScheme(
      brightness: brightness,
      surface: c.background,
      onSurface: c.text,
      surfaceContainerLowest: c.background,
      surfaceContainerLow: c.group,
      surfaceContainer: c.group,
      surfaceContainerHigh: c.group,
      surfaceContainerHighest: c.group,
      primary: c.text,
      onPrimary: c.onText,
      secondary: c.muted,
      onSecondary: c.onText,
      secondaryContainer: c.group,
      onSecondaryContainer: c.text,
      error: c.red,
      onError: c.onText,
      onSurfaceVariant: c.muted,
      outline: c.line,
      outlineVariant: c.line,
    ),
  );
  final controlShape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(UiRadius.control));
  const buttonText = TextStyle(fontSize: UiType.body, fontWeight: FontWeight.w500);
  TextStyle t(double size, Color color, [FontWeight weight = FontWeight.w400, double? height]) =>
      TextStyle(fontSize: size, fontWeight: weight, color: color, height: height);

  return base.copyWith(
    extensions: [c],
    appBarTheme: AppBarTheme(
      systemOverlayStyle: uiOverlayStyle(brightness),
      backgroundColor: c.background,
      foregroundColor: c.text,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: t(UiType.item, c.text, FontWeight.w600),
      iconTheme: IconThemeData(color: c.text),
    ),
    textTheme: base.textTheme.merge(TextTheme(
      displayLarge: t(UiType.title, c.text, FontWeight.w600, 1.25),
      displayMedium: t(UiType.title, c.text, FontWeight.w600, 1.25),
      displaySmall: t(UiType.title, c.text, FontWeight.w600, 1.25),
      headlineLarge: t(UiType.title, c.text, FontWeight.w600, 1.25),
      headlineMedium: t(UiType.title, c.text, FontWeight.w600, 1.25),
      headlineSmall: t(UiType.title, c.text, FontWeight.w600, 1.25),
      titleLarge: t(UiType.title, c.text, FontWeight.w600),
      titleMedium: t(UiType.item, c.text, FontWeight.w600),
      titleSmall: t(UiType.body, c.text, FontWeight.w600),
      bodyLarge: t(UiType.item, c.text, FontWeight.w400, 1.5),
      bodyMedium: t(UiType.body, c.muted, FontWeight.w400, 1.45),
      bodySmall: t(UiType.small, c.muted, FontWeight.w400, 1.5),
      labelLarge: t(UiType.body, c.text, FontWeight.w500),
      labelMedium: t(UiType.small, c.muted, FontWeight.w500),
      labelSmall: t(UiType.small, c.muted, FontWeight.w500),
    )),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: c.background,
      surfaceTintColor: Colors.transparent,
      indicatorColor: c.group,
      labelTextStyle: WidgetStateProperty.resolveWith((s) => t(
        UiType.small,
        s.contains(WidgetState.selected) ? c.text : c.muted,
        s.contains(WidgetState.selected) ? FontWeight.w600 : FontWeight.w500,
      )),
      iconTheme: WidgetStateProperty.resolveWith((s) => IconThemeData(
        color: s.contains(WidgetState.selected) ? c.text : c.muted,
      )),
    ),
    bottomNavigationBarTheme: BottomNavigationBarThemeData(
      backgroundColor: c.background,
      selectedItemColor: c.text,
      unselectedItemColor: c.muted,
      selectedLabelStyle: t(UiType.small, c.text, FontWeight.w600),
      unselectedLabelStyle: t(UiType.small, c.muted, FontWeight.w500),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        textStyle: const WidgetStatePropertyAll(buttonText),
        backgroundColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? c.group : Colors.transparent,
        ),
        foregroundColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? c.text : c.muted,
        ),
        side: WidgetStatePropertyAll(BorderSide(color: c.line, width: uiHairline)),
        shape: WidgetStatePropertyAll(controlShape),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(
      shape: controlShape,
      minimumSize: const Size(64, 40),
      textStyle: buttonText,
      elevation: 0,
      backgroundColor: c.text,
      foregroundColor: c.onText,
      disabledBackgroundColor: c.surfaceSubtle,
      disabledForegroundColor: c.faint,
    )),
    outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(
      shape: controlShape,
      minimumSize: const Size(64, 40),
      textStyle: buttonText,
      foregroundColor: c.text,
      backgroundColor: c.group,
      side: BorderSide(color: c.line, width: uiHairline),
    )),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(
      shape: controlShape,
      textStyle: buttonText,
      foregroundColor: c.text,
    )),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: c.background,
      hintStyle: t(UiType.body, c.faint),
      labelStyle: t(UiType.body, c.muted),
      floatingLabelStyle: t(UiType.body, c.muted),
      helperStyle: t(UiType.small, c.muted),
      errorStyle: t(UiType.small, c.red),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(UiRadius.control),
        borderSide: BorderSide(color: c.line, width: uiHairline),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(UiRadius.control),
        borderSide: BorderSide(color: c.line, width: uiHairline),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(UiRadius.control),
        borderSide: BorderSide(color: c.text, width: 1.25),
      ),
    ),
    switchTheme: SwitchThemeData(
      trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      thumbColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected)
          ? c.onAccent
          : brightness == Brightness.dark ? c.muted : Colors.white),
      trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? c.accent : c.line),
    ),
    checkboxTheme: CheckboxThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      side: BorderSide(color: c.faint, width: 1.25),
      fillColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? c.accent : Colors.transparent),
      checkColor: WidgetStatePropertyAll(c.onAccent),
    ),
    sliderTheme: SliderThemeData(
      activeTrackColor: c.accent,
      inactiveTrackColor: c.line,
      thumbColor: c.accent,
      overlayColor: c.accent.withValues(alpha: 0.12),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: c.accent, linearTrackColor: c.line),
    dividerTheme: DividerThemeData(color: c.line, thickness: uiHairline, space: uiHairline),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: c.raised,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
      dragHandleColor: c.line,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(UiRadius.sheet))),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: c.raised,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(UiRadius.card),
        side: BorderSide(color: c.line, width: uiHairline),
      ),
      titleTextStyle: t(UiType.item, c.text, FontWeight.w600),
      contentTextStyle: t(UiType.body, c.muted, FontWeight.w400, 1.45),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: c.text,
      contentTextStyle: t(UiType.body, c.onText),
      actionTextColor: c.onText,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(UiRadius.group)),
      behavior: SnackBarBehavior.floating,
      elevation: 0,
    ),
    // A menu has no scrim behind it, so it takes the gray group surface to
    // stand off the page in both modes, without a shadow.
    popupMenuTheme: PopupMenuThemeData(
      color: c.group,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      textStyle: t(UiType.body, c.text),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(UiRadius.group)),
    ),
    dropdownMenuTheme: DropdownMenuThemeData(
      menuStyle: MenuStyle(backgroundColor: WidgetStatePropertyAll(c.group), elevation: const WidgetStatePropertyAll(0)),
    ),
  );
}
