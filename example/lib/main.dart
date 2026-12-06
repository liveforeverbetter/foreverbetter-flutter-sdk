import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:open_wearables_health_sdk/health_data_type.dart';
import 'package:open_wearables_health_sdk/open_wearables_health_sdk.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

const String _apiHost = OpenWearablesHealthSdkConfig.defaultHost;

class OWColors {
  static const background = Color(0xFFFBF9F5);
  static const surface = Color(0xFFFFFFFF);
  static const surfaceLight = Color(0xFFF6F3EE);
  static const border = Color(0xFFE6E1D8);
  static const borderSubtle = Color(0xFFF0EDE7);
  static const textPrimary = Color(0xFF0E0E0E);
  static const textSecondary = Color(0xFF6B675F);
  static const textLabel = Color(0xFF4A4640);
  static const textMuted = Color(0xFF9B9790);
  static const textFooter = Color(0xFFB5B1A9);
  static const accent = Color(0xFFDF1E39);
  static const accentLight = Color(0xFFFF6A7C);
  static const success = Color(0xFF16A34A);
  static const error = Color(0xFFDF1E39);
  static const buttonBg = Color(0xFF0E0E0E);
  static const buttonText = Color(0xFFFBF9F5);
  static const buttonHover = Color(0xFF2A2A2A);
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await SentryFlutter.init((options) {
    options.dsn = 'https://3d912364254042549967f3560053f841@sentry.mntm.dev/109';
  }, appRunner: () => runApp(MyApp()));
}

// Simple in-memory logs (limited to 500 entries for performance)
final List<String> appLogs = [];
const int _maxLogEntries = 500;

// Notifier to trigger rebuilds when logs change (with throttling)
final logUpdateNotifier = ValueNotifier<int>(0);
DateTime _lastLogUpdate = DateTime.now();
bool _pendingUpdate = false;

