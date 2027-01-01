import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_caption_bar/caption_bar.dart';
import 'package:koto_core/koto_core.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'engine.dart';
import 'native.dart';
import 'settings.dart';

/// KotoTalk Gateway Protocol v1 framing prefixes (binary WebSocket frames).
const int kGatewayFrameFar16k = 0x01; // Gateway -> iPhone: 16 kHz PCM16 mono
const int kGatewayFrameMic16k = 0x02; // iPhone -> Gateway: 16 kHz PCM16 mono
const int kGatewayFrameSpeak48k = 0x03; // iPhone -> Gateway: 48 kHz PCM16 mono

const int kDefaultGatewayPort = 8470;

Uint8List encodeGatewayFrame(int tag, Uint8List payload) {
  final out = Uint8List(payload.length + 1);
  out[0] = tag;
  out.setRange(1, out.length, payload);
  return out;
}

({int tag, Uint8List payload})? decodeGatewayFrame(Object? raw) {
  if (raw is! List<int> || raw.isEmpty) return null;
  final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
  return (tag: bytes[0], payload: Uint8List.sublistView(bytes, 1));
}

String generateGatewayToken() {
  const alphabet = '23456789ABCDEFGHJKLMNPQRSTUVWXYZ';
  final rng = Random.secure();
  return List.generate(6, (_) => alphabet[rng.nextInt(alphabet.length)]).join();
}

/// Lists non-loopback IPv4 addresses (Tailscale 100.x, LAN 192.168.x / 10.x)
/// so the user can copy the Pixel gateway address onto their iPhone.
Future<List<String>> localGatewayAddresses() async {
  try {
    final ifaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    final out = <String>[];
    for (final iface in ifaces) {
      for (final addr in iface.addresses) {
        if (!addr.isLoopback && !out.contains(addr.address)) {
          out.add(addr.address);
        }
      }
    }
    // Prefer Tailscale CGNAT (RFC 6598 100/8 block) first, then private LAN.
    out.sort((a, b) {
      final aTs = a.startsWith('100.') ? 0 : 1;
      final bTs = b.startsWith('100.') ? 0 : 1;
      return aTs != bTs ? aTs.compareTo(bTs) : a.compareTo(b);
    });
    return out;
  } catch (_) {
    return const [];
  }
}

/// Runs inside KotoTalk Android (e.g. Pixel 10a) to expose its Shizuku
/// bidirectional call-audio engine to an iPhone KotoTalk client over LAN /
/// Hotspot / Tailscale.
class PixelGatewayServer extends ChangeNotifier {
  PixelGatewayServer({
    required this.localEngine,
    required this.token,
    this.port = kDefaultGatewayPort,
    this.deviceName = 'Android 网关',
    void Function(String)? log,
  }) : _log = log ?? debugPrint;

  final CallEngine localEngine;
  final String token;
  final int port;
  final String deviceName;
  final void Function(String) _log;

  HttpServer? _server;
  WebSocket? _client;
  StreamSubscription<AudioBlock>? _audioSub;
  StreamSubscription<EngineStatus>? _statusSub;
  bool _engineActive = false;

  bool get running => _server != null;
  bool get clientConnected => _client != null;
  int get boundPort => _server?.port ?? port;
  String? lastError;
  List<String> addresses = const [];

