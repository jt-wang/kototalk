import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:koto_core/koto_core.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:koto_caption_bar/bar_style.dart';
import 'package:koto_app_picker/app_picker.dart';
import 'package:koto_soniox/soniox_stt_stream.dart';
import 'package:koto_soniox/soniox_tts.dart';
import 'package:koto_soniox/stt_types.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/koto_voice.dart' show ChannelVoiceKit;

import 'call.dart';
import 'diagnostics.dart';
import 'gateway.dart';
import 'languages.dart';
import 'licenses.dart';
import 'llm.dart';
import 'memory.dart';
import 'native.dart';
import 'onboarding.dart';
import 'pages.dart';
import 'record.dart';
import 'settings.dart';
import 'speech_providers.dart';
import 'updater.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerKotoTalkLicenses();
  KotoCoreRuntime.configureProfile(KotoProfile.l3CoAgency);
  final settings = CallSettings(KeystoreStorage());
  await settings.load();
  final native = ChannelEngine();
  final engine = GatewaySwitchEngine(local: native, settings: settings);
  if (settings.gatewayServerToken.isEmpty) {
    await settings.setGatewayServerToken(generateGatewayToken());
  }
  final gatewayServer = Platform.isAndroid
      ? PixelGatewayServer(
          localEngine: native,
          token: settings.gatewayServerToken,
          deviceName: 'Pixel 网关',
        )
      : null;
  late final Call call;
  // The bar's look is kept here; A− and A+ on the bar change it.
  unawaited(native.barStyle(settings.barStyle));
  native.events.listen((e) async {
    if (e['event'] == 'diag') {
      final catName = '${e['category'] ?? 'audio'}';
      final cat = DiagCategory.values
              .where((c) => c.name == catName)
              .firstOrNull ??
          DiagCategory.audio;
      final rawFields = e['fields'];
      final fields = <String, Object?>{};
      if (rawFields is Map) {
        for (final entry in rawFields.entries) {
          fields['${entry.key}'] = entry.value;
        }
      }
      DiagnosticsLog.shared.record(
        cat,
        '${e['name'] ?? 'event'}',
        fields: fields,
      );
      return;
    }
    if (e['event'] == 'bookmark') {
      call.addBookmark();
      return;
    }
    if (e['event'] != 'overlay') return;
    final s = styleForBarAction(settings.barStyle, '${e['action']}');
    if (s == null) return;
    await settings.setBarStyle(s);
    await native.barStyle(settings.barStyle);
  });
  final dir = await getApplicationSupportDirectory();
  await DiagnosticsLog.shared.attachFile(
    File(p.join(dir.path, 'diagnostics.jsonl')),
  );
  DiagnosticsLog.shared.record(
    DiagCategory.app,
    'launch',
    fields: {
      'platform': Platform.operatingSystem,
      'captureMode': settings.captureMode.name,
      'speechPreset': settings.speechPreset,
    },
  );
  final memory = Memory(File(p.join(dir.path, 'memory.json')));
  await memory.load();
  await settings.moveBackgroundInto(memory);
  final updater = AppUpdater(settings: settings);
  unawaited(updater.maybeAutoCheck());
  call = Call(
    engine: engine,
    settings: settings,
    apps: AppCatalog(),
    kit: ChannelVoiceKit(),
    store: CallStore(Directory(p.join(dir.path, 'calls'))),
    memory: memory,
    log: (msg) {
      debugPrint(msg);
      final cat = msg.startsWith('stt:') ? DiagCategory.stt : DiagCategory.session;
      DiagnosticsLog.shared.record(cat, 'log', fields: {'msg': msg});
    },
    newStt: (s, side, context) {
      final isSingleMicLocal =
          s.captureMode == CaptureMode.mic ||
          s.captureMode == CaptureMode.accessibilityMic;
      if (s.speechPreset != 'soniox') {
        final preset = speechPresetById(s.speechPreset);
        final theirs = call.activeTheirLanguage;
        // In offline room capture, leave languageHint empty unless explicitly
        // single-language so bilingual rooms aren't biased to one language.
        final hint = isSingleMicLocal
            ? ((!s.translate && s.theirLanguage == s.myLanguage)
                  ? s.myLanguage
                  : '')
            : (side == Side.me
                  ? s.myLanguage
                  : (theirs == autoLanguage ? '' : theirs));
        return ChunkedHttpSttSession(
          preset: preset,
          apiKey: s.effectiveSpeechKey,
          model: s.speechModel,
          endpointOverride: s.speechBaseUrl,
          languageHint: hint,
          promptContext: context,
          hasConsent: () => s.consent,
        );
      }
      final mine = s.myLanguage;
      final theirs = call.activeTheirLanguage;
      final isAuto = theirs == autoLanguage;
      final List<String> hints;
      final SonioxTranslationConfig translation;
      if (!s.translate) {
        // 只转写: zero language picking required; Soniox auto-identifies all languages.
        hints = isAuto ? [mine] : {mine, theirs}.toList();
        translation = const SonioxTranslationConfig.none();
      } else if ((Platform.isIOS && !s.gatewayEnabled && side == Side.them) ||
          (isSingleMicLocal && side == Side.me)) {
        // Single-mic room mode: use Soniox native one_way / two_way translation.
        hints = isAuto ? const [] : {mine, theirs}.toList();
        translation = isAuto
            ? SonioxTranslationConfig.oneWay(mine)
            : SonioxTranslationConfig.twoWay(mine, theirs);
      } else if (side == Side.them) {
        hints = isAuto ? const [] : {theirs, mine}.toList();
        translation = SonioxTranslationConfig.oneWay(mine);
      } else {
        hints = isAuto ? [mine] : {mine, theirs}.toList();
        translation = isAuto
            ? const SonioxTranslationConfig.none()
            : SonioxTranslationConfig.oneWay(theirs);
      }
      return SonioxSttStreamSession(
        apiKey: s.sonioxKey,
        hasConsent: () => s.consent,
        contextText: context,
        languageHints: hints,
        translation: translation,
        pcmSampleRate: 16000,
      );
    },
    newTts: (s, voice, language, {speed = 1.0}) => SonioxTts(
      apiKey: s.sonioxKey,
      voice: voice,
      language: language == autoLanguage ? 'en' : language,
      speed: speed,
    ),
    newLlm: (s) {
      if (s.usingChatGpt && s.chatGptTokens != null) {
        return ChatGptResponsesLlmClient(
          tokens: s.chatGptTokens!,
          model: s.chatGptModel,
          onTokensRefreshed: s.setChatGptTokens,
          onSignedOut: () => s.setChatGptTokens(null),
        );
      }
      final meta = llmMetaFor(s.llmPreset);
      return OpenAiCompatibleClient(
        baseUrl: s.llmBaseUrl,
        apiKey: s.llmKey,
        model: s.llmModel,
        extra: s.llmExtra,
        customHeaders: meta.headers,
        keyOptional: meta.keyOptional,
        apiKind: meta.apiKind,
      );
    },
  );
  runApp(
    ListenableBuilder(
      listenable: settings,
      builder: (context, _) => MaterialApp(
        title: 'KotoTalk',
        theme: uiTheme(Brightness.light),
        darkTheme: uiTheme(Brightness.dark),
        themeMode: settings.appearance,
        debugShowCheckedModeBanner: false,
        // Status and navigation bar icons that read on the page.
        builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
          value: uiOverlayStyle(Theme.of(context).brightness),
          child: child!,
        ),
        home: settings.shouldShowOnboarding
            ? OnboardingFlowPage(
                native: native,
                settings: settings,
                call: call,
                onFinished: () {},
              )
            : HomePage(
                native: native,
                settings: settings,
                call: call,
                gatewayServer: gatewayServer,
                updater: updater,
              ),
      ),
    ),
  );
}
