import 'dart:async';

/// Pure-local, zero-server multi-device handoff policy for exclusive hardware
/// links (e.g. BLE recorder shared across iPhone, Android, and macOS).
///
/// Design:
/// - When the app goes to background AND no critical task is active (recording,
///   downloading, exporting, binding), wait [idleYieldDelay] (default 15s),
///   then yield the link so another bound device can claim it automatically.
/// - While a critical task is active, NEVER yield in the background. Once the
///   task finishes, call [notifyTaskIdle] to start the idle yield countdown.
/// - When the app returns to foreground, cancel any pending yield timer, clear
///   the yielded flag, and request an automatic reclaim if permitted.
class MultiDeviceHandoffCoordinator {
  MultiDeviceHandoffCoordinator({
    bool autoYieldEnabled = true,
    this.idleYieldDelay = const Duration(seconds: 15),
    required this.isConnected,
    required this.isBusy,
    required this.canAutoReclaim,
    required this.onYield,
    required this.onReclaim,
    this.onStateChanged,
    this.onLog,
  }) : _enabled = autoYieldEnabled;

  Duration idleYieldDelay;
  final bool Function() isConnected;
  final bool Function() isBusy;
  final bool Function() canAutoReclaim;
  final FutureOr<void> Function() onYield;
  final FutureOr<void> Function() onReclaim;
  final void Function()? onStateChanged;
  final void Function(String message)? onLog;

  bool _enabled;
  bool _backgrounded = false;
  bool _yieldedForBackground = false;
  bool _disposed = false;
  Timer? _idleYieldTimer;

  bool get autoYieldEnabled => _enabled;
  bool get isBackgrounded => _backgrounded;
  bool get yieldedForOtherDevices => _yieldedForBackground;
  bool get hasPendingYield => _idleYieldTimer?.isActive == true;

  void handleLifecycle({required bool backgrounded}) {
    if (_disposed) return;
    _backgrounded = backgrounded;
    if (!backgrounded) {
      _cancelTimer();
      final wasYielded = _yieldedForBackground;
      if (wasYielded) {
        _yieldedForBackground = false;
        onLog?.call('[MultiDevice] foreground resumed; reclaiming recorder');
      }
      onStateChanged?.call();
      if (!isConnected() && canAutoReclaim()) {
        unawaited(Future.sync(onReclaim));
      }
      return;
    }
    _scheduleIdleBackgroundYield();
  }

  /// Re-evaluates whether a backgrounded device is now idle and can yield.
  void notifyTaskIdle() {
    if (_disposed || !_backgrounded) return;
    _scheduleIdleBackgroundYield();
  }

  /// Cancels any queued background yield timer without altering yielded state.
  void cancelPendingYield() {
    _cancelTimer();
  }

  /// Clears yielded state when the user explicitly reconnects or toggles policy.
  void clearYielded() {
    _cancelTimer();
    if (!_yieldedForBackground) return;
    _yieldedForBackground = false;
    onStateChanged?.call();
  }

  void setAutoYieldEnabled(bool enabled) {
    if (_disposed) return;
    _enabled = enabled;
    if (!enabled) {
      _cancelTimer();
      _yieldedForBackground = false;
    } else if (_backgrounded) {
      _scheduleIdleBackgroundYield();
    }
    onStateChanged?.call();
  }

  void _scheduleIdleBackgroundYield() {
    if (_disposed || !_backgrounded || !_enabled || !isConnected()) {
      _cancelTimer();
      return;
    }
    if (isBusy()) {
      _cancelTimer();
      return;
    }
    if (_idleYieldTimer?.isActive == true) return;
    _idleYieldTimer = Timer(idleYieldDelay, () {
      _idleYieldTimer = null;
      if (_disposed || !_backgrounded || !_enabled || !isConnected() || isBusy()) {
        return;
      }
      _yieldedForBackground = true;
      onLog?.call(
        '[MultiDevice] yielded idle BLE in background for other devices',
      );
      onStateChanged?.call();
      unawaited(Future.sync(onYield));
    });
  }

  void _cancelTimer() {
    _idleYieldTimer?.cancel();
    _idleYieldTimer = null;
  }

  void dispose() {
    _disposed = true;
    _cancelTimer();
  }
}