void _addLog(String message) {
  appLogs.add(message);
  if (appLogs.length > _maxLogEntries) {
    appLogs.removeRange(0, appLogs.length - _maxLogEntries);
  }

  // Throttle UI updates to max 5 per second
  final now = DateTime.now();
  if (now.difference(_lastLogUpdate).inMilliseconds > 200) {
    _lastLogUpdate = now;
    logUpdateNotifier.value++;
    _pendingUpdate = false;
  } else if (!_pendingUpdate) {
    _pendingUpdate = true;
    Future.delayed(const Duration(milliseconds: 200), () {
      if (_pendingUpdate) {
        _lastLogUpdate = DateTime.now();
        logUpdateNotifier.value++;
        _pendingUpdate = false;
      }
    });
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'wellnizz',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.light,
        colorScheme: ColorScheme.fromSeed(
          seedColor: OWColors.accent,
          brightness: Brightness.light,
          surface: OWColors.background,
        ),
        scaffoldBackgroundColor: OWColors.background,
        appBarTheme: const AppBarTheme(
          backgroundColor: OWColors.background,
          elevation: 0,
          scrolledUnderElevation: 0,
          titleTextStyle: TextStyle(
            color: OWColors.textPrimary,
            fontSize: 34,
            fontWeight: FontWeight.bold,
            letterSpacing: -0.5,
          ),
        ),
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _emailController = TextEditingController();
  final _otpController = TextEditingController();

  bool _otpSent = false;

  bool _isLoading = false;
  String _statusMessage = '';

  bool _isSignedIn = false;
  bool _isAuthorized = false;
  bool _isSyncing = false;
  bool _agentSyncPrompted = false;

  // Sync days back selection
  int? _syncDaysBack; // null = full sync
  final _customDaysController = TextEditingController();
  bool _isCustomDays = false;

  // Provider selection (Android only)
  List<AvailableProvider> _availableProviders = [];
  String? _selectedProviderId;

  // Weekly Sunday health briefing notification
  bool _weeklyBriefingEnabled = false;
  String _weeklyBriefingTarget = 'dashboard'; // dashboard | claude | chatgpt

  @override
  void initState() {
    super.initState();
    _subscribeToNativeLogs();
    _autoConfigureOnStartup();
  }

  void _subscribeToNativeLogs() {
    MethodChannelOpenWearablesHealthSdk.logStream.listen((message) {
      final timestamp = DateTime.now().toIso8601String().split('T').last.split('.').first;
      _addLog('$timestamp $message');

      Sentry.addBreadcrumb(Breadcrumb(category: 'sdk.log', message: message, level: _sentryLevelFromLog(message)));
    });

    // Handle auth errors (401) - sign out and redirect to login
    MethodChannelOpenWearablesHealthSdk.authErrorStream.listen((error) {
      final statusCode = error['statusCode'];
      final message = error['message'] ?? 'Authentication error';
      _addLog('🔒 Auth error: $statusCode - $message');

      Sentry.captureEvent(
        SentryEvent(
          message: SentryMessage('Auth error: forced disconnect'),
          level: SentryLevel.error,
          tags: {'statusCode': '$statusCode'},
          contexts: Contexts()..['auth_error'] = error,
        ),
      );

      _handleAuthError();
    });
  }

  SentryLevel _sentryLevelFromLog(String message) {
    final lower = message.toLowerCase();
    if (lower.contains('error') || lower.contains('failed') || lower.contains('401')) {
      return SentryLevel.error;
    }
    if (lower.contains('warn') || lower.contains('retry') || lower.contains('rejected')) {
      return SentryLevel.warning;
    }
    return SentryLevel.info;
  }

  Future<void> _handleAuthError() async {
    Sentry.addBreadcrumb(
      Breadcrumb(category: 'auth', message: 'Signing out due to auth error', level: SentryLevel.warning),
    );

    try {
      await OpenWearablesHealthSdk.signOut();
    } catch (_) {}

    Sentry.configureScope((scope) => scope.setUser(null));

    if (mounted) {
      setState(() {
        _isSignedIn = false;
        _isAuthorized = false;
        _isSyncing = false;
        _statusMessage = 'Session expired - please sign in again';
      });
    }
  }

  @override
  void dispose() {
    _emailController.dispose();
    _otpController.dispose();
    _customDaysController.dispose();
    super.dispose();
  }

  Future<void> _autoConfigureOnStartup() async {
    setState(() => _isLoading = true);
    try {
      await OpenWearablesHealthSdk.setLogLevel(OWLogLevel.always);
      final credentials = await OpenWearablesHealthSdk.getStoredCredentials();
      final hasUserId = credentials['userId'] != null && (credentials['userId'] as String).isNotEmpty;
      final hasAccessToken =
          (credentials['accessToken'] != null && (credentials['accessToken'] as String).isNotEmpty) ||
          (credentials['apiKey'] != null && (credentials['apiKey'] as String).isNotEmpty);
      final wasSyncActive = credentials['isSyncActive'] == true;

      // Restore selected provider if stored
      final storedProvider = credentials['provider'] as String?;
      if (storedProvider != null) {
        setState(() => _selectedProviderId = storedProvider);
      }

      if (hasUserId && hasAccessToken && wasSyncActive) {
        await OpenWearablesHealthSdk.configure();
        _checkStatus();
        _setStatus('Session restored');
      }
      if (hasUserId && hasAccessToken) {
        await _loadWeeklyBriefingStatus();
        unawaited(_fulfillAgentSyncRequest());
      }

      if (Platform.isAndroid) {
        await _loadAvailableProviders();
        await OpenWearablesHealthSdk.setSyncNotification(
          title: 'wellnizz',
          text: 'Health sync in progress',
        );
        // Existing users who enabled background sync before READ_HEALTH_DATA_IN_BACKGROUND
        // was declared need one-time consent so WorkManager can read Garmin updates in the background.
        if (hasUserId && hasAccessToken && wasSyncActive) {
          final hasBg = await OpenWearablesHealthSdk.hasBackgroundReadPermission();
          if (!hasBg) {
            final granted = await OpenWearablesHealthSdk.requestBackgroundReadPermission();
            if (granted) {
              await OpenWearablesHealthSdk.startBackgroundSync(syncDaysBack: _syncDaysBack);
              _setStatus('Background sync upgraded for automatic updates');
            } else {
              _setStatus('Allow background access in Health Connect for automatic Garmin sync');
            }
          }
        }
      }
    } catch (e, stackTrace) {
      debugPrint('Auto-configure failed: $e');
      Sentry.captureException(e, stackTrace: stackTrace, hint: Hint.withMap({'operation': 'autoConfigureOnStartup'}));
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _loadAvailableProviders() async {
    try {
      final providers = await OpenWearablesHealthSdk.getAvailableProviders();
      setState(() {
        _availableProviders = providers;
        if (_selectedProviderId == null && providers.isNotEmpty) {
          _selectedProviderId = providers.first.id;
        }
      });
    } catch (e) {
      debugPrint('Failed to load providers: $e');
    }
  }

  Future<void> _selectProvider(String providerId) async {
    final provider = AndroidHealthProvider.fromId(providerId);
    if (provider == null) return;

    setState(() => _isLoading = true);
    try {
      await OpenWearablesHealthSdk.setProvider(provider);
      setState(() {
        _selectedProviderId = providerId;
        _isAuthorized = false;
      });
      _setStatus('Provider set to ${provider.displayName}');
    } catch (e, stackTrace) {
      _setStatus('Failed to set provider: $e');
      Sentry.captureException(
        e,
        stackTrace: stackTrace,
        hint: Hint.withMap({'operation': 'selectProvider', 'providerId': providerId}),
      );
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _sendOtp() async {
    final email = _emailController.text.trim();

    if (email.isEmpty) {
      _setStatus('Please enter your email');
      return;
    }

    setState(() => _isLoading = true);

    try {
      _setStatus('Sending sign-in code...');

      final startUrl = Uri.parse('$_apiHost/auth/otp/start');
      final response = await http.post(
        startUrl,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'email': email}),
      );

      if (response.statusCode != 200) {
        _setStatus('Could not send code (${response.statusCode}): ${response.body}');
        Sentry.captureEvent(
          SentryEvent(
            message: SentryMessage('OTP start failed'),
            level: SentryLevel.warning,
            tags: {'statusCode': '${response.statusCode}', 'host': _apiHost},
            contexts: Contexts()
              ..['response_details'] = {
                'body': response.body.length > 500 ? response.body.substring(0, 500) : response.body,
              },
          ),
        );
        return;
      }

      setState(() => _otpSent = true);
      _setStatus('Enter the 8-digit code emailed to $email');
    } catch (e, stackTrace) {
      _setStatus('Failed to send code: $e');
      Sentry.captureException(
        e,
        stackTrace: stackTrace,
        hint: Hint.withMap({'operation': 'sendOtp'}),
      );
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _verifyOtp() async {
    final email = _emailController.text.trim();
    final token = _otpController.text.trim();

    if (email.isEmpty || !RegExp(r'^\d{8}$').hasMatch(token)) {
      _setStatus('Please enter the 8-digit code');
      return;
    }

    setState(() => _isLoading = true);

    try {
      _setStatus('Verifying code...');

      final verifyUrl = Uri.parse('$_apiHost/auth/otp/verify');
      final response = await http.post(
        verifyUrl,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'email': email, 'token': token}),
      );

      if (response.statusCode != 200) {
        _setStatus('Verification failed (${response.statusCode}): ${response.body}');
        Sentry.captureEvent(
          SentryEvent(
            message: SentryMessage('OTP verify failed'),
            level: SentryLevel.warning,
            tags: {'statusCode': '${response.statusCode}', 'host': _apiHost},
            contexts: Contexts()
              ..['response_details'] = {
                'body': response.body.length > 500 ? response.body.substring(0, 500) : response.body,
              },
          ),
        );
        return;
      }

      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final accessToken = data['access_token'] as String?;
      final user = data['user'] as Map<String, dynamic>?;
      final userId = user?['id'] as String?;

      if (accessToken == null || userId == null) {
        _setStatus('Invalid response from server');
        return;
      }

      // The wellnizz API issues short-lived OTP sessions. Exchange this
      // one for a scoped durable mobile key so the SDK can sync in the
      // background without relying on the retired refresh-token flow.
      final keyResponse = await http.post(
        Uri.parse('$_apiHost/api-keys'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $accessToken',
        },
        body: jsonEncode({
          'name': 'wellnizz mobile key',
          'tier': 'free',
          'intended_use': 'mobile_sync',
          'enabled_endpoints': ['connections.sync'],
        }),
      );
      if (keyResponse.statusCode != 201) {
        _setStatus('Could not create secure mobile session (${keyResponse.statusCode})');
        return;
      }
      final mobileApiKey = (jsonDecode(keyResponse.body) as Map<String, dynamic>)['api_key'] as String?;
      if (mobileApiKey == null || mobileApiKey.isEmpty) {
        _setStatus('Invalid mobile session response from server');
        return;
      }

      // Configure SDK with the wellnizz host
      await OpenWearablesHealthSdk.configure();
      _checkStatus();

      // Sign in with the received credentials
      _setStatus('Signing in...');
      await OpenWearablesHealthSdk.signIn(userId: userId, apiKey: mobileApiKey);

      Sentry.configureScope((scope) => scope.setUser(SentryUser(id: userId)));
      setState(() => _otpSent = false);
      _otpController.clear();
      _setStatus('Connected successfully');
      _checkStatus();

      if (Platform.isAndroid) {
        await _loadAvailableProviders();
      }
      await _loadWeeklyBriefingStatus();
      unawaited(_fulfillAgentSyncRequest());
    } catch (e, stackTrace) {
      _setStatus('Connection failed: $e');
      Sentry.captureException(
        e,
        stackTrace: stackTrace,
        hint: Hint.withMap({'operation': 'verifyOtp'}),
      );
    } finally {
      setState(() => _isLoading = false);
    }
  }

  String _providerDisplayName(String id) {
    final match = _availableProviders.where((p) => p.id == id);
    if (match.isNotEmpty) return match.first.displayName;
    return AndroidHealthProvider.fromId(id)?.displayName ?? id;
  }

  void _checkStatus() {
    setState(() {
      _isSignedIn = OpenWearablesHealthSdk.isSignedIn;
      _isSyncing = OpenWearablesHealthSdk.isSyncActive;
      if (_isSyncing) _isAuthorized = true;
    });
  }

  void _setStatus(String message) {
    setState(() => _statusMessage = message);
    final log = '${DateTime.now().toIso8601String().split('T').last.split('.').first} $message';
    _addLog(log);
    debugPrint('[Demo] $message');
  }

  Future<void> _signOut() async {
    setState(() => _isLoading = true);
    try {
      await OpenWearablesHealthSdk.cancelWeeklyBriefingNotification();
      await OpenWearablesHealthSdk.signOut();
      Sentry.configureScope((scope) => scope.setUser(null));
      _setStatus('Signed out');
      _checkStatus();
      setState(() {
        _isAuthorized = false;
        _isSyncing = false;
        _weeklyBriefingEnabled = false;
        _otpSent = false;
        _otpController.clear();
      });
    } catch (e, stackTrace) {
      _setStatus('Error: $e');
      Sentry.captureException(e, stackTrace: stackTrace, hint: Hint.withMap({'operation': 'signOut'}));
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _fulfillAgentSyncRequest() async {
    if (!Platform.isAndroid || _agentSyncPrompted) return;
    try {
      final credentials = await OpenWearablesHealthSdk.getStoredCredentials();
      final userId = credentials['userId'] as String?;
      final apiKey = (credentials['apiKey'] as String?) ?? (credentials['accessToken'] as String?);
      if (userId == null || userId.isEmpty || apiKey == null || apiKey.isEmpty) return;
      final response = await http.get(
        Uri.parse('$_apiHost/api/v1/sdk/users/${Uri.encodeComponent(userId)}/sync-request'),
        headers: {'Authorization': 'Bearer $apiKey'},
      );
      if (!mounted || response.statusCode != 200 || _agentSyncPrompted) return;
      final body = jsonDecode(response.body);
      final deviceSync = body is Map<String, dynamic> ? body['device_sync'] : null;
      final status = deviceSync is Map<String, dynamic> ? deviceSync['status'] : null;
      if (status != 'waiting_for_phone') return;
      _agentSyncPrompted = true;
      _setStatus('Your agent asked to sync Health Connect');
      final authorized = await OpenWearablesHealthSdk.requestAuthorization(types: HealthDataType.values);
      if (!mounted) return;
      setState(() => _isAuthorized = authorized);
      if (!authorized) {
        _setStatus('Health Connect permission is needed before the phone can upload');
        return;
      }
      final started = await OpenWearablesHealthSdk.startBackgroundSync(syncDaysBack: _syncDaysBack);
      if (!mounted) return;
      setState(() => _isSyncing = started);
      _setStatus(started ? 'Uploading Health Connect after your approval' : 'Could not start the Health Connect upload');
    } catch (e, stackTrace) {
      debugPrint('Agent sync request check failed: $e');
      Sentry.captureException(
        e,
        stackTrace: stackTrace,
        hint: Hint.withMap({'operation': 'fulfillAgentSyncRequest'}),
      );
    }
  }

  Future<void> _requestAuthorization() async {
    setState(() => _isLoading = true);
    try {
      final authorized = await OpenWearablesHealthSdk.requestAuthorization(types: HealthDataType.values);
      setState(() => _isAuthorized = authorized);
      _setStatus(authorized ? 'Authorized' : 'Authorization denied');
      if (!authorized) {
        Sentry.captureEvent(
          SentryEvent(message: SentryMessage('Health authorization denied by user'), level: SentryLevel.warning),
        );
      }
    } on NotSignedInException {
      _setStatus('Sign in first');
    } catch (e, stackTrace) {
      _setStatus('Error: $e');
      Sentry.captureException(e, stackTrace: stackTrace, hint: Hint.withMap({'operation': 'requestAuthorization'}));
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _startBackgroundSync() async {
    setState(() => _isLoading = true);
    try {
      final label = _syncDaysBack != null ? 'last $_syncDaysBack days' : 'full history';
      final started = await OpenWearablesHealthSdk.startBackgroundSync(syncDaysBack: _syncDaysBack);
      setState(() => _isSyncing = started);
      _setStatus(started ? 'Sync started ($label)' : 'Could not start sync');
      if (!started) {
        Sentry.captureEvent(
          SentryEvent(
            message: SentryMessage('Background sync failed to start'),
            level: SentryLevel.warning,
            tags: {'syncDaysBack': '${_syncDaysBack ?? "full"}'},
          ),
        );
      }
    } on NotSignedInException {
      _setStatus('Sign in first');
    } catch (e, stackTrace) {
      _setStatus('Error: $e');
      Sentry.captureException(e, stackTrace: stackTrace, hint: Hint.withMap({'operation': 'startBackgroundSync'}));
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _stopBackgroundSync() async {
    setState(() => _isLoading = true);
    try {
      await OpenWearablesHealthSdk.stopBackgroundSync();
      setState(() => _isSyncing = false);
      _setStatus('Sync stopped');
    } catch (e, stackTrace) {
      _setStatus('Error: $e');
      Sentry.captureException(e, stackTrace: stackTrace, hint: Hint.withMap({'operation': 'stopBackgroundSync'}));
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _syncNow() async {
    setState(() => _isLoading = true);
    try {
      await OpenWearablesHealthSdk.syncNow();
      _setStatus('Sync triggered');
    } on NotSignedInException {
      _setStatus('Sign in first');
    } catch (e, stackTrace) {
      _setStatus('Error: $e');
      Sentry.captureException(e, stackTrace: stackTrace, hint: Hint.withMap({'operation': 'syncNow'}));
    } finally {
      setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            pinned: true,
            expandedHeight: 100,
            backgroundColor: OWColors.background,
            flexibleSpace: FlexibleSpaceBar(
              title: const WellnizzWordmark(fontSize: 20, markSize: 19),
              titlePadding: const EdgeInsets.only(left: 20, bottom: 16),
            ),
            actions: [
              CupertinoButton(
                padding: const EdgeInsets.all(12),
                child: const Icon(CupertinoIcons.doc_text, size: 24, color: OWColors.textSecondary),
                onPressed: () => Navigator.of(context).push(CupertinoPageRoute(builder: (c) => const LogsPage())),
              ),
            ],
          ),

          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildStatusCard(),
                  const SizedBox(height: 24),

                  if (!_isSignedIn) ...[
                    _buildLoginSection(),
                  ] else ...[
                    if (Platform.isAndroid && _availableProviders.isNotEmpty) ...[
                      _buildProviderSection(),
                      const SizedBox(height: 16),
                    ],
                    if (_isAuthorized && !_isSyncing) ...[_buildSyncRangeSection()],
                    _buildWeeklyBriefingSection(),
                    const SizedBox(height: 16),
                    _buildActionsSection(),
                  ],

                  if (_statusMessage.isNotEmpty) ...[const SizedBox(height: 24), _buildStatusMessage()],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusCard() {
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: OWColors.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: OWColors.border),
      ),
      child: Row(
        children: [
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: _isSyncing
                    ? [OWColors.success, OWColors.success.withValues(alpha: 0.7)]
                    : [OWColors.error, OWColors.error.withValues(alpha: 0.7)],
              ),
              boxShadow: [
                BoxShadow(
                  color: (_isSyncing ? OWColors.success : OWColors.error).withValues(alpha: 0.3),
                  blurRadius: 12,
                  spreadRadius: 2,
                ),
              ],
            ),
            child: Icon(
              _isSyncing ? CupertinoIcons.checkmark_alt : CupertinoIcons.xmark,
              color: Colors.white,
              size: 28,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _isSyncing ? 'Syncing Active' : 'Not Syncing',
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.3,
                    color: OWColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _isSignedIn
                      ? 'Connected${_selectedProviderId != null ? ' via ${_providerDisplayName(_selectedProviderId!)}' : ''}'
                      : 'Not connected',
                  style: const TextStyle(fontSize: 15, color: OWColors.textSecondary, letterSpacing: -0.2),
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          if (_isLoading) const CupertinoActivityIndicator(color: OWColors.accent),
        ],
      ),
    );
  }

  Widget _buildLoginSection() {
    return Container(
      decoration: BoxDecoration(
        color: OWColors.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: OWColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 20, 20, 12),
            child: Text(
              'CONNECT',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: OWColors.textMuted,
                letterSpacing: 0.5,
              ),
            ),
          ),
          _buildTextField(
            controller: _emailController,
            placeholder: 'Email',
            icon: CupertinoIcons.mail,
            keyboardType: TextInputType.emailAddress,
          ),
          if (_otpSent) ...[
            _buildDivider(),
            _buildTextField(
              controller: _otpController,
              placeholder: '8-digit code',
              icon: CupertinoIcons.lock,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              maxLength: 8,
            ),
          ],
          Padding(
            padding: const EdgeInsets.all(20),
            child: SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: _isLoading ? null : (_otpSent ? _verifyOtp : _sendOtp),
                style: ElevatedButton.styleFrom(
                  backgroundColor: OWColors.buttonBg,
                  foregroundColor: OWColors.buttonText,
                  disabledBackgroundColor: OWColors.buttonHover,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  elevation: 0,
                ),
                child: _isLoading
                    ? const SizedBox(
                        height: 20,
                        width: 20,
                        child: CircularProgressIndicator(strokeWidth: 2, color: OWColors.buttonText),
                      )
                    : Text(_otpSent ? 'Verify & Connect' : 'Send code',
                        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
              ),
            ),
          ),
          if (_otpSent && !_isLoading)
            Padding(
              padding: const EdgeInsets.only(left: 20, right: 20, bottom: 16),
              child: GestureDetector(
                onTap: () => setState(() {
                  _otpSent = false;
                  _otpController.clear();
                }),
                child: const Text(
                  'Use a different email',
                  style: TextStyle(fontSize: 14, color: OWColors.accent),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildTextField({
    required TextEditingController controller,
    required String placeholder,
    required IconData icon,
    bool obscureText = false,
    TextInputType? keyboardType,
    List<TextInputFormatter>? inputFormatters,
    int? maxLength,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      child: Row(
        children: [
          Icon(icon, color: OWColors.textMuted, size: 24),
          const SizedBox(width: 12),
          Expanded(
            child: CupertinoTextField(
              controller: controller,
              placeholder: placeholder,
              obscureText: obscureText,
              keyboardType: keyboardType,
              inputFormatters: inputFormatters,
              maxLength: maxLength,
              autocorrect: false,
              padding: EdgeInsets.zero,
              decoration: const BoxDecoration(),
              style: const TextStyle(fontSize: 17, color: OWColors.textPrimary),
              placeholderStyle: const TextStyle(fontSize: 17, color: OWColors.textMuted),
              cursorColor: OWColors.accent,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDivider() {
    return Padding(
      padding: const EdgeInsets.only(left: 56),
      child: Divider(height: 1, color: OWColors.border.withValues(alpha: 0.5)),
    );
  }

  Widget _buildProviderSection() {
    return Container(
      decoration: BoxDecoration(
        color: OWColors.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: OWColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 20, 20, 4),
            child: Text(
              'HEALTH PROVIDER',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: OWColors.textMuted,
                letterSpacing: 0.5,
              ),
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 0, 20, 12),
            child: Text(
              'Select where to read health data from',
              style: TextStyle(fontSize: 14, color: OWColors.textFooter),
            ),
          ),
          for (int i = 0; i < _availableProviders.length; i++) ...[
            if (i > 0)
              Padding(
                padding: const EdgeInsets.only(left: 64),
                child: Divider(height: 1, color: OWColors.border.withValues(alpha: 0.5)),
              ),
            _buildProviderOption(_availableProviders[i]),
          ],
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  Widget _buildProviderOption(AvailableProvider provider) {
    final isSelected = _selectedProviderId == provider.id;
    final iconData = provider.id == 'samsung' ? CupertinoIcons.device_phone_portrait : CupertinoIcons.heart_circle;

    return CupertinoButton(
      padding: EdgeInsets.zero,
      onPressed: _isLoading
          ? null
          : () {
              if (!isSelected) _selectProvider(provider.id);
            },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: (isSelected ? OWColors.accent : OWColors.textMuted).withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(iconData, color: isSelected ? OWColors.accent : OWColors.textMuted, size: 20),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    provider.displayName,
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w500,
                      color: isSelected ? OWColors.textPrimary : OWColors.textSecondary,
                      letterSpacing: -0.2,
                    ),
                  ),
                  Text(
                    provider.id == 'samsung' ? 'Samsung devices with Samsung Health' : 'Universal Android health hub',
                    style: const TextStyle(fontSize: 14, color: OWColors.textMuted, letterSpacing: -0.1),
                  ),
                ],
              ),
            ),
            AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: 24,
              height: 24,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: isSelected ? OWColors.accent : Colors.transparent,
                border: Border.all(color: isSelected ? OWColors.accent : OWColors.textFooter, width: 2),
              ),
              child: isSelected ? const Icon(Icons.check, size: 16, color: Colors.white) : null,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSyncRangeSection() {
    final presets = <({String label, int? days})>[
      (label: 'Full Sync', days: null),
      (label: '1 Day', days: 1),
      (label: '30 Days', days: 30),
      (label: '90 Days', days: 90),
      (label: '365 Days', days: 365),
    ];

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Container(
        decoration: BoxDecoration(
          color: OWColors.surface.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: OWColors.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 20, 20, 4),
              child: Text(
                'SYNC RANGE',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: OWColors.textMuted,
                  letterSpacing: 0.5,
                ),
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 0, 20, 12),
              child: Text(
                'How far back to sync health data',
                style: TextStyle(fontSize: 14, color: OWColors.textFooter),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final preset in presets)
                    _buildRangeChip(
                      label: preset.label,
                      isSelected: !_isCustomDays && _syncDaysBack == preset.days,
                      onTap: () => setState(() {
                        _syncDaysBack = preset.days;
                        _isCustomDays = false;
                      }),
                    ),
                  _buildRangeChip(
                    label: 'Custom',
                    isSelected: _isCustomDays,
                    onTap: () => setState(() {
                      _isCustomDays = true;
                      if (_customDaysController.text.isNotEmpty) {
                        _syncDaysBack = int.tryParse(_customDaysController.text);
                      }
                    }),
                  ),
                ],
              ),
            ),
            if (_isCustomDays)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
                child: Row(
                  children: [
                    const Icon(CupertinoIcons.number, color: OWColors.textMuted, size: 20),
                    const SizedBox(width: 12),
                    Expanded(
                      child: CupertinoTextField(
                        controller: _customDaysController,
                        placeholder: 'Number of days',
                        keyboardType: TextInputType.number,
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        decoration: const BoxDecoration(),
                        style: const TextStyle(fontSize: 17, color: OWColors.textPrimary),
                        placeholderStyle: const TextStyle(fontSize: 17, color: OWColors.textMuted),
                        cursorColor: OWColors.accent,
                        onChanged: (value) {
                          setState(() {
                            _syncDaysBack = int.tryParse(value);
                          });
                        },
                      ),
                    ),
                    if (_syncDaysBack != null && _isCustomDays)
                      Text('days', style: const TextStyle(fontSize: 15, color: OWColors.textSecondary)),
                  ],
                ),
              ),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }

  Widget _buildRangeChip({required String label, required bool isSelected, required VoidCallback onTap}) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: isSelected ? OWColors.accent : OWColors.surfaceLight,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: isSelected ? OWColors.accent : OWColors.border),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 14,
            fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
            color: isSelected ? Colors.white : OWColors.textSecondary,
          ),
        ),
      ),
    );
  }

  Future<void> _loadWeeklyBriefingStatus() async {
    try {
      final status = await OpenWearablesHealthSdk.getWeeklyBriefingNotificationStatus();
      if (!mounted) return;
      setState(() {
        _weeklyBriefingEnabled = status['enabled'] == true;
        final target = status['tapTarget'] as String?;
        if (target == 'dashboard' || target == 'claude' || target == 'chatgpt') {
          _weeklyBriefingTarget = target!;
        }
      });
    } catch (e) {
      debugPrint('Failed to load weekly briefing status: $e');
    }
  }

  Future<void> _toggleWeeklyBriefing(bool enabled) async {
    try {
      if (enabled) {
        final creds = await OpenWearablesHealthSdk.getStoredCredentials();
        final scheduled = await OpenWearablesHealthSdk.scheduleWeeklyBriefingNotification(
          host: (creds['host'] as String?) ?? _apiHost,
          userId: creds['userId'] as String?,
          apiKey: creds['apiKey'] as String?,
          tapTarget: _weeklyBriefingTarget,
        );
        if (!mounted) return;
        setState(() => _weeklyBriefingEnabled = scheduled);
        _setStatus(
          scheduled
              ? 'Sunday 9:00 AM briefing enabled (opens ${_weeklyBriefingTargetLabel(_weeklyBriefingTarget)})'
              : 'Allow notifications in Settings to enable weekly briefings',
        );
      } else {
        await OpenWearablesHealthSdk.cancelWeeklyBriefingNotification();
        if (!mounted) return;
        setState(() => _weeklyBriefingEnabled = false);
        _setStatus('Weekly briefing notifications paused');
      }
    } catch (e) {
      _setStatus('Could not update weekly briefing: $e');
    }
  }

  Future<void> _selectWeeklyBriefingTarget(String target) async {
    setState(() => _weeklyBriefingTarget = target);
    if (_weeklyBriefingEnabled) {
      await _toggleWeeklyBriefing(true);
    }
  }

  String _weeklyBriefingTargetLabel(String target) {
    return switch (target) {
      'claude' => 'Claude',
      'chatgpt' => 'ChatGPT',
      _ => 'Dashboard',
    };
  }

  Widget _buildWeeklyBriefingSection() {
    return Container(
      decoration: BoxDecoration(
        color: OWColors.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: OWColors.border),
      ),
      padding: const EdgeInsets.fromLTRB(20, 16, 16, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: const [
                    Text(
                      'WEEKLY SUNDAY BRIEFING',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: OWColors.textMuted,
                        letterSpacing: 0.5,
                      ),
                    ),
                    SizedBox(height: 4),
                    Text(
                      'Sunday 9:00 AM wearable & Biological Age summary',
                      style: TextStyle(fontSize: 14, color: OWColors.textSecondary),
                    ),
                  ],
                ),
              ),
              CupertinoSwitch(
                value: _weeklyBriefingEnabled,
                activeTrackColor: OWColors.accent,
                onChanged: _toggleWeeklyBriefing,
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Text(
            'Tap notification to open:',
            style: TextStyle(fontSize: 13, color: OWColors.textMuted),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final option in const [
                (id: 'dashboard', label: 'Dashboard'),
                (id: 'claude', label: 'Claude'),
                (id: 'chatgpt', label: 'ChatGPT'),
              ])
                _buildRangeChip(
                  label: option.label,
                  isSelected: _weeklyBriefingTarget == option.id,
                  onTap: () => _selectWeeklyBriefingTarget(option.id),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildActionsSection() {
    return Container(
      decoration: BoxDecoration(
        color: OWColors.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: OWColors.border),
      ),
      child: Column(
        children: [
          if (!_isAuthorized)
            _buildActionTile(
              icon: CupertinoIcons.heart,
              iconColor: OWColors.accent,
              title: 'Authorize Health',
              subtitle: 'Grant access to health data',
              onTap: _requestAuthorization,
            ),
          if (_isAuthorized) ...[
            _buildActionTile(
              icon: _isSyncing ? CupertinoIcons.pause : CupertinoIcons.play,
              iconColor: OWColors.success,
              title: _isSyncing ? 'Stop Sync' : 'Start Sync',
              subtitle: _isSyncing
                  ? 'Background sync is active'
                  : 'Sync ${_syncDaysBack != null ? 'last $_syncDaysBack days' : 'full history'}',
              onTap: _isSyncing ? _stopBackgroundSync : _startBackgroundSync,
            ),
            _buildDivider(),
            _buildActionTile(
              icon: CupertinoIcons.arrow_2_circlepath,
              iconColor: OWColors.accent,
              title: 'Sync Now',
              subtitle: 'Force an immediate sync',
              onTap: _syncNow,
            ),
          ],
          _buildDivider(),
          _buildActionTile(
            icon: CupertinoIcons.square_arrow_left,
            iconColor: OWColors.error,
            title: 'Disconnect',
            subtitle: 'Sign out and stop syncing',
            onTap: _signOut,
            destructive: true,
          ),
        ],
      ),
    );
  }

  Widget _buildActionTile({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    bool destructive = false,
  }) {
    return CupertinoButton(
      padding: EdgeInsets.zero,
      onPressed: _isLoading ? null : onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: iconColor.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, color: iconColor, size: 20),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w500,
                      color: destructive ? OWColors.error : OWColors.textPrimary,
                      letterSpacing: -0.2,
                    ),
                  ),
                  Text(subtitle, style: const TextStyle(fontSize: 14, color: OWColors.textMuted, letterSpacing: -0.1)),
                ],
              ),
            ),
            const Icon(CupertinoIcons.chevron_right, color: OWColors.textFooter, size: 20),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusMessage() {
    final isError = _statusMessage.toLowerCase().contains('error') || _statusMessage.toLowerCase().contains('failed');
    final statusColor = isError ? OWColors.error : OWColors.success;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: statusColor.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: statusColor.withValues(alpha: 0.25)),
      ),
      child: Row(
        children: [
          Icon(
            isError ? CupertinoIcons.exclamationmark_circle : CupertinoIcons.checkmark_circle,
            color: statusColor,
            size: 22,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              _statusMessage,
              style: TextStyle(fontSize: 15, color: statusColor, fontWeight: FontWeight.w500),
            ),
          ),
        ],
      ),
    );
  }
}

