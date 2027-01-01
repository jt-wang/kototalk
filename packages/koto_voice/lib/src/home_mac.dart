import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:koto_soniox/soniox_tts.dart';

/// Optional self-hosted Mac TTS gateway: speaks translations in a cloned voice
/// using Soniox's TTS WebSocket protocol. Pass your own LAN or Tailscale base
/// URL via `base` (defaults to `http://localhost:8470`).
final homeMacBase = Uri.parse('http://localhost:8470');

/// The Mac's streaming TTS, at [base].
Uri homeMacTtsEndpoint([Uri? base]) =>
    (base ?? homeMacBase).replace(scheme: 'ws', path: '/tts-websocket');

/// What the app keeps for 家里的 Mac.
abstract interface class HomeMacSettings {
  /// From pairing; empty when not paired.
  String get macToken;

  /// The user's voice on the Mac; empty when it has none.
  String get macVoiceId;

  /// The user turned it on (Soniox speaks when it cannot).
  bool get useMac;

  /// Paired with a new token, or '' when the Mac revoked it or the user
  /// unpaired. The voice stays, so pairing again picks up where it was.
  Future<void> setMacToken(String value);
  Future<void> setMacVoice(String value);
  Future<void> setUseMac(bool value);
}

extension HomeMacReady on HomeMacSettings {
  /// The Mac speaks this session's sentences.
  bool get speaksOnMac =>
      useMac && macToken.isNotEmpty && macVoiceId.isNotEmpty;
}

/// The session's synthesis: [soniox] alone, or with the Mac speaking first
/// when [settings] say so ([FallbackTts]). [note] gets its log lines.
TtsSession homeMacTts({
  required HomeMacSettings settings,
  required TtsSession soniox,
  required void Function(String) note,
  String language = 'ja',
  Uri? base,
}) {
  if (!settings.speaksOnMac) return soniox;
  final api = HomeMacApi(base: base, token: settings.macToken);
  return FallbackTts(
    mac: SonioxTts(
      apiKey: settings.macToken,
      voice: settings.macVoiceId,
      language: language,
      endpoint: homeMacTtsEndpoint(base),
    ),
    soniox: soniox,
    note: note,
    warm: () => api.warm(settings.macVoiceId),
    unauthorized: () => unawaited(settings.setMacToken('')),
  );
}

/// With the Mac paired, gives it the voice clone's clip [wav], replacing the
/// voice it had. What happened, in the user's words; null when not paired.
/// A failure is reported, not thrown: the Soniox clone goes on.
Future<String?> sendVoiceToMac(
  HomeMacSettings settings,
  Uint8List? wav, {
  HomeMacApi Function(String token)? api,
}) async {
  if (settings.macToken.isEmpty) return null;
  final mac = (api ?? (t) => HomeMacApi(token: t))(settings.macToken);
  try {
    if (wav == null) throw const HomeMacException(0, 'voice_invalid_audio');
    final old = settings.macVoiceId;
    await settings.setMacVoice(await mac.uploadVoice(wav));
    if (old.isNotEmpty) unawaited(mac.deleteVoice(old).catchError((_) {}));
    return '家里的 Mac 也收到了这段录音';
  } on HomeMacException catch (e) {
    return '没传到家里的 Mac：$e';
  }
}

/// A refusal or failure of the Mac's HTTP API; [type] is its error_type, or
/// `network` when it could not be reached.
class HomeMacException implements Exception {
  const HomeMacException(this.status, this.type, [this.message = '']);
  final int status;
  final String type, message;

  @override
  String toString() => switch (type) {
    // [message] has the socket error, which tells the user nothing.
    'network' => '连不上 Mac，确认手机连着 Tailscale、Mac 开着',
    'unauthorized' => 'Mac 不认这台手机了，重新配对',
    'busy' => 'Mac 上等待批准的配对太多，稍后再试',
    'voice_audio_too_short' => '录音里说话不到 3 秒',
    'voice_audio_too_long' => '录音超过 3 分钟',
    'voice_invalid_audio' => 'Mac 读不了这段录音',
    _ => 'Mac 返回 $status $type${message.isEmpty ? '' : '：$message'}',
  };
}

/// The pairing the Mac's owner approves on the Mac itself.
typedef MacPairing = ({String requestId, String code});

/// The Mac's model and whether it has the voice (GET /v1/status).
typedef MacStatus = ({String model, bool voiceExists});

/// The gateway's HTTP API; every call but pairing carries [token].
class HomeMacApi {
  HomeMacApi({Uri? base, this.token = '', HttpClient Function()? client})
    : base = base ?? homeMacBase,
      _client = client ?? HttpClient.new;

  final Uri base;
  final String token;
  final HttpClient Function() _client;

