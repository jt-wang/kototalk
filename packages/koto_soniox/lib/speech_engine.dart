import 'dart:async';

import 'speech_provider.dart';
import 'stt_types.dart';

/// What a speech service can do. Every provider declares its own set; the
/// controller and settings UI branch on capabilities, not on provider names.
enum SttCapability {
  /// Transcribe a finished recording file.
  file,

  /// Transcribe live 16 kHz mono PCM16 while recording.
  stream,
}

enum SttStreamInput { pcm16k, oggOpus }

/// One user-editable setting of a speech service.
class SttConfigField {
  const SttConfigField({
    required this.id,
    required this.label,
    this.secret = false,
    this.required = true,
    this.defaultValue,
    this.hint,
    this.options = const [],
  });

  /// Stable key in the stored config map, e.g. `apiKey`, `baseUrl`, `model`.
  final String id;
  final String label;

  /// Shown obscured; never logged or included in error messages.
  final bool secret;
  final bool required;
  final String? defaultValue;
  final String? hint;

  /// Non-empty for a fixed choice (value, label).
  final List<SttConfigOption> options;
}

class SttConfigOption {
  const SttConfigOption(this.value, this.label);
  final String value;
  final String label;
}

/// A language a service accepts. [code] is the app-wide code used by
/// `transcriptLanguage` ('auto', 'zh', 'en', ...); services map it to their
/// own form (for example `cmn-Hans-CN` or `zh-CN`).
class SttLanguageOption {
  const SttLanguageOption(this.code, this.label);
  final String code;
  final String label;
}

/// Everything one transcription call needs. Config is captured when the job
/// starts so editing settings cannot change the account of a running job.
class SttRequest {
  const SttRequest({
    required this.config,
    required this.language,
    required this.isCurrent,
    this.mode = SttDisplayMode.transcription,
    this.targetLanguage = 'zh',
    this.ownerLanguage = 'zh',
    this.guestLanguage = 'en',
    this.onProgress,
  });

  /// Values keyed by [SttConfigField.id]; secrets included.
  final Map<String, String> config;

  /// App-wide language code ('auto' when the service may detect it).
  final String language;
  final SttDisplayMode mode;
  final String targetLanguage, ownerLanguage, guestLanguage;

  /// False once the job is cancelled or upload consent is revoked. Cloud
  /// services must check it before and during every upload.
  final bool Function() isCurrent;
  final SttFileProgressCallback? onProgress;
}

/// Failure with a user-facing Chinese [message]. Never carries response bodies
/// or credentials.
class SttServiceException implements Exception {
  const SttServiceException(
    this.code, {
    required this.provider,
    this.statusCode,
    this.detail,
  });

  /// One of: missing, credentials, permission, model, balance, too_large,
  /// audio, rate_limit, network, server, response, empty, consent, cancelled,
  /// unsupported, language, needs_download, downloading, busy, insecure, and
  /// for on-device services quota, background, storage, system_update,
  /// service_not_ready.
  final String code;
  final SttProvider provider;
  final int? statusCode;

  /// Optional short provider error code (for example `45000151`). Must not
  /// contain secrets.
  final String? detail;

  bool get retryable =>
      code == 'network' || code == 'rate_limit' || code == 'server';

