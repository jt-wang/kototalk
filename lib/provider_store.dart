import 'package:flutter/foundation.dart';
import 'package:koto_meeting_notes/chatgpt_oauth.dart';

import 'llm.dart';
import 'settings.dart';
import 'speech_providers.dart';

/// Immutable representation of one configured provider account in
/// [ProvidersHubPage] (mirrors Voxt iOS `ProviderModelStore.swift`).
@immutable
class ProviderAccountEntry {
  const ProviderAccountEntry({
    required this.id,
    required this.iconId,
    required this.title,
    required this.subtitle,
    required this.countLabel,
    this.speechPresetId,
    this.llmPresetId,
    this.isChatGpt = false,
    this.modelCount = 0,
  });

  final String id;
  final String iconId;
  final String title;
  final String subtitle;
  final String countLabel;
  final String? speechPresetId;
  final String? llmPresetId;
  final bool isChatGpt;
  final int modelCount;

  bool get isShared => speechPresetId != null && llmPresetId != null;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProviderAccountEntry &&
          id == other.id &&
          iconId == other.iconId &&
          title == other.title &&
          subtitle == other.subtitle &&
          countLabel == other.countLabel &&
          speechPresetId == other.speechPresetId &&
          llmPresetId == other.llmPresetId &&
          isChatGpt == other.isChatGpt &&
          modelCount == other.modelCount;

  @override
  int get hashCode => Object.hash(
    id,
    iconId,
    title,
    subtitle,
    countLabel,
    speechPresetId,
    llmPresetId,
    isChatGpt,
    modelCount,
  );
}

/// Immutable, value-comparable snapshot of all provider/model state derived
/// strictly from one [CallSettings] source of truth.
@immutable
class ProviderSnapshot {
  const ProviderSnapshot({
    required this.accounts,
    required this.configuredSpeechIds,
    required this.configuredLlmIds,
    required this.activeSpeechPresetId,
    required this.activeSpeechModel,
    required this.isSpeechReady,
    required this.activeSpeechLabel,
    required this.activeLlmPresetId,
    required this.activeLlmModel,
    required this.usingChatGpt,
    required this.chatGptSignedIn,
    required this.isLanguageReady,
    required this.activeLanguageLabel,
  });

  final List<ProviderAccountEntry> accounts;
  final List<String> configuredSpeechIds;
  final List<String> configuredLlmIds;
  final String activeSpeechPresetId;
  final String activeSpeechModel;
  final bool isSpeechReady;
  final String activeSpeechLabel;
  final String activeLlmPresetId;
  final String activeLlmModel;
  final bool usingChatGpt;
  final bool chatGptSignedIn;
  final bool isLanguageReady;
  final String activeLanguageLabel;

  int get providerCount => accounts.length;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProviderSnapshot &&
          listEquals(accounts, other.accounts) &&
          listEquals(configuredSpeechIds, other.configuredSpeechIds) &&
          listEquals(configuredLlmIds, other.configuredLlmIds) &&
          activeSpeechPresetId == other.activeSpeechPresetId &&
          activeSpeechModel == other.activeSpeechModel &&
          isSpeechReady == other.isSpeechReady &&
          activeSpeechLabel == other.activeSpeechLabel &&
          activeLlmPresetId == other.activeLlmPresetId &&
          activeLlmModel == other.activeLlmModel &&
          usingChatGpt == other.usingChatGpt &&
          chatGptSignedIn == other.chatGptSignedIn &&
          isLanguageReady == other.isLanguageReady &&
          activeLanguageLabel == other.activeLanguageLabel;

  @override
  int get hashCode => Object.hash(
    Object.hashAll(accounts),
    Object.hashAll(configuredSpeechIds),
    Object.hashAll(configuredLlmIds),
    activeSpeechPresetId,
    activeSpeechModel,
    isSpeechReady,
    activeSpeechLabel,
    activeLlmPresetId,
    activeLlmModel,
    usingChatGpt,
    chatGptSignedIn,
    isLanguageReady,
    activeLanguageLabel,
  );
}

