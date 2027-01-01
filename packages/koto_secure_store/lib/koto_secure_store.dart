import 'package:flutter/services.dart';

class SecureStore {
  static const _channel = MethodChannel('koto_secure_store');

  static Future<String?> deviceModel() async {
    try { return await _channel.invokeMethod<String>('deviceModel'); }
    catch (_) { return null; }
  }

  static Future<bool> confirmOwner({required String reason}) async =>
      await _channel.invokeMethod<bool>('confirmOwner', {'reason': reason}) == true;
  static Future<void> copySensitive(String text, {int clearAfterSeconds = 60}) =>
      _channel.invokeMethod<void>('copySensitive', {'text': text, 'clearAfterSeconds': clearAfterSeconds});
  static Future<void> setSecureScreen(bool enabled) =>
      _channel.invokeMethod<void>('setSecureScreen', {'enabled': enabled});
  static Future<String?> scanQrCode() => _channel.invokeMethod<String>('scanQrCode');
  static Future<void> cancelScan() async {
    try { await _channel.invokeMethod<void>('cancelScan'); } on MissingPluginException {
      // Only Android implements cancellation of scanner preparation.
    }
  }
  static Future<void> openAppSettings() => _channel.invokeMethod<void>('openAppSettings');

  static Future<String?> read(String key) =>
      _channel.invokeMethod<String>('read', {'key': key});

  static Future<void> write(String key, String value) =>
      _channel.invokeMethod<void>('write', {'key': key, 'value': value});

  static Future<void> delete(String key) =>
      _channel.invokeMethod<void>('delete', {'key': key});
}