  Future<Map<String, Object?>> _call(
    String method,
    String path, {
    Object? json,
    Uint8List? wav,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final c = _client()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await c.openUrl(method, base.resolve(path)).timeout(timeout);
      if (token.isNotEmpty) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      if (json != null) {
        req.headers.contentType = ContentType.json;
        req.add(utf8.encode(jsonEncode(json)));
      } else if (wav != null) {
        req.headers.contentType = ContentType('audio', 'wav');
        req.add(wav);
      }
      final res = await req.close().timeout(timeout);
      final body = await utf8.decodeStream(res).timeout(timeout);
      Map<String, Object?> m;
      try {
        m = (jsonDecode(body) as Map).cast<String, Object?>();
      } catch (_) {
        m = const {};
      }
      if (res.statusCode >= 300) {
        throw HomeMacException(
          res.statusCode,
          m['error_type'] as String? ??
              (res.statusCode == 401 ? 'unauthorized' : 'http'),
          m['error_message'] as String? ?? '',
        );
      }
      return m;
    } on HomeMacException {
      rethrow;
    } on Object catch (e) {
      throw HomeMacException(0, 'network', '$e');
    } finally {
      c.close(force: true);
    }
  }

  Future<MacPairing> pair(String device) async {
    final m = await _call('POST', '/v1/pair', json: {'device': device});
    return (requestId: '${m['request_id']}', code: '${m['code']}');
  }

  /// `pending`, `approved` (with the token, given once), `denied` or `expired`.
  Future<({String status, String? token})> pairStatus(String requestId) async {
    final m = await _call('GET', '/v1/pair/$requestId');
    return (status: '${m['status']}', token: m['token'] as String?);
  }

  Future<MacStatus> status(String voice) async {
    final m = await _call(
      'GET',
      '/v1/status?voice=${Uri.encodeQueryComponent(voice)}',
    );
    return (model: '${m['model']}', voiceExists: m['voice_exists'] == true);
  }

  /// Loads the model and caches [voice] in the background; returns at once.
  Future<void> warm(String voice) =>
      _call('POST', '/v1/warm', json: {'voice': voice});

  /// The Mac picks up to 10 s of speech from [wav]; returns the voice id.
  Future<String> uploadVoice(Uint8List wav) async {
    final m = await _call(
      'POST',
      '/v1/voices',
      wav: wav,
      timeout: const Duration(seconds: 60),
    );
    return '${m['id']}';
  }

  Future<void> deleteVoice(String id) => _call('DELETE', '/v1/voices/$id');
}

/// Speaks with the Mac, and each sentence the Mac cannot speak in time with
/// Soniox: when it errs, sends no audio within [firstAudio] or has not
/// finished within [whole], before any of its audio went out. A sentence the
/// Mac already started speaking is not repeated. Once the Mac's connection is
/// lost or it lacks the voice, the rest of the session goes to Soniox.
class FallbackTts implements TtsSession {
  FallbackTts({
    required this.mac,
    required this.soniox,
    required this.note,
    this.warm,
    this.unauthorized,
    this.firstAudio = const Duration(seconds: 3),
    this.whole = const Duration(seconds: 15),
  });

  final TtsSession mac, soniox;

  /// For the session log: why a sentence or the session left the Mac.
  final void Function(String) note;

  /// Asks the Mac to load its model, at open.
  final Future<void> Function()? warm;

  /// The Mac no longer accepts this phone's token (revoked on the Mac): pair
  /// again.
  final void Function()? unauthorized;

  void _revoked() {
    if (_wasRevoked) return;
    _wasRevoked = true;
    _macUp = false;
    note('家里的 Mac 撤销了这台手机的配对，后面全部用 Soniox 合成；在「合成声音」里重新配对');
    unauthorized?.call();
  }

  bool _wasRevoked = false;
  final Duration firstAudio, whole;

  final _events = StreamController<TtsEvent>.broadcast();
  final _subs = <StreamSubscription<TtsEvent>>[];
  bool _macUp = false, _sonioxUp = false, _closed = false;
  int _next = 0;

  /// Our stream id -> its stream on the Mac or Soniox.
  final _streams = <String, _Stream>{};

  /// Sentences spoken by the Mac and by Soniox, for the log.
  int byMac = 0, bySoniox = 0;

  @override
  Stream<TtsEvent> get events => _events.stream;
  @override
  bool get isOpen => !_closed && (_macUp || _sonioxUp);

  @override
  Future<void> open({Duration timeout = const Duration(seconds: 10)}) async {
    _subs.add(mac.events.listen((e) => _on(mac, e)));
    _subs.add(soniox.events.listen((e) => _on(soniox, e)));
    final w = warm;
    if (w != null) {
      unawaited(
        w().catchError((Object e) {
          if (e is HomeMacException && e.type == 'unauthorized') {
            _revoked();
          } else {
            note('Mac 预热失败：$e');
          }
        }),
      );
    }
    Future<Object?> attempt(TtsSession t) async {
      try {
        await t.open(timeout: timeout);
        return null;
      } catch (e) {
        return e;
      }
    }

    final [macError, sonioxError] = await Future.wait([
      attempt(mac),
      attempt(soniox),
    ]);
    _macUp = macError == null && !_wasRevoked;
    _sonioxUp = sonioxError == null;
    if (macError != null) note('连不上家里的 Mac（$macError），这次全部用 Soniox 合成');
    if (!_macUp && !_sonioxUp) throw sonioxError!;
  }

