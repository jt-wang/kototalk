import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

export 'live_glance.dart';

/// Exception raised when KotoCore returns `{"ok": false, "error": ...}`.
class KotoCoreException implements Exception {
  const KotoCoreException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'KotoCoreException($code): $message';
}

/// Progressive capability profiles matching `pkg/kotocore/capabilities.go`.
enum KotoProfile {
  l1Context('l1_context'),
  l2Live('l2_live'),
  l3CoAgency('l3_co_agency');

  const KotoProfile(this.wireName);
  final String wireName;
}

typedef _AbiVersionNative = Pointer<Utf8Char> Function();
typedef _AbiVersionDart = Pointer<Utf8Char> Function();

typedef _InvokeNative =
    Pointer<Utf8Char> Function(
      Pointer<Utf8Char> method,
      Pointer<Utf8Char> reqJson,
    );
typedef _InvokeDart =
    Pointer<Utf8Char> Function(
      Pointer<Utf8Char> method,
      Pointer<Utf8Char> reqJson,
    );

typedef _FreeNative = Void Function(Pointer<Utf8Char> ptr);
typedef _FreeDart = void Function(Pointer<Utf8Char> ptr);

/// Zero-dependency C char type (avoids `package:ffi` transitive dependency).
final class Utf8Char extends Opaque {}

/// Native C-ABI client for `libkotocore.{so,dylib,a}` (`include/kotocore.h`).
class NativeKotoCoreClient {
  NativeKotoCoreClient._(DynamicLibrary lib)
    : _abiVersion = lib
          .lookupFunction<_AbiVersionNative, _AbiVersionDart>(
            'kotocore_abi_version',
          ),
      _invoke = lib.lookupFunction<_InvokeNative, _InvokeDart>(
        'kotocore_invoke',
      ),
      _free = lib.lookupFunction<_FreeNative, _FreeDart>('kotocore_free');

  final _AbiVersionDart _abiVersion;
  final _InvokeDart _invoke;
  final _FreeDart _free;

  /// Opens `libkotocore` from an explicit path, `KOTOCORE_LIB_PATH`, or the
  /// platform's standard bundle/linker search path.
  static NativeKotoCoreClient? tryOpen({String? libraryPath}) {
    final candidates = <DynamicLibrary Function()>[
      if (libraryPath != null && libraryPath.isNotEmpty)
        () => DynamicLibrary.open(libraryPath),
      if ((Platform.environment['KOTOCORE_LIB_PATH'] ?? '').isNotEmpty)
        () => DynamicLibrary.open(Platform.environment['KOTOCORE_LIB_PATH']!),
      if (Platform.isIOS) () => DynamicLibrary.process(),
      if (Platform.isAndroid) () => DynamicLibrary.open('libkotocore.so'),
      if (Platform.isMacOS) ...[
        () => DynamicLibrary.open('libkotocore.dylib'),
        () => DynamicLibrary.open(
          '${File(Platform.resolvedExecutable).parent.parent.path}/Frameworks/libkotocore.dylib',
        ),
        () => DynamicLibrary.process(),
      ],
      if (Platform.isLinux) () => DynamicLibrary.open('libkotocore.so'),
    ];

    for (final open in candidates) {
      try {
        final lib = open();
        // Verify symbol presence before constructing.
        lib.lookup<NativeFunction<_AbiVersionNative>>('kotocore_abi_version');
        return NativeKotoCoreClient._(lib);
      } catch (_) {
        // Try next candidate.
      }
    }
    return null;
  }

  String abiInfoRaw() {
    final ptr = _abiVersion();
    try {
      return _readCString(ptr);
    } finally {
      _free(ptr);
    }
  }

  Map<String, Object?> abiInfo() =>
      (jsonDecode(abiInfoRaw()) as Map).cast<String, Object?>();

  /// Invokes any `kotocore/1` protocol method and returns the decoded `data` map.
  Map<String, Object?> invoke(
    String method, [
    Map<String, Object?> request = const {},
  ]) {
    final methodPtr = _allocCString(method);
    final reqPtr = _allocCString(jsonEncode(request));
    Pointer<Utf8Char> respPtr = nullptr;
    try {
      respPtr = _invoke(methodPtr, reqPtr);
      final raw = _readCString(respPtr);
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      if (decoded['ok'] != true) {
        final err = decoded['error'] as Map<String, dynamic>?;
        throw KotoCoreException(
          (err?['code'] as String?) ?? 'unknown_error',
          (err?['message'] as String?) ?? raw,
        );
      }
      final data = decoded['data'];
      if (data is Map<String, dynamic>) {
        return data.cast<String, Object?>();
      }
      return const {};
    } finally {
      _freeMalloc(methodPtr);
      _freeMalloc(reqPtr);
      if (respPtr != nullptr) {
        _free(respPtr);
      }
    }
  }