  String get message {
    final name = provider.label;
    final text = switch (code) {
      'missing' => '请先在设置中填写 $name 的连接信息',
      'credentials' when provider == SttProvider.openai =>
        '$name 拒绝了 API Key，请核对 API Key 和 Base URL',
      'credentials' => '$name 拒绝了 API Key，请核对 API Key',
      'permission' => '$name 账号未开通所需的服务，请在控制台开通后重试',
      'model' => '$name 找不到所填模型，请在设置中检查模型名',
      'balance' => '$name 余额不足，请充值后重试',
      'too_large' => '录音超过 $name 的文件大小或时长上限',
      'audio' => '无法读取录音，请重新下载',
      'rate_limit' when provider == SttProvider.mlkit => '手机本地识别正忙，请等几秒后重试',
      'rate_limit' => '$name 请求过多，稍后重试',
      'network' => '无法连接 $name，请检查网络或服务地址后重试',
      'server' => '$name 服务暂时出错，稍后重试',
      'empty' => '未识别到语音，可重试',
      'consent' => '已撤销上传授权，$name 转写已取消',
      'cancelled' => '转写已取消',
      'unsupported' => '这台手机不支持 $name，请在设置中换用其他语音服务',
      'quota' => '本 App 的手机本地识别用量已达系统上限，请稍后重试，或在设置中换用其他语音服务',
      'background' => '手机本地识别只能在 App 打开时运行，请停留在此页面后重试',
      'storage' => '手机存储空间不足，手机本地识别无法运行，请清理空间后重试',
      'system_update' =>
        '手机本地识别需要更新系统组件。请在系统设置中检查系统更新，并在 Google Play 更新 AICore 后重试',
      'service_not_ready' =>
        '手机本地识别服务还没准备好，可能是系统正在更新配置。请保持联网，几分钟后重试；重启手机可以加快',
      'language' => '$name 不支持所选语言，请在设置中更换',
      'needs_download' => '请先在设置中下载 $name 的语音模型',
      'downloading' => '$name 的语音模型正在下载，完成后重试',
      'busy' => '$name 正在处理其他录音，完成后重试',
      'insecure' => '服务地址需要以 https:// 开头',
      'response' when provider == SttProvider.mlkit =>
        '$name 识别出错。可以重试；仍失败请在设置中换用其他语音服务',
      _ => '$name 转写失败，请重试',
    };
    final suffix = [
      if (statusCode != null) 'HTTP $statusCode',
      if (detail != null && detail!.isNotEmpty) detail!,
    ].join('，');
    final spaced = spaceName(text, name);
    return suffix.isEmpty ? spaced : '$spaced（$suffix）';
  }

  @override
  String toString() =>
      'SttServiceException(${provider.name}, $code, $statusCode, $detail)';
}

/// A speech service the app can use. Implementations live next to this file,
/// one per provider. A service throws [UnsupportedError] from a method whose
/// capability it does not declare.
abstract class SpeechService {
  SttProvider get provider;
  Set<SttCapability> get capabilities;
  Set<SttStreamInput> get streamInputs =>
      supportsStream ? const {SttStreamInput.pcm16k} : const {};
  List<SttLanguageOption> get translationTargets => const [];
  bool supportsOneWayTranslation(String source, String target) => false;
  bool supportsTwoWay(String a, String b) => false;

  /// True when audio never leaves the device (no key, no upload consent).
  bool get onDevice;

  /// Settings the user fills in. Empty for on-device services.
  List<SttConfigField> get configFields;

  /// Hosts that receive recording files. Uses [config] for user-entered endpoints.
  List<String> uploadHosts(Map<String, String> config);

  /// Hosts that receive live audio; empty for services without [SttCapability.stream].
  List<String> streamHosts(Map<String, String> config);

  /// What happens to uploaded audio, shown in the consent dialog.
  String get retentionNote;

  /// Where the user gets a key, or null.
  Uri? get consoleUrl;

  /// Languages offered in settings; the first entry is the default.
  List<SttLanguageOption> get languages;

  /// Check credentials without uploading audio. Throws [SttServiceException].
  Future<void> validate(Map<String, String> config);

  /// Requires [SttCapability.file].
  Future<SttResult> transcribeFile(String path, SttRequest request);

  /// Requires [SttCapability.stream]. Input is 16 kHz mono PCM16 LE.
  SttStreamSession createStreamSession(SttRequest request);

  /// Abort in-flight file work (consent revoked, recording started).
  void cancel();
}

extension SpeechServiceCapabilities on SpeechService {
  bool get supportsFile => capabilities.contains(SttCapability.file);
  bool get supportsStream => capabilities.contains(SttCapability.stream);

  /// Config with defaults applied and blank values removed.
  Map<String, String> resolveConfig(Map<String, String> stored) => {
    for (final field in configFields)
      if ((stored[field.id]?.trim().isNotEmpty ?? false))
        field.id: stored[field.id]!.trim()
      else if (field.defaultValue != null)
        field.id: field.defaultValue!,
  };

  /// True when every required field has a value.
  bool isConfigured(Map<String, String> stored) {
    final resolved = resolveConfig(stored);
    return configFields.every(
      (field) => !field.required || (resolved[field.id]?.isNotEmpty ?? false),
    );
  }
}

/// [text] with the spaces around [name] removed when [name] is Chinese.
/// Copy spaces a Latin name off Chinese words (`发送到 Soniox 转写`); a
/// Chinese name such as 火山引擎 takes no space on either side.
String spaceName(String text, String name) =>
    RegExp(r'^[\u4e00-\u9fff]').hasMatch(name)
    ? text.replaceAll(' $name', name).replaceAll('$name ', name)
    : text;
