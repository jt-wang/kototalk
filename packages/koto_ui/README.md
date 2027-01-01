# koto_ui

One design system for KotoTalk, 实时字幕, KotoTalk and 通话翻译. It follows shadcn/ui's restraint: neutral grays, flat surfaces, small radii, one accent (the text colour). It has no third-party dependencies.

## Add it

```yaml
dependencies:
  koto_ui:
    path: ../packages/koto_ui
```

Then run `flutter pub get --offline` and `import 'package:koto_ui/koto_ui.dart';`.

```dart
MaterialApp(
  theme: uiTheme(Brightness.light),
  darkTheme: uiTheme(Brightness.dark),
  themeMode: settings.themeMode, // ThemeMode.system by default
  builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
    value: uiOverlayStyle(Theme.of(context).brightness),
    child: child!,
  ),
  ...
)
```

## Dark mode

Every app supports light and dark. It follows the system by default, and settings has a 外观 row (`Cell` + `pickOption`) with 跟随系统, 浅色 and 深色. Store the choice as one `ThemeMode` in the app's own settings and pass it to `themeMode`. Nothing else is needed, as long as every colour comes from the theme:

- Read colours with `context.colors` (`UiColors.of(context)`) inside `build`. A colour in a `const` widget, a top-level `final` or a `static` field can't follow the theme; make it a function of `context` instead.
- Text on a `text`-coloured surface (primary buttons, the play button, snack bars) is `onText`, never `Colors.white`.
- Sheets and dialogs use `raised`; menus, which have no scrim, use `group`. `uiTheme` sets both already, with no shadow.
- A text field in a dialog is a plain `TextField`: the theme fills it with `group` at `UiRadius.control`. Don't wrap a `FieldCell` in a `Group` there: a `Group` fits its rows anywhere, but its 12 radius isn't concentric with the dialog's 16 and padding.
- Painters and charts get their colours passed in from `build` and compare them in `shouldRepaint`.
- The caption bar (`UiCaption`) stays dark in both modes, because it floats over other apps.

Shoot each key page once in light and once in dark.

## Rules

- **Colours.** Read them from `context.colors` (`background`, `raised`, `group`, `line`, `text`, `muted`, `faint`, `onText`, `red`, `green`). `muted`, `red` and `green` reach 4.5:1 on every surface in both modes; `faint` is for hints and disabled text only. Don't write a hex code in an app. Red is only for recording, destructive actions and errors; green is only for a live connection or a success. Never use blue, purple, orange, warm grays or gradients.
- **Type.** Use four sizes: `UiType.title` (22) for page titles, `item` (16) for row titles and reading text, `body` (14) for body, values and buttons, and `small` (12) for labels. Nothing is smaller than 12. Use no serif or monospace fonts, no letter-spaced capitals and no italics.
- **Surfaces.** Use the gray `group` without a border or shadow. Lines are `uiHairline` (0.5). Radii: `UiRadius.control` (10) for buttons and fields, `group` (12) for groups and cards, `sheet` (16) for sheets and dialogs. A control inside a padded surface takes the surface radius minus the padding.
- **Copy.** Say what happened and the one next step. Don't use emoji, breadcrumbs, eyebrows, or `·` as a separator.

## Widgets

| Widget | Use it for |
|---|---|
| `GroupLabel`, `Group`, `Cell` | Every list of settings or items. `Cell` takes a `value`, `detail`, red `warning`, `switchValue`, `trailing`, `chevron`, `destructive`, `muted` and `enabled`. A disabled cell is gray, ignores taps and hides its chevron. |
| `FieldCell` | A text field as one row of a `Group`. Use `secret: true` for keys. |
| `GroupFooter` | A short explanation, or a red error (`error: true`), under a group. |
| `pickOption` + `Choice` | Any choice among options: a sheet of rows with the selected one checked. It searches lists longer than 12. Use it instead of dropdowns and segmented buttons. A disabled `Choice` shows why in its `detail`. |
| `Button` | A 44-high button: `primary` (filled) or secondary (gray). `destructive` makes it red. |
| `Link` | A text button inside groups, notes and dialogs. |
| `Note` | One status line with at most one action, `NoteTone.error` / `success`, and `busy` for a spinner. Use it for 正在连接, failures with their fix, and so on. |
| `EmptyState` | What will appear here, and the one action that gets there. |
| `confirmAction` | A yes or no dialog before an action; true only when the action is tapped. |
| `UiCaption` | The floating caption bar's colours. CaptionOverlay.kt draws the bar natively with the same values; use these in any Flutter preview of the bar. |

Check your screens against `test/koto_ui_test.dart` for the expected behaviour. Each app keeps its own screenshot tour with invented data, and takes light-mode shots on Android and iOS with the keyboard open where there is a field.