class LogsPage extends StatefulWidget {
  const LogsPage({super.key});

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  final _searchController = TextEditingController();
  final _scrollController = ScrollController();
  String _searchQuery = '';
  List<String> _cachedFilteredLogs = [];
  int _lastLogCount = 0;
  String _lastSearchQuery = '';

  @override
  void dispose() {
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  List<String> _getFilteredLogs() {
    // Cache filtered logs to avoid recomputing on every build
    if (_lastLogCount == appLogs.length && _lastSearchQuery == _searchQuery) {
      return _cachedFilteredLogs;
    }

    _lastLogCount = appLogs.length;
    _lastSearchQuery = _searchQuery;

    if (_searchQuery.isEmpty) {
      _cachedFilteredLogs = appLogs.reversed.toList();
    } else {
      final query = _searchQuery.toLowerCase();
      _cachedFilteredLogs = appLogs.reversed.where((log) => log.toLowerCase().contains(query)).toList();
    }
    return _cachedFilteredLogs;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: OWColors.background,
      appBar: AppBar(
        backgroundColor: OWColors.background,
        title: const Text(
          'Sync Logs',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: OWColors.textPrimary),
        ),
        leading: CupertinoButton(
          padding: EdgeInsets.zero,
          child: const Icon(CupertinoIcons.back, color: OWColors.accent),
          onPressed: () => Navigator.of(context).pop(),
        ),
        actions: [
          CupertinoButton(
            padding: const EdgeInsets.all(12),
            child: const Icon(CupertinoIcons.trash, color: OWColors.error),
            onPressed: () {
              appLogs.clear();
              _cachedFilteredLogs = [];
              _lastLogCount = 0;
              logUpdateNotifier.value++;
            },
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: CupertinoSearchTextField(
              controller: _searchController,
              placeholder: 'Search in logs...',
              onChanged: (value) => setState(() => _searchQuery = value),
              style: const TextStyle(color: OWColors.textPrimary),
              backgroundColor: OWColors.surface,
              placeholderStyle: const TextStyle(color: OWColors.textMuted),
              prefixIcon: const Icon(CupertinoIcons.search, color: OWColors.textMuted),
            ),
          ),
          Expanded(
            child: ValueListenableBuilder<int>(
              valueListenable: logUpdateNotifier,
              builder: (context, _, __) {
                final logs = _getFilteredLogs();

                if (appLogs.isEmpty) {
                  return Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(CupertinoIcons.doc_text, size: 48, color: OWColors.textFooter),
                        const SizedBox(height: 12),
                        const Text('No logs yet', style: TextStyle(fontSize: 17, color: OWColors.textMuted)),
                      ],
                    ),
                  );
                }

                if (logs.isEmpty) {
                  return Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(CupertinoIcons.search, size: 48, color: OWColors.textFooter),
                        const SizedBox(height: 12),
                        const Text('No results', style: TextStyle(fontSize: 17, color: OWColors.textMuted)),
                      ],
                    ),
                  );
                }