  Future<String?> start() async {
    if (_server != null) return null;
    lastError = null;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
      addresses = await localGatewayAddresses();
      _server!.listen(_handleRequest, onError: (Object e) {
        lastError = '$e';
        notifyListeners();
      });
      _log('gateway-server: listening on :$boundPort (${addresses.join(", ")})');
      notifyListeners();
      return null;
    } catch (e) {
      lastError = '启动网关失败：$e';
      notifyListeners();
      return lastError;
    }
  }

  Future<void> stop() async {
    await _dropClient('网关已关闭');
    await _server?.close(force: true);
    _server = null;
    notifyListeners();
  }

  Future<void> _handleRequest(HttpRequest req) async {
    if (req.uri.path == '/health') {
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'ok': true,
          'gateway': 'pixel',
          'name': deviceName,
          'connected': clientConnected,
        }));
      await req.response.close();
      return;
    }
    if (req.uri.path != '/ws') {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final provided = req.uri.queryParameters['token'] ??
        req.headers.value('x-koto-token') ??
        '';
    if (token.isNotEmpty && provided != token) {
      req.response.statusCode = HttpStatus.unauthorized;
      req.response.write('invalid token');
      await req.response.close();
      return;
    }
    if (!WebSocketTransformer.isUpgradeRequest(req)) {
      req.response.statusCode = HttpStatus.badRequest;
      await req.response.close();
      return;
    }
    final ws = await WebSocketTransformer.upgrade(req);
    await _dropClient('新设备已接管网关');
    _client = ws;
    notifyListeners();
    _sendJson(ws, {
      'type': 'hello',
      'gateway': 'pixel',
      'name': deviceName,
      'ready': true,
      'sampleRate': 16000,
      'speechRate': speechRate,
    });
    ws.listen(
      (msg) => unawaited(_onClientMessage(ws, msg)),
      onDone: () => unawaited(_onClientClosed(ws)),
      onError: (_) => unawaited(_onClientClosed(ws)),
    );
  }

  Future<void> _onClientMessage(WebSocket ws, Object? msg) async {
    if (ws != _client) return;
    if (msg is String) {
      Map<String, dynamic> map;
      try {
        map = jsonDecode(msg) as Map<String, dynamic>;
      } catch (_) {
        return;
      }
      switch (map['type']) {
        case 'ping':
          _sendJson(ws, {'type': 'pong'});
        case 'start':
          await _startLocalBridge(ws, inject: map['inject'] != false);
        case 'stop':
          await _stopLocalBridge('${map['reason'] ?? '远端停止'}');
        case 'inject':
          if (_engineActive) {
            await localEngine.setInject(map['on'] == true);
          }
        case 'clear_speech':
          if (_engineActive) {
            await localEngine.clearSpeech();
          }
      }
      return;
    }
    final frame = decodeGatewayFrame(msg);
    if (frame == null || !_engineActive) return;
    if (frame.tag == kGatewayFrameSpeak48k) {
      await localEngine.speak(frame.payload);
    }
  }

  Future<void> _startLocalBridge(WebSocket ws, {required bool inject}) async {
    await _stopLocalBridge('重新开始');
    _audioSub = localEngine.audio.listen((b) {
      if (_client != ws) return;
      try {
        ws.add(encodeGatewayFrame(kGatewayFrameFar16k, b.far));
      } catch (_) {}
    });
    _statusSub = localEngine.status.listen((s) {
      if (_client != ws) return;
      _sendJson(ws, {
        'type': 'status',
        'running': s.running,
        'injecting': s.injecting,
        'output': s.outputName,
        'farOk': s.farOk,
        if (s.ended) 'ended': true,
        if (s.error != null) 'error': s.error,
      });
    });
    final refused = await localEngine.start();
    if (refused != null) {
      await _audioSub?.cancel();
      await _statusSub?.cancel();
      _audioSub = null;
      _statusSub = null;
      _sendJson(ws, {'type': 'start_error', 'reason': refused});
      return;
    }
    _engineActive = true;
    await localEngine.setInject(inject);
    _sendJson(ws, {'type': 'started', 'sampleRate': 16000, 'speechRate': speechRate});
  }

  Future<void> _stopLocalBridge(String reason) async {
    await _audioSub?.cancel();
    await _statusSub?.cancel();
    _audioSub = null;
    _statusSub = null;
    if (_engineActive) {
      _engineActive = false;
      await localEngine.stop(reason);
    }
  }

  Future<void> _onClientClosed(WebSocket ws) async {
    if (ws != _client) return;
    _client = null;
    await _stopLocalBridge('iPhone 断开连接');
    notifyListeners();
  }

  Future<void> _dropClient(String reason) async {
    final ws = _client;
    _client = null;
    await _stopLocalBridge(reason);
    if (ws != null) {
      try {
        _sendJson(ws, {'type': 'call_ended', 'reason': reason});
        await ws.close();
      } catch (_) {}
    }
  }

  void _sendJson(WebSocket ws, Map<String, Object?> data) {
    try {
      ws.add(jsonEncode(data));
    } catch (_) {}
  }

  @override
  void dispose() {
    unawaited(stop());
    super.dispose();
  }
}

/// Wraps the local [ChannelEngine] and seamlessly switches into **Remote
/// Gateway Mode** (connecting to either Pixel 10a or Mac mini over Tailscale /
/// LAN while driving native iOS CallKit + AirPods + Live Activity) whenever
/// [CallSettings.gatewayEnabled] is true.
class GatewaySwitchEngine implements CallEngine {
  GatewaySwitchEngine({
    required this.local,
    required this.settings,
    WebSocketChannel Function(Uri uri)? connect,
    void Function(String)? log,
  }) : _connect = connect ?? ((uri) => IOWebSocketChannel.connect(uri)),
       _log = log ?? debugPrint;

