import 'package:koto_soniox/soniox_languages.dart';

/// Auto-detect the counterpart's spoken language using Soniox online LID.
const autoLanguage = 'auto';

/// Explicit languages offered for a call, in the user's words. Soniox
/// translates between any two of its languages; these are the ones a user here
/// picks from first.
const callLanguages = {
  'ja': '日语',
  'zh': '中文',
  'en': '英语',
  'ko': '韩语',
  'fr': '法语',
  'de': '德语',
  'es': '西班牙语',
};

/// Counterpart language choices when using online Soniox (starts with auto).
const theirCallLanguages = {
  autoLanguage: '自动识别',
  ...callLanguages,
};

/// The language's name for the user ([theirCallLanguages]) or, failing that,
/// Soniox's name for it.
String languageName(String code) =>
    theirCallLanguages[code] ??
    sonioxLanguages.where((l) => l.code == code).firstOrNull?.name ??
    code;