                return ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.all(16),
                  itemCount: logs.length,
                  addAutomaticKeepAlives: false,
                  addRepaintBoundaries: true,
                  itemBuilder: (context, index) {
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: _LogItem(log: logs[index]),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _LogItem extends StatelessWidget {
  final String log;

  const _LogItem({required this.log});

  @override
  Widget build(BuildContext context) {
    final Color dotColor;
    if (log.contains('❌')) {
      dotColor = OWColors.error;
    } else if (log.contains('✅')) {
      dotColor = OWColors.success;
    } else {
      dotColor = OWColors.textFooter;
    }

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: OWColors.surface,
        borderRadius: const BorderRadius.all(Radius.circular(10)),
        border: Border.all(color: OWColors.border.withValues(alpha: 0.5)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 8,
            height: 8,
            margin: const EdgeInsets.only(top: 6),
            decoration: BoxDecoration(shape: BoxShape.circle, color: dotColor),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              log,
              style: const TextStyle(fontSize: 13, fontFamily: 'Menlo', color: OWColors.textSecondary, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }
}

/// The wellnizz wordmark: the brand mark (three signal lines merging into one)
/// followed by "well" in ink and "nizz" in the brand red. Mirrors the website
/// wordmark (Mark.tsx + the two-tone text in the site header).
class WellnizzWordmark extends StatelessWidget {
  const WellnizzWordmark({super.key, this.fontSize = 20, this.markSize = 19});

  final double fontSize;
  final double markSize;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        CustomPaint(
          size: Size(markSize, markSize),
          painter: _WellnizzMarkPainter(),
        ),
        SizedBox(width: markSize * 0.42),
        Text.rich(
          TextSpan(
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.5,
              color: OWColors.textPrimary,
            ),
            children: const [
              TextSpan(text: 'well'),
              TextSpan(text: 'nizz', style: TextStyle(color: OWColors.accent)),
            ],
          ),
        ),
      ],
    );
  }
}