/// Typed unidirectional actions accepted by [ProviderModelStore.dispatch].
sealed class ProviderAction {
  const ProviderAction();
}

final class SaveSpeechProviderAction extends ProviderAction {
  const SaveSpeechProviderAction({
    required this.presetId,
    this.baseUrl,
    this.model,
    this.key,
    this.grantConsentIfReady = true,
  });

  final String presetId;
  final String? baseUrl;
  final String? model;
  final String? key;
  final bool grantConsentIfReady;
}

final class SaveLanguageProviderAction extends ProviderAction {
  const SaveLanguageProviderAction({
    required this.presetId,
    required this.baseUrl,
    required this.model,
    required this.key,
    this.grantConsentIfReady = true,
  });

  final String presetId;
  final String baseUrl;
  final String model;
  final String key;
  final bool grantConsentIfReady;
}

final class SelectSpeechModelAction extends ProviderAction {
  const SelectSpeechModelAction({
    required this.presetId,
    required this.modelId,
    this.baseUrl,
  });

  final String presetId;
  final String modelId;
  final String? baseUrl;
}

final class SelectLanguageModelAction extends ProviderAction {
  const SelectLanguageModelAction({
    required this.presetId,
    required this.modelId,
    this.baseUrl,
  });

  final String presetId;
  final String modelId;
  final String? baseUrl;
}

final class SetChatGptTokensAction extends ProviderAction {
  const SetChatGptTokensAction(
    this.tokens, {
    this.grantConsentOnSignIn = true,
  });

  final ChatGptOAuthTokens? tokens;
  final bool grantConsentOnSignIn;
}

final class RemoveProviderAccountAction extends ProviderAction {
  const RemoveProviderAccountAction({
    required this.accountId,
    this.speechPresetId,
    this.llmPresetId,
  });

  final String accountId;
  final String? speechPresetId;
  final String? llmPresetId;
}

/// Unidirectional Single Source of Truth for provider accounts and active
/// speech / language models (mirrors Voxt iOS `ProviderModelStore.swift`).
///
/// Widgets read [snapshot] and mutate exclusively through [dispatch].
class ProviderModelStore extends ChangeNotifier {
  ProviderModelStore(this.settings) : _snapshot = buildSnapshot(settings) {
    settings.addListener(_onSettingsChanged);
  }

  final CallSettings settings;
  ProviderSnapshot _snapshot;

  ProviderSnapshot get snapshot => _snapshot;

