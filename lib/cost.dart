import 'dart:math';

/// List prices in US dollars per million tokens, checked 2026-12-10.
///
/// Soniox: https://soniox.com/pricing. A real-time stream is billed for its
/// whole duration, silence included
/// (https://docs.soniox.com/stt/rt/connection-keepalive).
class SonioxPrices {
  static const sttAudioIn = 2.00, sttTextOut = 4.00;
  static const ttsTextIn = 4.00, ttsAudioOut = 21.50;

  /// Soniox Omnio real-time interaction model: $0.04 per connected minute
  /// (https://soniox.com/blog/introducing-soniox-omnio).
  static const omnioPerMin = 0.04;

  /// Usage reference on the pricing page: 1 hour of audio is about 30,000
  /// audio tokens, 1 character of text about 0.3 tokens.
  static const audioTokensPerHour = 30000, tokensPerChar = 0.3;
}

/// A chat model's prices; null for a model we have no price for.
typedef LlmPrice = ({double input, double output, String source});

/// Prices of the agent's preset models (per million tokens, standard tier,
/// the higher peak price where a provider has two).
const llmPrices = <String, LlmPrice>{
  'gpt-5.4-mini': (
    input: 0.75,
    output: 4.50,
    source: 'developers.openai.com/api/docs/pricing',
  ),
  'gpt-4.1-mini': (
    input: 0.40,
    output: 1.60,
    source: 'developers.openai.com/api/docs/pricing',
  ),
  'deepseek-chat': (
    input: 0.27,
    output: 1.10,
    source: 'api-docs.deepseek.com/quick_start/pricing',
  ),
  'deepseek-flash': (
    input: 0.30,
    output: 1.20,
    source: 'api-docs.deepseek.com/quick_start/pricing',
  ),
  'qwen-plus': (
    input: 0.40,
    output: 1.20,
    source: 'alibabacloud.com/help/en/model-studio/model-pricing',
  ),
  'doubao-1-5-pro-32k-250115': (
    input: 0.11,
    output: 0.28,
    source: 'volcengine.com/docs/82379/1099320',
  ),
  'glm-4-plus': (
    input: 0.70,
    output: 0.70,
    source: 'open.bigmodel.cn/pricing',
  ),
  'moonshot-v1-32k': (
    input: 0.33,
    output: 0.33,
    source: 'platform.moonshot.cn/docs/pricing/chat',
  ),
  'MiniMax-Text-01': (
    input: 0.14,
    output: 1.10,
    source: 'platform.minimaxi.com/document/Price',
  ),
  'Qwen/Qwen2.5-72B-Instruct': (
    input: 0.57,
    output: 0.57,
    source: 'siliconflow.cn/pricing',
  ),
  'step-3.5-flash': (
    input: 0.14,
    output: 0.28,
    source: 'platform.stepfun.com/docs/pricing',
  ),
  'mimo-v2.5-pro': (
    input: 0.20,
    output: 0.80,
    source: 'platform.xiaomimimo.com/docs/pricing',
  ),
  'hunyuan-turbos-latest': (
    input: 0.11,
    output: 0.28,
    source: 'cloud.tencent.com/document/product/1729/97731',
  ),
  'claude-haiku-5-5': (
    input: 1.00,
    output: 5.00,
    source: 'anthropic.com/pricing',
  ),
  'gemini-2.5-flash': (
    input: 0.30,
    output: 2.50,
    source: 'ai.google.dev/gemini-api/docs/pricing',
  ),
  'openai/gpt-4.1-mini': (
    input: 0.40,
    output: 1.60,
    source: 'openrouter.ai/openai/gpt-4.1-mini',
  ),
  'grok-4-1-fast-non-reasoning': (
    input: 0.20,
    output: 0.50,
    source: 'docs.x.ai/docs/models',
  ),
  'llama-3.3-70b-versatile': (
    input: 0.59,
    output: 0.79,
    source: 'groq.com/pricing',
  ),
  'mistral-small-latest': (
    input: 0.10,
    output: 0.30,
    source: 'mistral.ai/pricing',
  ),
  'accounts/fireworks/models/deepseek-v3p1': (
    input: 0.56,
    output: 1.68,
    source: 'fireworks.ai/pricing',
  ),
  'meta-llama/Llama-3.3-70B-Instruct-Turbo': (
    input: 0.88,
    output: 0.88,
    source: 'together.ai/pricing',
  ),
};

/// The price of [model], null when we have none.
LlmPrice? llmPriceOf(String model) => llmPrices[model];

/// What one call has used so far. Every field only grows; [usd] prices it.
class CostMeter {
  CostMeter();

