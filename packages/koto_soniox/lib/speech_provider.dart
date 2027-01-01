enum SttProvider {
  apple('手机本地识别（Apple）'),
  mlkit('手机本地识别（Google）'),
  soniox('Soniox'),
  moss('MOSS Pro'),
  volcengine('火山引擎'),
  dashscope('阿里云百炼'),
  openai('OpenAI 兼容');

  const SttProvider(this.label);
  final String label;

  static SttProvider? parse(Object? value) {
    for (final provider in values) {
      if (provider.name == value) return provider;
    }
    return null;
  }
}

SttProvider initialSpeechProvider({
  required SttProvider? saved,
  required bool appleSupported,
  required bool sonioxConfigured,
  bool android = false,
}) {
  if (saved != null && !(android && saved == SttProvider.apple)) return saved;
  if (sonioxConfigured) return SttProvider.soniox;
  if (android) return SttProvider.mlkit;
  return appleSupported ? SttProvider.apple : SttProvider.soniox;
}