  static ProviderSnapshot buildSnapshot(CallSettings s) {
    final speechList = s.configuredSpeechPresets;
    final llmList = s.configuredLlmPresets;
    final entries = <ProviderAccountEntry>[];
    final seenLlm = <String>{};

    for (final p in speechList) {
      final sharedId = p.sharedLlmPresetId;
      final matchingLlm = sharedId == null
          ? null
          : llmList.where((l) => l.id == sharedId).firstOrNull;
      final groupId = matchingLlm?.id ?? p.id;
      if (matchingLlm != null) seenLlm.add(matchingLlm.id);
      final modelCount =
          p.models.length +
          (matchingLlm != null ? llmMetaFor(matchingLlm.id).models.length : 0);
      entries.add(
        ProviderAccountEntry(
          id: groupId,
          iconId: p.id,
          title: p.label,
          subtitle: matchingLlm != null ? '语音识别和语言模型共用 Key' : '语音识别',
          countLabel: modelCount > 0 ? '$modelCount 模型' : '已配置',
          speechPresetId: p.id,
          llmPresetId: matchingLlm?.id,
          isChatGpt: false,
          modelCount: modelCount,
        ),
      );
    }

    for (final l in llmList) {
      if (seenLlm.contains(l.id)) continue;
      seenLlm.add(l.id);
      final isCg = l.id == chatgptPresetId;
      final modelCount = isCg
          ? chatGptModels.length
          : llmMetaFor(l.id).models.length;
      entries.add(
        ProviderAccountEntry(
          id: l.id,
          iconId: l.id,
          title: l.label,
          subtitle: isCg ? '已登录，用于总结和提问' : '语言模型',
          countLabel: modelCount > 0 ? '$modelCount 模型' : '已配置',
          speechPresetId: null,
          llmPresetId: l.id,
          isChatGpt: isCg,
          modelCount: modelCount,
        ),
      );
    }

    final speechReady = s.speechReady;
    final activeSpeechLabel = !speechReady
        ? '未配置'
        : (s.speechModel.trim().isNotEmpty
              ? s.speechModel.trim()
              : speechPresetById(s.speechPreset).label);
    final languageReady = s.agentConfigured;
    final activeLanguageLabel = !languageReady
        ? '未配置'
        : (s.usingChatGpt
              ? s.chatGptModel
              : (s.llmModel.trim().isNotEmpty
                    ? s.llmModel.trim()
                    : (llmPresetById(s.llmPreset)?.label ?? '自定义')));

    return ProviderSnapshot(
      accounts: List.unmodifiable(entries),
      configuredSpeechIds: List.unmodifiable([for (final p in speechList) p.id]),
      configuredLlmIds: List.unmodifiable([for (final l in llmList) l.id]),
      activeSpeechPresetId: s.speechPreset,
      activeSpeechModel: s.speechModel.trim(),
      isSpeechReady: speechReady,
      activeSpeechLabel: activeSpeechLabel,
      activeLlmPresetId: s.llmPreset,
      activeLlmModel: s.usingChatGpt ? s.chatGptModel : s.llmModel.trim(),
      usingChatGpt: s.usingChatGpt,
      chatGptSignedIn: s.chatGptSignedIn,
      isLanguageReady: languageReady,
      activeLanguageLabel: activeLanguageLabel,
    );
  }

  void _onSettingsChanged() {
    final next = buildSnapshot(settings);
    if (next == _snapshot) return;
    _snapshot = next;
    notifyListeners();
  }