  final ChannelEngine local;
  final CallSettings settings;
  final WebSocketChannel Function(Uri uri) _connect;
  final void Function(String) _log;

  final _audioCtrl = StreamController<AudioBlock>.broadcast();
  final _statusCtrl = StreamController<EngineStatus>.broadcast();

  bool _remoteActive = false;
  WebSocketChannel? _ws;
  StreamSubscription<dynamic>? _wsSub;
  StreamSubscription<AudioBlock>? _localAudioSub;
  StreamSubscription<EngineStatus>? _localStatusSub;
  Uint8List _latestFar = Uint8List(3200);
  DateTime _lastFarAt = DateTime.fromMillisecondsSinceEpoch(0);
  String _gatewayName = '远端网关';
  bool _injecting = true;

  /// True when the active session is bridged through a remote Pixel / Mac
  /// gateway (dual-channel full-duplex mode on iOS!).
  bool get isRemoteGateway => _remoteActive;

  @override
  Stream<AudioBlock> get audio => _audioCtrl.stream;

  @override
  Stream<EngineStatus> get status => _statusCtrl.stream;

  Uri? _buildUri() {
    final host = settings.gatewayHost.trim();
    if (host.isEmpty) return null;
    final cleanHost = host
        .replaceFirst(RegExp(r'^wss?://'), '')
        .replaceFirst(RegExp(r'^https?://'), '')
        .replaceFirst(RegExp(r'/.*$'), '');
    final hasPort = cleanHost.contains(':');
    final authority = hasPort ? cleanHost : '$cleanHost:${settings.gatewayPort}';
    final token = settings.gatewayToken.trim();
    final scheme = host.startsWith('wss://') || host.startsWith('https://')
        ? 'wss'
        : 'ws';
    return Uri.parse(
      '$scheme://$authority/ws${token.isEmpty ? '' : '?token=${Uri.encodeQueryComponent(token)}'}',
    );
  }