  // --- Typed convenience wrappers ---

  Map<String, Object?> stats() => invoke('runtime.stats');

  Map<String, Object?> capabilities() => invoke('runtime.capabilities');

  Map<String, Object?> setProfile(KotoProfile profile) =>
      invoke('runtime.set_capabilities', {'profile': profile.wireName});

  void reset() => invoke('runtime.reset');

  Map<String, Object?> createSession({
    String? id,
    String title = '',
    List<String> tags = const [],
    String? controlMode,
    Map<String, Object?> metadata = const {},
  }) => invoke('session.create', {
    if (id != null && id.isNotEmpty) 'id': id,
    if (title.isNotEmpty) 'title': title,
    if (tags.isNotEmpty) 'tags': tags,
    if (controlMode != null) 'control_mode': controlMode,
    if (metadata.isNotEmpty) 'metadata': metadata,
  });

  Map<String, Object?> endSession(String sessionId, {int? endedAtMs}) =>
      invoke('session.end', {
        'session_id': sessionId,
        if (endedAtMs != null) 'ended_at_ms': endedAtMs,
      });

  Map<String, Object?> getSession(
    String sessionId, {
    bool includePrivate = false,
  }) => invoke('session.get', {
    'session_id': sessionId,
    'include_private': includePrivate,
  });

  Map<String, Object?> snapshot(String sessionId) =>
      invoke('session.snapshot', {'session_id': sessionId});

  Map<String, Object?> upsertSegment({
    required String sessionId,
    String? id,
    String? source,
    String? speaker,
    int startMs = 0,
    int endMs = 0,
    required String text,
    String? lang,
    bool isFinal = true,
    Map<String, Object?> annotations = const {},
  }) => invoke('segment.upsert', {
    'session_id': sessionId,
    'segment': {
      if (id != null && id.isNotEmpty) 'id': id,
      if (source != null && source.isNotEmpty) 'source': source,
      if (speaker != null && speaker.isNotEmpty) 'speaker': speaker,
      'start_ms': startMs,
      'end_ms': endMs,
      'text': text,
      if (lang != null && lang.isNotEmpty) 'lang': lang,
      'final': isFinal,
      if (annotations.isNotEmpty) 'annotations': annotations,
    },
  });

  List<String> normalizeTags(Iterable<String> tags) {
    final data = invoke('tags.normalize', {'tags': tags.toList()});
    return ((data['tags'] as List?) ?? const []).whereType<String>().toList();
  }

  List<String> resolveScope(Map<String, Object?> scope) {
    final data = invoke('scope.resolve', scope);
    return ((data['session_ids'] as List?) ?? const [])
        .whereType<String>()
        .toList();
  }

  Map<String, Object?> querySessions({
    String? query,
    List<String>? sessionIds,
    List<String>? tags,
    List<String>? sources,
    int? limit,
    int? maxBytes,
  }) => invoke('session.query', {
    if (query != null && query.isNotEmpty) 'query': query,
    if (sessionIds != null && sessionIds.isNotEmpty) 'session_ids': sessionIds,
    if (tags != null && tags.isNotEmpty) 'tags': tags,
    if (sources != null && sources.isNotEmpty) 'sources': sources,
    if (limit != null) 'limit': limit,
    if (maxBytes != null) 'max_bytes': maxBytes,
  });

  Map<String, Object?> putArtifact({
    String? sessionId,
    List<String>? sessionIds,
    Map<String, Object?>? scope,
    required String kind,
    String mime = 'text/markdown',
    required String body,
    List<Map<String, Object?>> refs = const [],
  }) => invoke('artifact.put', {
    if (sessionId != null && sessionId.isNotEmpty) 'session_id': sessionId,
    if (sessionIds != null && sessionIds.isNotEmpty) 'session_ids': sessionIds,
    if (scope != null && scope.isNotEmpty) 'scope': scope,
    'kind': kind,
    'mime': mime,
    'body': body,
    if (refs.isNotEmpty) 'refs': refs,
  });

