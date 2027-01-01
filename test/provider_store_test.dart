import 'package:flutter_test/flutter_test.dart';
import 'package:koto_meeting_notes/chatgpt_oauth.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/provider_store.dart';
import 'package:kototalk/settings.dart';

import 'fakes.dart';

ChatGptOAuthTokens _fakeTokens() => ChatGptOAuthTokens(
      accessToken: 'at-test',
      refreshToken: 'rt-test',
      expiresAtMs: DateTime.utc(2027, 6, 1).millisecondsSinceEpoch,
      accountId: 'acct-1',
    );

void main() {
  group('ProviderModelStore SSOT & unidirectional flow', () {
    test('multi-provider LLM coexistence preserves keys across switches and reload', () async {
      final storage = MemoryStorage();
      final settings = CallSettings(storage);
      await settings.load();
      final store = settings.providerStore;

      await store.dispatch(
        const SaveLanguageProviderAction(
          presetId: 'deepseek',
          baseUrl: 'https://api.deepseek.com',
          model: 'deepseek-chat',
          key: 'sk-ds-1',
        ),
      );
      await store.dispatch(
        const SaveLanguageProviderAction(
          presetId: 'fireworks',
          baseUrl: 'https://api.fireworks.ai/inference/v1',
          model: 'accounts/fireworks/models/deepseek-v3p1',
          key: 'sk-fw-2',
        ),
      );

      expect(settings.llmKeyFor('deepseek'), 'sk-ds-1');
      expect(settings.llmKeyFor('fireworks'), 'sk-fw-2');
      expect(
        settings.configuredLlmPresets.map((p) => p.id).toSet(),
        {'deepseek', 'fireworks'},
      );
      expect(store.snapshot.providerCount, 2);
      expect(store.snapshot.activeLlmPresetId, 'fireworks');
      expect(store.snapshot.isLanguageReady, isTrue);

      // Switching back to deepseek via empty key must restore sk-ds-1, not wipe it.
      await settings.setLlm(
        preset: 'deepseek',
        baseUrl: 'https://api.deepseek.com',
        model: 'deepseek-chat',
        key: '',
      );
      expect(settings.llmKey, 'sk-ds-1');
      expect(settings.llmKeyFor('deepseek'), 'sk-ds-1');
      expect(settings.llmKeyFor('fireworks'), 'sk-fw-2');

      // Reloading from storage keeps both providers intact.
      final reloaded = CallSettings(storage);
      await reloaded.load();
      expect(reloaded.llmKeyFor('deepseek'), 'sk-ds-1');
      expect(reloaded.llmKeyFor('fireworks'), 'sk-fw-2');
      expect(
        reloaded.configuredLlmPresets.map((p) => p.id).toSet(),
        {'deepseek', 'fireworks'},
      );
      expect(reloaded.providerStore.snapshot.providerCount, 2);
    });

    test('shared vendor merges speech and LLM into one account entry', () async {
      final settings = CallSettings(MemoryStorage());
      await settings.load();
      final store = settings.providerStore;

      await store.dispatch(
        const SaveSpeechProviderAction(
          presetId: 'siliconflow',
          key: 'sf-shared',
        ),
      );
      await store.dispatch(
        const SaveLanguageProviderAction(
          presetId: 'siliconflow',
          baseUrl: 'https://api.siliconflow.cn/v1',
          model: 'deepseek-ai/DeepSeek-V3',
          key: 'sf-shared',
        ),
      );

      expect(store.snapshot.providerCount, 1);
      expect(store.snapshot.accounts, hasLength(1));
      final entry = store.snapshot.accounts.single;
      expect(entry.id, 'siliconflow');
      expect(entry.speechPresetId, 'siliconflow');
      expect(entry.llmPresetId, 'siliconflow');
      expect(entry.isShared, isTrue);
      expect(entry.subtitle, '语音识别和语言模型共用 Key');
    });

    test('atomic RemoveProviderAccountAction reconciles active LLM and clears shared vendor slots', () async {
      final storage = MemoryStorage();
      final settings = CallSettings(storage);
      await settings.load();
      final store = settings.providerStore;

      await store.dispatch(
        const SaveLanguageProviderAction(
          presetId: 'deepseek',
          baseUrl: 'https://api.deepseek.com',
          model: 'deepseek-chat',
          key: 'sk-ds',
        ),
      );
      await store.dispatch(
        const SaveLanguageProviderAction(
          presetId: 'fireworks',
          baseUrl: 'https://api.fireworks.ai/inference/v1',
          model: 'accounts/fireworks/models/deepseek-v3p1',
          key: 'sk-fw',
        ),
      );
      await store.dispatch(
        const SelectLanguageModelAction(
          presetId: 'deepseek',
          modelId: 'deepseek-chat',
        ),
      );
      expect(store.snapshot.activeLlmPresetId, 'deepseek');

      // Remove active deepseek -> reconciles to fireworks.
      await store.dispatch(
        const RemoveProviderAccountAction(accountId: 'deepseek'),
      );
      expect(settings.llmKeyFor('deepseek'), isEmpty);
      expect(store.snapshot.activeLlmPresetId, 'fireworks');
      expect(store.snapshot.isLanguageReady, isTrue);
      expect(store.snapshot.activeLanguageLabel, 'accounts/fireworks/models/deepseek-v3p1');
      expect(store.snapshot.providerCount, 1);

      // Remove last LLM (fireworks) -> unconfigured.
      await store.dispatch(
        const RemoveProviderAccountAction(accountId: 'fireworks'),
      );
      expect(store.snapshot.isLanguageReady, isFalse);
      expect(store.snapshot.activeLanguageLabel, '未配置');
      expect(store.snapshot.providerCount, 0);

      // Configure shared siliconflow across speech + LLM, then remove atomically.
      await store.dispatch(
        const SaveSpeechProviderAction(
          presetId: 'siliconflow',
          key: 'sf-key',
        ),
      );
      await store.dispatch(
        const SaveLanguageProviderAction(
          presetId: 'siliconflow',
          baseUrl: 'https://api.siliconflow.cn/v1',
          model: 'deepseek-ai/DeepSeek-V3',
          key: 'sf-key',
        ),
      );
      expect(store.snapshot.providerCount, 1);

      await store.dispatch(
        const RemoveProviderAccountAction(accountId: 'siliconflow'),
      );
      expect(settings.speechKeyFor('siliconflow'), isEmpty);
      expect(settings.llmKeyFor('siliconflow'), isEmpty);
      expect(store.snapshot.isSpeechReady, isFalse);
      expect(store.snapshot.activeSpeechLabel, '未配置');
      expect(store.snapshot.isLanguageReady, isFalse);
      expect(store.snapshot.activeLanguageLabel, '未配置');
      expect(store.snapshot.providerCount, 0);
    });

    test('ChatGPT OAuth appears in snapshot and sign-out reconciles to remaining LLM or 未配置', () async {
      final settings = CallSettings(MemoryStorage());
      await settings.load();
      final store = settings.providerStore;

      await store.dispatch(
        const SaveLanguageProviderAction(
          presetId: 'deepseek',
          baseUrl: 'https://api.deepseek.com',
          model: 'deepseek-chat',
          key: 'sk-ds',
        ),
      );
      await store.dispatch(SetChatGptTokensAction(_fakeTokens()));
      await store.dispatch(
        const SelectLanguageModelAction(
          presetId: chatgptPresetId,
          modelId: defaultChatGptModel,
        ),
      );

      expect(store.snapshot.chatGptSignedIn, isTrue);
      expect(store.snapshot.usingChatGpt, isTrue);
      expect(store.snapshot.configuredLlmIds, contains(chatgptPresetId));
      expect(store.snapshot.providerCount, 2);

      // Sign out while active -> reconciles to deepseek.
      await store.dispatch(const SetChatGptTokensAction(null));
      expect(store.snapshot.chatGptSignedIn, isFalse);
      expect(store.snapshot.usingChatGpt, isFalse);
      expect(store.snapshot.activeLlmPresetId, 'deepseek');
      expect(store.snapshot.isLanguageReady, isTrue);

      // Remove deepseek, sign in again, then sign out -> 未配置.
      await store.dispatch(
        const RemoveProviderAccountAction(accountId: 'deepseek'),
      );
      await store.dispatch(SetChatGptTokensAction(_fakeTokens()));
      await store.dispatch(
        const SelectLanguageModelAction(
          presetId: chatgptPresetId,
          modelId: defaultChatGptModel,
        ),
      );
      await store.dispatch(const SetChatGptTokensAction(null));
      expect(store.snapshot.isLanguageReady, isFalse);
      expect(store.snapshot.activeLanguageLabel, '未配置');
      expect(store.snapshot.providerCount, 0);
    });

    test('equatable snapshot diffing avoids redundant notifications on identical selection', () async {
      final settings = CallSettings(MemoryStorage());
      await settings.load();
      final store = settings.providerStore;

      await store.dispatch(
        const SaveLanguageProviderAction(
          presetId: 'deepseek',
          baseUrl: 'https://api.deepseek.com',
          model: 'deepseek-chat',
          key: 'sk-ds',
        ),
      );

      var notified = 0;
      store.addListener(() => notified++);

      await store.dispatch(
        const SelectLanguageModelAction(
          presetId: 'deepseek',
          modelId: 'deepseek-chat',
        ),
      );
      expect(notified, lessThanOrEqualTo(1));
      expect(notified, 0);
    });
  });
}