  @override
  Future<String?> start({
    List<int> uids = const [],
    int micMode = 0,
    String captureMode = 'shizuku',
  }) async {
    await _teardown();
    if (!settings.gatewayEnabled) {
      _remoteActive = false;
      _localAudioSub = local.audio.listen(_audioCtrl.add);
      _localStatusSub = local.status.listen(_statusCtrl.add);
      final err = await local.start(
        uids: uids,
        micMode: micMode,
        captureMode: captureMode,
      );
      if (err != null) {
        await _localAudioSub?.cancel();
        await _localStatusSub?.cancel();
        _localAudioSub = null;
        _localStatusSub = null;
      }
      return err;
    }

    final uri = _buildUri();
    if (uri == null) return '请先在设置里填写 Mac mini 或 Pixel 网关地址。';

    final ready = Completer<String?>();
    try {
      final ws = _connect(uri);
      _ws = ws;
      await ws.ready.timeout(const Duration(seconds: 6));

      _wsSub = ws.stream.listen(
        (msg) {
          if (msg is String) {
            _handleControl(msg, ready);
          } else {
            final frame = decodeGatewayFrame(msg);
            if (frame != null && frame.tag == kGatewayFrameFar16k) {
              _latestFar = frame.payload;
              _lastFarAt = DateTime.now();
              if (settings.gatewayPlayFar) {
                unawaited(local.playFar(frame.payload));
              }
            }
          }
        },
        onError: (Object e) {
          if (!ready.isCompleted) {
            ready.complete('网关连接失败：$e');
          } else if (_remoteActive) {
            _statusCtrl.add(EngineStatus(ended: true, error: '网关已断开：$e'));
          }
        },
        onDone: () {
          if (!ready.isCompleted) {
            ready.complete('网关拒绝了连接（请检查地址与配对口令）');
          } else if (_remoteActive) {
            _statusCtrl.add(const EngineStatus(ended: true, error: '网关已断开'));
          }
        },
      );

      // Ask the gateway to start capturing call audio and wait for confirmation.
      ws.sink.add(jsonEncode({'type': 'start', 'inject': _injecting}));
      final err = await ready.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () => '连接网关超时（请确认 Tailscale / 局域网互通且网关已开启）',
      );
      if (err != null) {
        await _teardown();
        return err;
      }

      // Start local iOS CallKit + AirPods 16 kHz mic capture.
      await local.callKitStart('KotoTalk · $_gatewayName');
      final localErr = await local.start(
        uids: uids,
        micMode: micMode,
        captureMode: captureMode,
      );
      if (localErr != null) {
        await _teardown();
        return localErr;
      }

      _remoteActive = true;
      _localAudioSub = local.audio.listen((localBlock) {
        final now = DateTime.now();
        final far = now.difference(_lastFarAt).inMilliseconds <= 400
            ? _latestFar
            : Uint8List(localBlock.mic.length);
        // Align lengths cleanly to 100 ms (3200 B).
        final alignedFar = far.length == localBlock.mic.length
            ? far
            : Uint8List(localBlock.mic.length);
        _audioCtrl.add(AudioBlock(localBlock.mic, alignedFar));
        // If not injecting translated speech, forward raw mic to gateway so
        // the caller hears the user's natural voice via AirPods.
        if (!_injecting) {
          try {
            _ws?.sink.add(encodeGatewayFrame(kGatewayFrameMic16k, localBlock.mic));
          } catch (_) {}
        }
      });

      _statusCtrl.add(EngineStatus(
        running: true,
        injecting: _injecting,
        headset: true,
        outputName: '网关 · $_gatewayName',
        farOk: true,
      ));
      _log('gateway-client: connected to $_gatewayName ($uri)');
      return null;
    } catch (e) {
      await _teardown();
      return '无法连接到网关：$e';
    }
  }

  void _handleControl(String raw, Completer<String?> ready) {
    Map<String, dynamic> map;
    try {
      map = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    switch (map['type']) {
      case 'hello':
        _gatewayName = '${map['name'] ?? map['gateway'] ?? '远端网关'}';
      case 'started':
        if (!ready.isCompleted) ready.complete(null);
      case 'start_error':
        if (!ready.isCompleted) {
          ready.complete('${map['reason'] ?? '网关启动通话桥失败'}');
        }
      case 'status':
        _statusCtrl.add(EngineStatus(
          running: map['running'] != false,
          injecting: map['injecting'] == true,
          headset: true,
          outputName: '网关 · $_gatewayName',
          farOk: map['farOk'] != false,
          ended: map['ended'] == true,
          error: map['error'] as String?,
        ));
      case 'call_ended':
        _statusCtrl.add(EngineStatus(
          ended: true,
          error: map['reason'] as String?,
        ));
    }
  }

  @override
  Future<void> stop(String reason) async {
    if (_remoteActive) {
      try {
        _ws?.sink.add(jsonEncode({'type': 'stop', 'reason': reason}));
      } catch (_) {}
      await local.callKitEnd();
    }
    await local.stop(reason);
    await _teardown();
  }

  Future<void> _teardown() async {
    _remoteActive = false;
    await _localAudioSub?.cancel();
    await _localStatusSub?.cancel();
    await _wsSub?.cancel();
    _localAudioSub = null;
    _localStatusSub = null;
    _wsSub = null;
    try {
      await _ws?.sink.close();
    } catch (_) {}
    _ws = null;
  }

  @override
  Future<void> speak(Uint8List pcm) async {
    if (_remoteActive) {
      try {
        _ws?.sink.add(encodeGatewayFrame(kGatewayFrameSpeak48k, pcm));
      } catch (_) {}
      return;
    }
    await local.speak(pcm);
  }

  @override
  Future<void> clearSpeech() async {
    if (_remoteActive) {
      try {
        _ws?.sink.add(jsonEncode({'type': 'clear_speech'}));
      } catch (_) {}
      return;
    }
    await local.clearSpeech();
  }

  @override
  Future<void> setInject(bool on) async {
    _injecting = on;
    if (_remoteActive) {
      try {
        _ws?.sink.add(jsonEncode({'type': 'inject', 'on': on}));
      } catch (_) {}
      return;
    }
    await local.setInject(on);
  }

  @override
  Future<void> setMonitor(double volume) => local.setMonitor(volume);

  @override
  Future<String?> setApps(List<int> uids) =>
      _remoteActive ? Future.value(null) : local.setApps(uids);

  @override
  Future<void> monitor(Uint8List pcm) => local.monitor(pcm);

  @override
  Future<void> captions(String title, int from, List<CaptionLine> lines) =>
      local.captions(title, from, lines);

  @override
  Future<void> hideCaptions() => local.hideCaptions();

  @override
  Future<void> updateGlance(LiveGlanceSnapshot glance) =>
      local.updateGlance(glance);
}