  Map<String, Object?> resolveRefs({
    String? sessionId,
    required List<Map<String, Object?>> refs,
  }) => invoke('artifact.resolve_refs', {
    if (sessionId != null && sessionId.isNotEmpty) 'session_id': sessionId,
    'refs': refs,
  });

  // --- L3 Co-Agency Policy ---

  Map<String, Object?> setControlMode(String sessionId, String mode) =>
      invoke('policy.set_control_mode', {
        'session_id': sessionId,
        'mode': mode,
      });

  Map<String, Object?> steer(String sessionId, String text, {int? atMs}) =>
      invoke('policy.steer', {
        'session_id': sessionId,
        'text': text,
        if (atMs != null) 'at_ms': atMs,
      });

  Map<String, Object?> proposeAction({
    required String sessionId,
    required String kind,
    Map<String, Object?> payload = const {},
    bool needsApproval = false,
    String? replacesId,
  }) => invoke('policy.propose_action', {
    'session_id': sessionId,
    'kind': kind,
    if (payload.isNotEmpty) 'payload': payload,
    'needs_approval': needsApproval,
    if (replacesId != null && replacesId.isNotEmpty) 'replaces_id': replacesId,
  });

  Map<String, Object?> decideAction({
    required String sessionId,
    required String actionId,
    required bool approve,
  }) => invoke('policy.decide_action', {
    'session_id': sessionId,
    'action_id': actionId,
    'approve': approve,
  });

  Map<String, Object?> interrupt(
    String sessionId, {
    String reason = 'human',
    String? actionId,
    int? spokenMs,
    String? spokenText,
  }) => invoke('policy.interrupt', {
    'session_id': sessionId,
    'reason': reason,
    if (actionId != null && actionId.isNotEmpty) 'action_id': actionId,
    if (spokenMs != null && spokenMs > 0) 'spoken_ms': spokenMs,
    if (spokenText != null && spokenText.isNotEmpty) 'spoken_text': spokenText,
  });

  // --- Durable Human <-> AI Threads (Global & Per-Session) ---

  Map<String, Object?> openThread({
    String? id,
    String? kind,
    String? title,
    String? sessionId,
    Map<String, Object?>? scope,
    bool forceNew = false,
  }) => invoke('thread.open', {
    if (id != null && id.isNotEmpty) 'id': id,
    if (kind != null && kind.isNotEmpty) 'kind': kind,
    if (title != null && title.isNotEmpty) 'title': title,
    if (sessionId != null && sessionId.isNotEmpty) 'session_id': sessionId,
    if (scope != null && scope.isNotEmpty) 'scope': scope,
    if (forceNew) 'force_new': true,
  });

  Map<String, Object?> getThread(String threadId) =>
      invoke('thread.get', {'thread_id': threadId});

  List<Map<String, Object?>> listThreads({
    String? sessionId,
    String? kind,
    int? limit,
  }) {
    final data = invoke('thread.list', {
      if (sessionId != null && sessionId.isNotEmpty) 'session_id': sessionId,
      if (kind != null && kind.isNotEmpty) 'kind': kind,
      if (limit != null) 'limit': limit,
    });
    return ((data['threads'] as List?) ?? const [])
        .whereType<Map>()
        .map((m) => m.cast<String, Object?>())
        .toList();
  }

  Map<String, Object?> appendThreadTurn({
    required String threadId,
    required String role,
    required String text,
    String? reasoning,
    List<Map<String, Object?>> refs = const [],
    bool isError = false,
    int? atMs,
  }) => invoke('thread.append', {
    'thread_id': threadId,
    'role': role,
    'text': text,
    if (reasoning != null && reasoning.isNotEmpty) 'reasoning': reasoning,
    if (refs.isNotEmpty) 'refs': refs,
    if (isError) 'is_error': true,
    if (atMs != null && atMs > 0) 'at_ms': atMs,
  });

  Map<String, Object?> setThreadDraft(
    String threadId,
    String draft, {
    Map<String, Object?>? scope,
  }) => invoke('thread.set_draft', {
    'thread_id': threadId,
    'draft': draft,
    if (scope != null && scope.isNotEmpty) 'scope': scope,
  });

  Map<String, Object?> setThreadStatus(String threadId, String status) =>
      invoke('thread.set_status', {'thread_id': threadId, 'status': status});

