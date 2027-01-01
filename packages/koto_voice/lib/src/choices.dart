import 'package:koto_ui/koto_ui.dart';

/// Recognition and translation: Soniox (the default) or 手机本地.
const engineSoniox = 'soniox', engineLocal = 'local';

const engineDetails = {
  engineSoniox: '中文英文混着说也能识别，翻译和断句更好，按用量付费',
  engineLocal: '识别和翻译免费，只能说一种语言，翻译质量和断句可能不如 Soniox',
};

/// Speaking rates of the synthesized voice (Soniox takes 0.7 to 1.3).
final speeds = {0.9: '较慢', 1.0: '正常', 1.1: '较快'};

/// Which microphone recognition records (VoiceEngine.MIC_*): the call's input
/// device (a headset's when the call uses one), the phone's, or a headset's.
const micAuto = 0, micPhone = 1, micHeadset = 2;

const micChoices = [
  Choice(micAuto, '自动', detail: '跟随会议当前用的麦克风，耳机插拔或蓝牙断开时自动切换'),
  Choice(micPhone, '手机麦克风', detail: '用回声消除去掉扬声器里对方的声音'),
  Choice(micHeadset, '耳机麦克风', detail: '蓝牙、有线或 USB 耳机，没有连接时用手机麦克风'),
];