  /// Milliseconds a Soniox stream was open, per direction.
  int farStreamMs = 0, meStreamMs = 0;

  /// Milliseconds a Soniox Omnio real-time interaction session was connected.
  int omnioMs = 0;

  /// Characters Soniox returned (transcript and translation), per direction.
  int farChars = 0, meChars = 0;

  /// Characters sent to TTS and milliseconds of audio it generated, for
  /// speaking into the meeting and for reading the other side to the user.
  int ttsChars = 0, ttsMs = 0, readChars = 0, readMs = 0;

  /// Tokens the agent's model reported, and what they cost where its price
  /// is known.
  int llmIn = 0, llmOut = 0;
  double llmUsd = 0;
  bool llmUnpriced = false;

  void addLlm(String model, int input, int output) {
    llmIn += input;
    llmOut += output;
    final p = llmPriceOf(model);
    if (p == null) {
      if (input + output > 0) llmUnpriced = true;
      return;
    }
    llmUsd += (input * p.input + output * p.output) / 1e6;
  }

  static double _streamUsd(int ms, int chars) =>
      (ms /
              3600000 *
              SonioxPrices.audioTokensPerHour *
              SonioxPrices.sttAudioIn +
          chars * SonioxPrices.tokensPerChar * SonioxPrices.sttTextOut) /
      1e6;

  static double _ttsUsd(int chars, int ms) =>
      (chars * SonioxPrices.tokensPerChar * SonioxPrices.ttsTextIn +
          ms /
              3600000 *
              SonioxPrices.audioTokensPerHour *
              SonioxPrices.ttsAudioOut) /
      1e6;

  /// Other side → captions.
  double get farUsd => _streamUsd(farStreamMs, farChars);

  /// You → their language: recognition and translation, then speech.
  double get meUsd =>
      _streamUsd(meStreamMs, meChars) + _ttsUsd(ttsChars, ttsMs);

  /// Reading the other side to you.
  double get readUsd => _ttsUsd(readChars, readMs);

  /// Soniox Omnio full-duplex interaction ($0.04 / connected minute).
  double get omnioUsd => (omnioMs / 60000.0) * SonioxPrices.omnioPerMin;

  double get usd => farUsd + meUsd + readUsd + llmUsd + omnioUsd;

  Map<String, Object> toJson() => {
    'farStreamMs': farStreamMs,
    'meStreamMs': meStreamMs,
    'omnioMs': omnioMs,
    'farChars': farChars,
    'meChars': meChars,
    'ttsChars': ttsChars,
    'ttsMs': ttsMs,
    'readChars': readChars,
    'readMs': readMs,
    'llmIn': llmIn,
    'llmOut': llmOut,
    'llmUsd': llmUsd,
    'llmUnpriced': llmUnpriced,
  };

  factory CostMeter.fromJson(Map<String, Object?> j) {
    int i(String k) => (j[k] as num?)?.toInt() ?? 0;
    return CostMeter()
      ..farStreamMs = i('farStreamMs')
      ..meStreamMs = i('meStreamMs')
      ..omnioMs = i('omnioMs')
      ..farChars = i('farChars')
      ..meChars = i('meChars')
      ..ttsChars = i('ttsChars')
      ..ttsMs = i('ttsMs')
      ..readChars = i('readChars')
      ..readMs = i('readMs')
      ..llmIn = i('llmIn')
      ..llmOut = i('llmOut')
      ..llmUsd = (j['llmUsd'] as num?)?.toDouble() ?? 0
      ..llmUnpriced = j['llmUnpriced'] == true;
  }

  void add(CostMeter o) {
    farStreamMs += o.farStreamMs;
    meStreamMs += o.meStreamMs;
    omnioMs += o.omnioMs;
    farChars += o.farChars;
    meChars += o.meChars;
    ttsChars += o.ttsChars;
    ttsMs += o.ttsMs;
    readChars += o.readChars;
    readMs += o.readMs;
    llmIn += o.llmIn;
    llmOut += o.llmOut;
    llmUsd += o.llmUsd;
    llmUnpriced = llmUnpriced || o.llmUnpriced;
  }
}

/// "$0.12", "<$0.01" for anything that rounds to zero but is not.
String formatUsd(double usd) {
  if (usd <= 0) return r'$0.00';
  if (usd < 0.005) return r'<$0.01';
  final cents = (usd * 100).round();
  return '\$${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')}';
}

/// "12 分钟", or "40 秒" under a minute.
String durationText(int ms) => ms < 60000
    ? '${max(0, (ms / 1000).round())} 秒'
    : '${(ms / 60000).round()} 分钟';