  Map<String, Object?> clearThread(String threadId) =>
      invoke('thread.clear', {'thread_id': threadId});

  // --- Decoupled Speaker Roster & Media Lifecycle ---

  Map<String, Object?> suggestSpeaker({
    required String sessionId,
    required String speakerId,
    required String suggestedName,
    double? confidence,
    Map<String, Object?>? evidenceRef,
  }) => invoke('speaker.suggest', {
    'session_id': sessionId,
    'speaker_id': speakerId,
    'suggested_name': suggestedName,
    if (confidence != null) 'confidence': confidence,
    if (evidenceRef != null && evidenceRef.isNotEmpty) 'evidence_ref': evidenceRef,
  });

  Map<String, Object?> bindSpeaker({
    required String sessionId,
    required String speakerId,
    required String displayName,
    bool confirmed = true,
    bool remember = false,
  }) => invoke('speaker.bind', {
    'session_id': sessionId,
    'speaker_id': speakerId,
    'display_name': displayName,
    'confirmed': confirmed,
    if (remember) 'remember': true,
  });

  Map<String, Object?> setAudioStatus({
    required String sessionId,
    required String status,
    int? bytesFreed,
  }) => invoke('session.audio_status', {
    'session_id': sessionId,
    'status': status,
    if (bytesFreed != null && bytesFreed > 0) 'bytes_freed': bytesFreed,
  });

  // --- MCP ---

  Map<String, Object?> handleMcpRpc(Map<String, Object?> rpcRequest) =>
      invoke('mcp.handle_rpc', rpcRequest);

  Map<String, Object?> callRemoteMcp({
    required String endpoint,
    required String method,
    Map<String, Object?>? params,
    Map<String, String>? headers,
    String? sessionId,
    int? timeoutMs,
  }) => invoke('mcp.call_remote', {
    'endpoint': endpoint,
    'method': method,
    if (params != null) 'params': params,
    if (headers != null && headers.isNotEmpty) 'headers': headers,
    if (sessionId != null && sessionId.isNotEmpty) 'session_id': sessionId,
    if (timeoutMs != null) 'timeout_ms': timeoutMs,
  });
}

/// Process-wide singleton for apps embedding `libkotocore`.
class KotoCoreRuntime {
  KotoCoreRuntime._();

  static NativeKotoCoreClient? _native;
  static bool _attempted = false;

  static NativeKotoCoreClient? get nativeOrNull {
    if (!_attempted) {
      _attempted = true;
      _native = NativeKotoCoreClient.tryOpen();
    }
    return _native;
  }

  static bool get isNative => nativeOrNull != null;

  static String get statusLabel {
    final n = nativeOrNull;
    if (n == null) return 'KotoCore fallback (dart)';
    final info = n.abiInfo();
    return 'KotoCore ${info['backend']} (${info['abi']} v${info['version']})';
  }

  /// Configures the host app's capability profile when native KotoCore is active.
  static void configureProfile(KotoProfile profile) {
    nativeOrNull?.setProfile(profile);
  }

  /// Overrides or resets the singleton (for unit tests).
  static void overrideNative(NativeKotoCoreClient? client) {
    _attempted = true;
    _native = client;
  }
}

// --- Zero-dependency libc malloc/free C-string helpers ---

final DynamicLibrary _libc = DynamicLibrary.process();

final Pointer<Uint8> Function(int size) _malloc = _libc
    .lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>(
      'malloc',
    );

final void Function(Pointer<Uint8> ptr) _cFree = _libc
    .lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>(
      'free',
    );

Pointer<Utf8Char> _allocCString(String value) {
  final bytes = utf8.encode(value);
  final ptr = _malloc(bytes.length + 1);
  if (ptr == nullptr) {
    throw StateError('malloc failed for ${bytes.length + 1} bytes');
  }
  ptr.asTypedList(bytes.length).setAll(0, bytes);
  ptr[bytes.length] = 0;
  return ptr.cast<Utf8Char>();
}

void _freeMalloc(Pointer<Utf8Char> ptr) {
  if (ptr != nullptr) {
    _cFree(ptr.cast<Uint8>());
  }
}

String _readCString(Pointer<Utf8Char> ptr) {
  if (ptr == nullptr) return '';
  final bytes = ptr.cast<Uint8>();
  var len = 0;
  while (bytes[len] != 0) {
    len++;
  }
  return utf8.decode(bytes.asTypedList(len));
}