  Future<void> dispatch(ProviderAction action) async {
    switch (action) {
      case SaveSpeechProviderAction():
        final preset = speechPresetById(action.presetId);
        await settings.setSpeechProvider(
          preset: preset.id,
          baseUrl: action.baseUrl,
          model: action.model,
          key: action.key,
        );
        final keyText = action.key?.trim() ?? settings.effectiveSpeechKey;
        if (action.grantConsentIfReady &&
            (keyText.isNotEmpty || preset.keyOptional)) {
          await settings.setConsent(true);
        }

      case SaveLanguageProviderAction():
        final trimmedKey = action.key.trim();
        await settings.setLlm(
          preset: action.presetId,
          baseUrl: action.baseUrl,
          model: action.model,
          key: trimmedKey,
        );
        if (action.grantConsentIfReady &&
            (trimmedKey.isNotEmpty || llmMetaFor(action.presetId).keyOptional)) {
          await settings.setLlmConsent(true);
        }

      case SelectSpeechModelAction():
        final preset = speechPresetById(action.presetId);
        final nextBaseUrl = (action.baseUrl ?? '').trim().isNotEmpty
            ? action.baseUrl!.trim()
            : preset.httpEndpoint;
        final nextModel = action.modelId.trim();
        if (settings.speechPreset == preset.id &&
            settings.speechModel.trim() == nextModel &&
            settings.speechBaseUrl.trim() == nextBaseUrl) {
          return;
        }
        await settings.setSpeechProvider(
          preset: preset.id,
          baseUrl: nextBaseUrl,
          model: nextModel,
        );

      case SelectLanguageModelAction():
        if (action.presetId == chatgptPresetId) {
          final normalized = normalizeChatGptModel(action.modelId);
          if (settings.usingChatGpt && settings.chatGptModel == normalized) {
            return;
          }
          await settings.useChatGptPreset();
          await settings.setChatGptModel(normalized);
          return;
        }
        final preset = llmPresetById(action.presetId);
        final nextBaseUrl = (action.baseUrl ?? '').trim().isNotEmpty
            ? action.baseUrl!.trim()
            : (preset != null && preset.baseUrl.isNotEmpty
                  ? preset.baseUrl
                  : settings.llmBaseUrl);
        final nextModel = action.modelId.trim();
        if (!settings.usingChatGpt &&
            settings.llmPreset == action.presetId &&
            settings.llmModel.trim() == nextModel &&
            settings.llmBaseUrl.trim() == nextBaseUrl) {
          return;
        }
        await settings.setLlm(
          preset: action.presetId,
          baseUrl: nextBaseUrl,
          model: nextModel,
          key: settings.llmKeyFor(action.presetId),
        );

      case SetChatGptTokensAction():
        await settings.setChatGptTokens(action.tokens);
        if (action.tokens != null) {
          if (action.grantConsentOnSignIn) {
            await settings.setLlmConsent(true);
          }
          return;
        }
        if (settings.usingChatGpt) {
          await _reconcileActiveLlm();
        }

      case RemoveProviderAccountAction():
        final entry = _snapshot.accounts
            .where((e) => e.id == action.accountId)
            .firstOrNull;
        final speechId = action.speechPresetId ?? entry?.speechPresetId;
        final llmId = action.llmPresetId ?? entry?.llmPresetId;

        if (speechId != null && speechId.isNotEmpty) {
          await settings.clearSpeechCredentials(speechId);
        }
        if (llmId != null && llmId.isNotEmpty) {
          await settings.clearLlmCredentials(llmId);
        }
        // Fallback when caller supplied only accountId matching a preset slot.
        if (speechId == null && llmId == null) {
          final id = action.accountId.trim();
          if (speechPresets.any((p) => p.id == id)) {
            await settings.clearSpeechCredentials(id);
          }
          if (id == chatgptPresetId || llmPresets.any((l) => l.id == id)) {
            await settings.clearLlmCredentials(id);
          }
        }

        final affectedSpeech =
            speechId ?? (entry == null ? action.accountId.trim() : null);
        if (affectedSpeech != null && settings.speechPreset == affectedSpeech) {
          await _reconcileActiveSpeech();
        }
        final affectedLlm =
            llmId ?? (entry == null ? action.accountId.trim() : null);
        if (affectedLlm != null && settings.llmPreset == affectedLlm) {
          await _reconcileActiveLlm();
        }
    }
  }

  Future<void> _reconcileActiveSpeech() async {
    final remaining = settings.configuredSpeechPresets;
    if (remaining.isNotEmpty) {
      final next = remaining.first;
      await settings.setSpeechProvider(
        preset: next.id,
        baseUrl: next.httpEndpoint,
        model: next.defaultModel,
        key: settings.speechKeyFor(next.id),
      );
      return;
    }
    await settings.setSpeechProvider(
      preset: settings.speechPreset,
      baseUrl: '',
      model: '',
      key: '',
    );
  }

  Future<void> _reconcileActiveLlm() async {
    final remaining = settings.configuredLlmPresets;
    if (remaining.isNotEmpty) {
      final next = remaining.first;
      if (next.id == chatgptPresetId) {
        await settings.useChatGptPreset();
        return;
      }
      await settings.setLlm(
        preset: next.id,
        baseUrl: next.baseUrl,
        model: next.model,
        key: settings.llmKeyFor(next.id),
      );
      return;
    }
    final fallback = llmPresets.first;
    await settings.setLlm(
      preset: fallback.id,
      baseUrl: fallback.baseUrl,
      model: fallback.model,
      key: '',
    );
  }

  @override
  void dispose() {
    settings.removeListener(_onSettingsChanged);
    super.dispose();
  }
}