/// Renders the brand mark on the website's 24px stroke grid (see BRAND.md):
/// three signal lines (genetics, biomarkers, wearables) merging into one.
class _WellnizzMarkPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 24.0;
    final paint = Paint()
      ..color = OWColors.accent
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4 * scale
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    Offset p(double x, double y) => Offset(x * scale, y * scale);

    final path = Path()
      // M3 5 C9 5 9 12 13 12
      ..moveTo(p(3, 5).dx, p(3, 5).dy)
      ..cubicTo(p(9, 5).dx, p(9, 5).dy, p(9, 12).dx, p(9, 12).dy, p(13, 12).dx, p(13, 12).dy)
      // M3 12 H13
      ..moveTo(p(3, 12).dx, p(3, 12).dy)
      ..lineTo(p(13, 12).dx, p(13, 12).dy)
      // M3 19 C9 19 9 12 13 12
      ..moveTo(p(3, 19).dx, p(3, 19).dy)
      ..cubicTo(p(9, 19).dx, p(9, 19).dy, p(9, 12).dx, p(9, 12).dy, p(13, 12).dx, p(13, 12).dy)
      // M13 12 H21
      ..moveTo(p(13, 12).dx, p(13, 12).dy)
      ..lineTo(p(21, 12).dx, p(21, 12).dy);

    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_WellnizzMarkPainter oldDelegate) => false;
}
