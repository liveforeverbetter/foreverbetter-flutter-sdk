import 'dart:async';

import 'package:flutter/services.dart';

import 'open_wearables_health_sdk_platform_interface.dart';
import 'src/exceptions.dart';

/// MethodChannel-based implementation of the OpenWearablesHealthSdk platform interface.
class MethodChannelOpenWearablesHealthSdk extends OpenWearablesHealthSdkPlatform {
  static const MethodChannel _channel = MethodChannel('open_wearables_health_sdk');
  static const EventChannel _logChannel = EventChannel('open_wearables_health_sdk/logs');
  static const EventChannel _authErrorChannel = EventChannel('open_wearables_health_sdk/auth_errors');

  static final StreamController<String> _logController = _createLogController();
  static final StreamController<Map<String, dynamic>> _authErrorController = _createAuthErrorController();

  static StreamController<String> _createLogController() {
    final controller = StreamController<String>.broadcast();
    _logChannel.receiveBroadcastStream().listen(
      (event) => controller.add(event.toString()),
      onError: (error) => controller.addError(error),
    );
    return controller;
  }

  static StreamController<Map<String, dynamic>> _createAuthErrorController() {
    final controller = StreamController<Map<String, dynamic>>.broadcast();
    _authErrorChannel.receiveBroadcastStream().listen(
      (event) {
        if (event is Map) {
          controller.add(Map<String, dynamic>.from(event));
        } else {
          controller.add({'statusCode': 401, 'message': 'Authentication error'});
        }
      },
      onError: (error) => controller.addError(error),
    );
    return controller;
  }

  /// Stream of log messages from the native SDK.
  /// Multiple listeners can subscribe simultaneously.
  static Stream<String> get logStream => _logController.stream;

  /// Stream of authentication errors (e.g., 401 Unauthorized).
  /// Multiple listeners can subscribe simultaneously.
  static Stream<Map<String, dynamic>> get authErrorStream => _authErrorController.stream;

  @override
  Future<bool> configure({required String host}) async {
    await _channel.invokeMethod<void>('configure', {
      'host': host,
    });

    // Check if sync was auto-restored by querying isSyncActive
    final isSyncActive = await _channel.invokeMethod<bool>('isSyncActive');
    return isSyncActive == true;
  }

  @override
  Future<void> signIn({
    required String userId,
    String? accessToken,
    String? refreshToken,
    String? apiKey,
  }) async {
    try {
      await _channel.invokeMethod<void>('signIn', {
        'userId': userId,
        if (accessToken != null) 'accessToken': accessToken,
        if (refreshToken != null) 'refreshToken': refreshToken,
        if (apiKey != null) 'apiKey': apiKey,
      });
    } on PlatformException catch (e) {
      throw SignInException(e.message ?? 'Sign-in failed', statusCode: int.tryParse(e.code));
    }
  }

  @override
  Future<void> signOut() async {
    await _channel.invokeMethod<void>('signOut');
  }

  @override
  Future<void> updateTokens({
    required String accessToken,
    String? refreshToken,
  }) async {
    await _channel.invokeMethod<void>('updateTokens', {
      'accessToken': accessToken,
      if (refreshToken != null) 'refreshToken': refreshToken,
    });
  }

  @override
  Future<String?> restoreSession() async {
    final result = await _channel.invokeMethod<String?>('restoreSession');
    return result;
  }

  @override
  Future<bool> requestAuthorization({required List<String> types}) async {
    final result = await _channel.invokeMethod<bool>('requestAuthorization', {'types': types});
    return result == true;
  }

  @override
  Future<bool> startBackgroundSync({int? syncDaysBack}) async {
    final result = await _channel.invokeMethod<bool>('startBackgroundSync', {
      if (syncDaysBack != null) 'syncDaysBack': syncDaysBack,
    });
    return result == true;
  }

  @override
  Future<void> syncNow() async {
    await _channel.invokeMethod<void>('syncNow');
  }

  @override
  Future<void> stopBackgroundSync() async {
    await _channel.invokeMethod<void>('stopBackgroundSync');
  }

  @override
  Future<void> resetAnchors() async {
    await _channel.invokeMethod<void>('resetAnchors');
  }

  @override
  Future<Map<String, dynamic>> getStoredCredentials() async {
    final result = await _channel.invokeMethod<Map<Object?, Object?>>('getStoredCredentials');
    if (result == null) return {};
    return result.map((key, value) => MapEntry(key as String, value));
  }

  @override
  Future<Map<String, dynamic>> getSyncStatus() async {
    final result = await _channel.invokeMethod<Map<Object?, Object?>>('getSyncStatus');
    if (result == null) return {};
    return result.map((key, value) => MapEntry(key as String, value));
  }

  @override
  Future<void> resumeSync() async {
    await _channel.invokeMethod<void>('resumeSync');
  }

  @override
  Future<void> clearSyncSession() async {
    await _channel.invokeMethod<void>('clearSyncSession');
  }

  @override
  Future<void> setProvider({required String providerId}) async {
    await _channel.invokeMethod<void>('setProvider', {
      'provider': providerId,
    });
  }

  @override
  Future<List<Map<String, dynamic>>> getAvailableProviders() async {
    final result = await _channel.invokeMethod<List<Object?>>('getAvailableProviders');
    if (result == null) return [];
    return result
        .whereType<Map<Object?, Object?>>()
        .map((map) => map.map((key, value) => MapEntry(key as String, value)))
        .toList();
  }

  @override
  Future<void> setSyncNotification({String? title, String? text}) async {
    await _channel.invokeMethod<void>('setSyncNotification', {
      if (title != null) 'title': title,
      if (text != null) 'text': text,
    });
  }

  @override
  Future<bool> hasBackgroundReadPermission() async {
    final result = await _channel.invokeMethod<bool>('hasBackgroundReadPermission');
    return result == true;
  }

  @override
  Future<bool> requestBackgroundReadPermission() async {
    final result = await _channel.invokeMethod<bool>('requestBackgroundReadPermission');
    return result == true;
  }

  @override
  Future<bool> scheduleWeeklyBriefingNotification({
    String? host,
    String? userId,
    String? apiKey,
    String tapTarget = 'dashboard',
    int weekday = 1,
    int hour = 9,
    int minute = 0,
  }) async {
    final result = await _channel.invokeMethod<bool>('scheduleWeeklyBriefingNotification', {
      if (host != null) 'host': host,
      if (userId != null) 'userId': userId,
      if (apiKey != null) 'apiKey': apiKey,
      'tapTarget': tapTarget,
      'weekday': weekday,
      'hour': hour,
      'minute': minute,
    });
    return result == true;
  }

  @override
  Future<void> cancelWeeklyBriefingNotification() async {
    await _channel.invokeMethod<void>('cancelWeeklyBriefingNotification');
  }

  @override
  Future<Map<String, dynamic>> getWeeklyBriefingNotificationStatus() async {
    final result = await _channel.invokeMethod<Map<Object?, Object?>>('getWeeklyBriefingNotificationStatus');
    if (result == null) {
      return const {'enabled': false, 'tapTarget': 'dashboard', 'weekday': 1, 'hour': 9, 'minute': 0};
    }
    return result.map((key, value) => MapEntry(key as String, value));
  }

  @override
  Future<void> setLogLevel({required String level}) async {
    await _channel.invokeMethod<void>('setLogLevel', {'level': level});
  }
}