  @override
  String begin() {
    final id = 'f${++_next}';
    final s = _streams[id] = _Stream(id);
    if (_macUp) {
      s.on = mac;
      s.inner = mac.begin();
      s.timer = Timer(
        firstAudio,
        () => _giveUp(s, '${firstAudio.inSeconds} 秒没出声'),
      );
    } else {
      _toSoniox(s);
    }
    return id;
  }

  @override
  void text(String streamId, String text, {bool end = false}) {
    final s = _streams[streamId];
    if (s == null) return;
    s.text.write(text);
    if (end) s.ended = true;
    if (s.on != null) s.on!.text(s.inner!, text, end: end);
  }

  @override
  void cancel(String streamId) {
    final s = _streams[streamId];
    if (s?.on != null) s!.on!.cancel(s.inner!);
  }

  void _toSoniox(_Stream s) {
    if (!_sonioxUp) {
      _streams.remove(s.id);
      _emit(TtsEvent.error(s.id, null, 'connection', 'Soniox 语音合成没连上'));
      return;
    }
    s.on = soniox;
    s.inner = soniox.begin();
    if (s.text.isNotEmpty || s.ended) {
      soniox.text(s.inner!, s.text.toString(), end: s.ended);
    }
  }

  /// The Mac did not speak [s] in time: Soniox speaks it, unless the Mac's
  /// audio already went out.
  void _giveUp(_Stream s, String why) {
    s.timer?.cancel();
    if (s.on != mac || _streams[s.id] != s) return;
    if (s.heard) {
      _streams.remove(s.id);
      mac.cancel(s.inner!);
      _emit(TtsEvent.error(s.id, null, 'mac', 'Mac 合成中途$why'));
      return;
    }
    note('Mac 合成$why，这句改用 Soniox');
    mac.cancel(s.inner!);
    _toSoniox(s);
  }

  void _on(TtsSession from, TtsEvent e) {
    if (_closed) return;
    final inner = e.streamId;
    if (inner == null) {
      // The connection is gone.
      if (from == mac) {
        if (!_macUp) return;
        _macUp = false;
        note('家里的 Mac 断开（${e.message ?? ''}），后面全部用 Soniox 合成');
        for (final s in [..._streams.values.where((s) => s.on == mac)]) {
          _giveUp(s, '断开');
        }
      } else {
        _sonioxUp = false;
        for (final s in [..._streams.values.where((s) => s.on == soniox)]) {
          _streams.remove(s.id);
          _emit(TtsEvent.error(s.id, e.errorCode, e.errorType, e.message));
        }
        if (!_macUp) _emit(e);
      }
      return;
    }
    final s = _streams.values
        .where((s) => s.on == from && s.inner == inner)
        .firstOrNull;
    if (s == null) return;
    if (e.pcm != null) {
      if (from == mac && !s.heard) {
        s.timer?.cancel();
        s.timer = Timer(whole, () => _giveUp(s, '${whole.inSeconds} 秒没说完'));
      }
      s.heard = true;
      _emit(TtsEvent.audio(s.id, e.pcm!));
    } else if (e.ended) {
      s.timer?.cancel();
      _streams.remove(s.id);
      if (from == mac) {
        byMac++;
      } else {
        bySoniox++;
      }
      _emit(TtsEvent.ended(s.id));
    } else if (from == mac && e.errorType == 'unauthorized') {
      _revoked();
      _giveUp(s, '被拒绝（配对已撤销）');
    } else if (from == mac && !s.heard) {
      if (e.errorType == 'voice_not_found') {
        _macUp = false;
        note('Mac 上没有这个声音，后面全部用 Soniox 合成；在「合成声音」里重新录一次');
      }
      _giveUp(s, '出错（${e.errorType}）');
    } else {
      s.timer?.cancel();
      _streams.remove(s.id);
      _emit(TtsEvent.error(s.id, e.errorCode, e.errorType, e.message));
    }
  }

  void _emit(TtsEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final s in _streams.values) {
      s.timer?.cancel();
    }
    for (final sub in _subs) {
      await sub.cancel();
    }
    await Future.wait([mac.close(), soniox.close()]);
  }

  @override
  Future<void> dispose() async {
    await close();
    await Future.wait([mac.dispose(), soniox.dispose()]);
    await _events.close();
  }
}

class _Stream {
  _Stream(this.id);
  final String id;
  TtsSession? on;
  String? inner;
  final text = StringBuffer();
  bool ended = false;

  /// Some of its audio went out.
  bool heard = false;
  Timer? timer;
}
