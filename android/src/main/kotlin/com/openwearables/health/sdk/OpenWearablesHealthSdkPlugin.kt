package com.openwearables.health.sdk

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import androidx.health.connect.client.HealthConnectClient
import androidx.health.connect.client.HealthConnectFeatures
import androidx.health.connect.client.PermissionController
import androidx.health.connect.client.permission.HealthPermission
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import java.util.Calendar
import java.util.concurrent.TimeUnit
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import kotlinx.coroutines.*

/**
 * Flutter plugin that wraps [OpenWearablesHealthSDK].
 * All health data logic lives in the native Android SDK; this class
 * only translates MethodChannel calls into SDK API calls.
 */
class OpenWearablesHealthSdkPlugin : FlutterPlugin, MethodCallHandler, ActivityAware, EventChannel.StreamHandler, DefaultLifecycleObserver {

    companion object {
        private const val TAG = "OpenWearablesHealthSdk"
        private const val CHANNEL_NAME = "open_wearables_health_sdk"
        private const val LOG_CHANNEL_NAME = "open_wearables_health_sdk/logs"
        private const val AUTH_ERROR_CHANNEL_NAME = "open_wearables_health_sdk/auth_errors"
    }

    private lateinit var methodChannel: MethodChannel
    private lateinit var logChannel: EventChannel
    private lateinit var authErrorChannel: EventChannel
    private var logEventSink: EventChannel.EventSink? = null
    private var authErrorEventSink: EventChannel.EventSink? = null

    private var sdk: OpenWearablesHealthSDK? = null
    private lateinit var applicationContext: android.content.Context
    private var selectedProviderId = "google"
    private var historyPermissionLauncher: ActivityResultLauncher<Set<String>>? = null
    private var pendingHistoryPermissionResult: CompletableDeferred<Set<String>>? = null
    private var historyPermissionLauncherRegistered = false
    private var notificationPermissionLauncher: ActivityResultLauncher<String>? = null
    private var pendingNotificationPermissionResult: CompletableDeferred<Boolean>? = null
    private var notificationPermissionLauncherRegistered = false
    private var lifecycleObserverRegistered = false
    private var lastForegroundCatchupMs: Long = 0L
    private val scope = CoroutineScope(Dispatchers.Main + SupervisorJob())

    // -----------------------------------------------------------------------
    // FlutterPlugin
    // -----------------------------------------------------------------------

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        val context = flutterPluginBinding.applicationContext
        applicationContext = context
        sdk = OpenWearablesHealthSDK.initialize(context)

        sdk?.logListener = { message ->
            android.os.Handler(android.os.Looper.getMainLooper()).post {
                logEventSink?.success(message)
            }
        }
        sdk?.authErrorListener = { statusCode, message ->
            android.os.Handler(android.os.Looper.getMainLooper()).post {
                authErrorEventSink?.success(mapOf("statusCode" to statusCode, "message" to message))
            }
        }

        methodChannel = MethodChannel(flutterPluginBinding.binaryMessenger, CHANNEL_NAME)
        methodChannel.setMethodCallHandler(this)

        logChannel = EventChannel(flutterPluginBinding.binaryMessenger, LOG_CHANNEL_NAME)
        logChannel.setStreamHandler(this)

        authErrorChannel = EventChannel(flutterPluginBinding.binaryMessenger, AUTH_ERROR_CHANNEL_NAME)
        authErrorChannel.setStreamHandler(AuthErrorStreamHandler())

        registerLifecycleObserver()
        Log.d(TAG, "Plugin attached to engine")
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methodChannel.setMethodCallHandler(null)
        logChannel.setStreamHandler(null)
        authErrorChannel.setStreamHandler(null)
        sdk?.destroy()
        unregisterHistoryPermissionLauncher()
        unregisterLifecycleObserver()
        scope.cancel()
        sdk = null
        Log.d(TAG, "Plugin detached from engine")
    }

    // Auth Error Stream Handler
    private inner class AuthErrorStreamHandler : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink?) { authErrorEventSink = events }
        override fun onCancel(arguments: Any?) { authErrorEventSink = null }
    }

    // -----------------------------------------------------------------------
    // Lifecycle
    // -----------------------------------------------------------------------

    private fun registerLifecycleObserver() {
        if (!lifecycleObserverRegistered) {
            try {
                ProcessLifecycleOwner.get().lifecycle.addObserver(this)
                lifecycleObserverRegistered = true
            } catch (e: Exception) {
                Log.e(TAG, "Failed to register lifecycle observer: ${e.message}")
            }
        }
    }

    private fun unregisterLifecycleObserver() {
        if (lifecycleObserverRegistered) {
            try {
                ProcessLifecycleOwner.get().lifecycle.removeObserver(this)
                lifecycleObserverRegistered = false
            } catch (_: Exception) {}
        }
    }

    override fun onStart(owner: LifecycleOwner) {
        val current = sdk ?: return
        current.onForeground()
        // When background sync is enabled, also run a throttled catch-up sync on foreground resume
        // so fresh Garmin -> Health Connect updates upload immediately even if OEM battery rules delayed WorkManager.
        if (current.isSessionValid() && current.isSyncActive()) {
            val now = System.currentTimeMillis()
            if (now - lastForegroundCatchupMs >= 15L * 60L * 1000L) {
                lastForegroundCatchupMs = now
                scope.launch {
                    try {
                        current.syncNow()
                        Log.i(TAG, "Triggered automatic foreground catch-up sync")
                    } catch (e: Exception) {
                        Log.w(TAG, "Foreground catch-up sync skipped: ${e.message}")
                    }
                }
            }
        }
    }

    override fun onStop(owner: LifecycleOwner) {
        sdk?.onBackground()
    }

    // -----------------------------------------------------------------------
    // ActivityAware
    // -----------------------------------------------------------------------

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        sdk?.setActivity(binding.activity)
        registerHistoryPermissionLauncher(binding.activity)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        sdk?.unregisterPermissionLauncher()
        sdk?.setActivity(null)
        unregisterHistoryPermissionLauncher()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        sdk?.setActivity(binding.activity)
        registerHistoryPermissionLauncher(binding.activity)
    }

    override fun onDetachedFromActivity() {
        sdk?.unregisterPermissionLauncher()
        sdk?.setActivity(null)
        unregisterHistoryPermissionLauncher()
    }

    // EventChannel.StreamHandler (Log channel)
    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) { logEventSink = events }
    override fun onCancel(arguments: Any?) { logEventSink = null }

    // -----------------------------------------------------------------------
    // MethodCallHandler
    // -----------------------------------------------------------------------

    override fun onMethodCall(call: MethodCall, result: Result) {
        val s = sdk
        if (s == null) {
            result.error("not_initialized", "SDK not initialized", null)
            return
        }

        when (call.method) {
            "configure" -> handleConfigure(s, call, result)
            "signIn" -> handleSignIn(s, call, result)
            "signOut" -> handleSignOut(s, result)
            "restoreSession" -> result.success(s.restoreSession())
            "isSessionValid" -> result.success(s.isSessionValid())
            "isSyncActive" -> result.success(s.isSyncActive())
            "updateTokens" -> handleUpdateTokens(s, call, result)
            "getStoredCredentials" -> result.success(s.getStoredCredentials())
            "requestAuthorization" -> handleRequestAuthorization(s, call, result)
            "startBackgroundSync" -> handleStartBackgroundSync(s, call, result)
            "stopBackgroundSync" -> handleStopBackgroundSync(s, result)
            "syncNow" -> handleSyncNow(s, result)
            "resetAnchors" -> handleResetAnchors(s, result)
            "getSyncStatus" -> result.success(s.getSyncStatus())
            "resumeSync" -> handleResumeSync(s, result)
            "clearSyncSession" -> { s.clearSyncSession(); result.success(null) }
            "setProvider" -> handleSetProvider(s, call, result)
            "getAvailableProviders" -> result.success(s.getAvailableProviders())
            "setSyncNotification" -> handleSetSyncNotification(s, call, result)
            "setLogLevel" -> handleSetLogLevel(s, call, result)
            "hasBackgroundReadPermission" -> handleHasBackgroundReadPermission(result)
            "requestBackgroundReadPermission" -> handleRequestBackgroundReadPermission(result)
            "scheduleWeeklyBriefingNotification" -> handleScheduleWeeklyBriefingNotification(s, call, result)
            "cancelWeeklyBriefingNotification" -> handleCancelWeeklyBriefingNotification(result)
            "getWeeklyBriefingNotificationStatus" -> handleGetWeeklyBriefingNotificationStatus(result)
            else -> result.notImplemented()
        }
    }

    // -----------------------------------------------------------------------
    // Handler methods — thin wrappers that delegate to SDK
    // -----------------------------------------------------------------------

    private fun handleConfigure(sdk: OpenWearablesHealthSDK, call: MethodCall, result: Result) {
        val host = call.argument<String>("host")
        if (host == null) { result.error("bad_args", "Missing host", null); return }
        val customSyncUrl = call.argument<String>("customSyncUrl")
        val isSyncActive = sdk.configure(host, customSyncUrl)
        result.success(isSyncActive)
    }

    private fun handleSignIn(sdk: OpenWearablesHealthSDK, call: MethodCall, result: Result) {
        val userId = call.argument<String>("userId")
        if (userId == null) { result.error("bad_args", "Missing userId", null); return }

        val accessToken = call.argument<String>("accessToken")
        val refreshToken = call.argument<String>("refreshToken")
        val apiKey = call.argument<String>("apiKey")

        if ((accessToken == null || refreshToken == null) && apiKey == null) {
            result.error("bad_args", "Provide (accessToken + refreshToken) or (apiKey)", null)
            return
        }

        scope.launch {
            try {
                sdk.signIn(userId, accessToken, refreshToken, apiKey)
                result.success(null)
            } catch (e: Exception) {
                result.error("sign_in_failed", e.message, null)
            }
        }
    }

    private fun handleSignOut(sdk: OpenWearablesHealthSDK, result: Result) {
        scope.launch {
            try {
                sdk.signOut()
            } catch (e: Exception) {
                Log.e(TAG, "Sign out error (state cleared anyway)", e)
            }
            result.success(null)
        }
    }

    private fun handleUpdateTokens(sdk: OpenWearablesHealthSDK, call: MethodCall, result: Result) {
        val accessToken = call.argument<String>("accessToken")
        if (accessToken == null) { result.error("bad_args", "Missing accessToken", null); return }
        sdk.updateTokens(accessToken, call.argument<String>("refreshToken"))
        result.success(null)
    }

    private fun handleRequestAuthorization(sdk: OpenWearablesHealthSDK, call: MethodCall, result: Result) {
        val types = call.argument<List<String>>("types")
        if (types == null) { result.error("bad_args", "Missing types", null); return }

        scope.launch {
            try {
                val authorized = sdk.requestAuthorization(types)
                result.success(authorized)
            } catch (e: Exception) {
                result.error("auth_failed", e.message, null)
            }
        }
    }

    private fun handleStartBackgroundSync(sdk: OpenWearablesHealthSDK, call: MethodCall, result: Result) {
        if (!sdk.isSessionValid()) {
            result.error("not_signed_in", "Not signed in", null)
            return
        }

        val syncDaysBack = call.argument<Int>("syncDaysBack")

        scope.launch {
            try {
                if (selectedProviderId == "google") {
                    val needHistory = syncDaysBack == null || syncDaysBack > 30
                    val historyWasAlreadyGranted = !needHistory || hasHealthConnectHistoryPermission()
                    val backgroundSupported = isHealthConnectBackgroundReadSupported()
                    val permissionsToRequest = buildSet {
                        if (needHistory) add(HealthPermission.PERMISSION_READ_HEALTH_DATA_HISTORY)
                        if (backgroundSupported) add(HealthPermission.PERMISSION_READ_HEALTH_DATA_IN_BACKGROUND)
                    }
                    if (permissionsToRequest.isNotEmpty()) {
                        val granted = requestHealthConnectSpecialPermissions(permissionsToRequest)
                        if (needHistory && HealthPermission.PERMISSION_READ_HEALTH_DATA_HISTORY !in granted) {
                            result.error(
                                "history_access_required",
                                "Allow 'access past data' in Health Connect to sync more than 30 days of history.",
                                null
                            )
                            return@launch
                        }
                        if (backgroundSupported && HealthPermission.PERMISSION_READ_HEALTH_DATA_IN_BACKGROUND !in granted) {
                            result.error(
                                "background_access_required",
                                "Allow 'Read data in background' in Health Connect so Garmin and wearable updates sync automatically.",
                                null
                            )
                            return@launch
                        }
                        // A previous 30-day sync has incremental anchors and a completed
                        // initial-sync marker. Once the user extends consent, discard
                        // only those cursors so WorkManager performs the requested
                        // historical export rather than continuing from yesterday.
                        if (needHistory && !historyWasAlreadyGranted) {
                            sdk.resetAnchors()
                            Log.i(TAG, "Health Connect history access granted; reset anchors for full historical export")
                        }
                    }
                }
                sdk.startBackgroundSync(syncDaysBack)
                // Only report an active sync once the required Health Connect
                // consent (including background read) has been granted and the native worker is scheduled.
                result.success(true)
            } catch (e: Exception) {
                Log.e(TAG, "Background sync error: ${e.message}", e)
                result.error("sync_failed", e.message, null)
            }
        }
    }

    private fun handleStopBackgroundSync(sdk: OpenWearablesHealthSDK, result: Result) {
        scope.launch {
            sdk.stopBackgroundSync()
            result.success(null)
        }
    }

    private fun handleSyncNow(sdk: OpenWearablesHealthSDK, result: Result) {
        scope.launch {
            try {
                sdk.syncNow()
                result.success(null)
            } catch (e: Exception) {
                result.error("sync_failed", e.message, null)
            }
        }
    }

    private fun handleResetAnchors(sdk: OpenWearablesHealthSDK, result: Result) {
        sdk.resetAnchors()
        result.success(null)
    }

    private fun handleResumeSync(sdk: OpenWearablesHealthSDK, result: Result) {
        scope.launch {
            try {
                sdk.resumeSync()
                result.success(null)
            } catch (e: IllegalStateException) {
                val code = if (e.message?.contains("resumable") == true) "no_session" else "not_configured"
                result.error(code, e.message, null)
            } catch (e: Exception) {
                result.error("sync_failed", e.message, null)
            }
        }
    }

    private fun handleSetProvider(sdk: OpenWearablesHealthSDK, call: MethodCall, result: Result) {
        val providerId = call.argument<String>("provider")
        if (providerId == null) { result.error("bad_args", "Missing provider", null); return }

        if (sdk.setProvider(providerId)) {
            selectedProviderId = providerId
            result.success(null)
        } else {
            result.error("provider_unavailable", "Provider '$providerId' is not available on this device", null)
        }
    }

    private fun registerHistoryPermissionLauncher(activity: Activity) {
        val componentActivity = activity as? ComponentActivity ?: return
        if (!historyPermissionLauncherRegistered) {
            try {
                historyPermissionLauncher = componentActivity.activityResultRegistry.register(
                    "foreverbetter_health_connect_history_permission",
                    PermissionController.createRequestPermissionResultContract()
                ) { granted -> pendingHistoryPermissionResult?.complete(granted) }
                historyPermissionLauncherRegistered = true
            } catch (e: Exception) {
                Log.e(TAG, "Failed to register Health Connect history permission launcher", e)
            }
        }
        if (!notificationPermissionLauncherRegistered) {
            try {
                notificationPermissionLauncher = componentActivity.activityResultRegistry.register(
                    "wellnizz_post_notifications_permission",
                    ActivityResultContracts.RequestPermission()
                ) { granted -> pendingNotificationPermissionResult?.complete(granted) }
                notificationPermissionLauncherRegistered = true
            } catch (e: Exception) {
                Log.e(TAG, "Failed to register notification permission launcher", e)
            }
        }
    }

    private fun unregisterHistoryPermissionLauncher() {
        pendingHistoryPermissionResult?.complete(emptySet())
        pendingHistoryPermissionResult = null
        historyPermissionLauncher?.unregister()
        historyPermissionLauncher = null
        historyPermissionLauncherRegistered = false

        pendingNotificationPermissionResult?.complete(false)
        pendingNotificationPermissionResult = null
        notificationPermissionLauncher?.unregister()
        notificationPermissionLauncher = null
        notificationPermissionLauncherRegistered = false
    }

    private fun isHealthConnectBackgroundReadSupported(): Boolean {
        if (HealthConnectClient.getSdkStatus(applicationContext) != HealthConnectClient.SDK_AVAILABLE) {
            return false
        }
        return try {
            HealthConnectClient.getOrCreate(applicationContext)
                .features
                .getFeatureStatus(HealthConnectFeatures.FEATURE_READ_HEALTH_DATA_IN_BACKGROUND) ==
                HealthConnectFeatures.FEATURE_STATUS_AVAILABLE
        } catch (e: Exception) {
            Log.w(TAG, "Unable to query Health Connect background read feature: ${e.message}")
            false
        }
    }

    private suspend fun requestHealthConnectSpecialPermissions(requested: Set<String>): Set<String> {
        if (HealthConnectClient.getSdkStatus(applicationContext) != HealthConnectClient.SDK_AVAILABLE) {
            Log.w(TAG, "Health Connect is not available for special read authorization")
            return emptySet()
        }
        val client = HealthConnectClient.getOrCreate(applicationContext)
        val existing = client.permissionController.getGrantedPermissions()
        val missing = requested - existing
        if (missing.isEmpty()) return existing

        val launcher = historyPermissionLauncher
        if (launcher == null) {
            Log.w(TAG, "Health Connect permission launcher is not available")
            return existing
        }
        val deferred = CompletableDeferred<Set<String>>()
        pendingHistoryPermissionResult = deferred
        return try {
            launcher.launch(missing)
            existing + deferred.await()
        } finally {
            pendingHistoryPermissionResult = null
        }
    }

    private suspend fun hasHealthConnectHistoryPermission(): Boolean {
        if (HealthConnectClient.getSdkStatus(applicationContext) != HealthConnectClient.SDK_AVAILABLE) return false
        return HealthPermission.PERMISSION_READ_HEALTH_DATA_HISTORY in
            HealthConnectClient.getOrCreate(applicationContext).permissionController.getGrantedPermissions()
    }

    private suspend fun hasHealthConnectBackgroundReadPermission(): Boolean {
        if (selectedProviderId != "google") return true
        if (!isHealthConnectBackgroundReadSupported()) return true
        return HealthPermission.PERMISSION_READ_HEALTH_DATA_IN_BACKGROUND in
            HealthConnectClient.getOrCreate(applicationContext).permissionController.getGrantedPermissions()
    }

    private fun handleHasBackgroundReadPermission(result: Result) {
        scope.launch {
            try {
                result.success(hasHealthConnectBackgroundReadPermission())
            } catch (e: Exception) {
                Log.w(TAG, "hasBackgroundReadPermission check failed: ${e.message}")
                result.success(false)
            }
        }
    }

    private fun handleRequestBackgroundReadPermission(result: Result) {
        scope.launch {
            try {
                if (selectedProviderId != "google" || !isHealthConnectBackgroundReadSupported()) {
                    result.success(true)
                    return@launch
                }
                val granted = requestHealthConnectSpecialPermissions(
                    setOf(HealthPermission.PERMISSION_READ_HEALTH_DATA_IN_BACKGROUND)
                )
                result.success(HealthPermission.PERMISSION_READ_HEALTH_DATA_IN_BACKGROUND in granted)
            } catch (e: Exception) {
                result.error("background_permission_failed", e.message, null)
            }
        }
    }

    private fun handleSetSyncNotification(sdk: OpenWearablesHealthSDK, call: MethodCall, result: Result) {
        sdk.setSyncNotification(
            title = call.argument<String>("title"),
            text = call.argument<String>("text")
        )
        result.success(null)
    }

    private fun handleSetLogLevel(sdk: OpenWearablesHealthSDK, call: MethodCall, result: Result) {
        val level = when (call.argument<String>("level")) {
            "none" -> OWLogLevel.NONE
            "always" -> OWLogLevel.ALWAYS
            "debug" -> OWLogLevel.DEBUG
            else -> OWLogLevel.DEBUG
        }
        sdk.logLevel = level
        result.success(null)
    }

    // -----------------------------------------------------------------------
    // Weekly Sunday Health Briefing Notifications (WorkManager + Live Fetch)
    // -----------------------------------------------------------------------

    private suspend fun ensurePostNotificationsPermission(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        val alreadyGranted = ContextCompat.checkSelfPermission(
            applicationContext,
            Manifest.permission.POST_NOTIFICATIONS
        ) == PackageManager.PERMISSION_GRANTED
        if (alreadyGranted) return true
        val launcher = notificationPermissionLauncher ?: return false
        val deferred = CompletableDeferred<Boolean>()
        pendingNotificationPermissionResult = deferred
        launcher.launch(Manifest.permission.POST_NOTIFICATIONS)
        return try {
            deferred.await()
        } finally {
            if (pendingNotificationPermissionResult === deferred) {
                pendingNotificationPermissionResult = null
            }
        }
    }

    private fun computeInitialDelayMs(weekday: Int, hour: Int, minute: Int): Long {
        val now = Calendar.getInstance()
        val target = Calendar.getInstance().apply {
            set(Calendar.DAY_OF_WEEK, weekday.coerceIn(Calendar.SUNDAY, Calendar.SATURDAY))
            set(Calendar.HOUR_OF_DAY, hour.coerceIn(0, 23))
            set(Calendar.MINUTE, minute.coerceIn(0, 59))
            set(Calendar.SECOND, 0)
            set(Calendar.MILLISECOND, 0)
        }
        if (target.timeInMillis <= now.timeInMillis) {
            target.add(Calendar.WEEK_OF_YEAR, 1)
        }
        return (target.timeInMillis - now.timeInMillis).coerceAtLeast(60_000L)
    }

    private fun handleScheduleWeeklyBriefingNotification(
        sdk: OpenWearablesHealthSDK,
        call: MethodCall,
        result: Result
    ) {
        scope.launch {
            try {
                val granted = ensurePostNotificationsPermission()
                if (!granted) {
                    result.success(false)
                    return@launch
                }

                val creds = sdk.getStoredCredentials()
                val host = (call.argument<String>("host")
                    ?: (creds["host"] as? String)
                    ?: "https://app.wellnizz.com").trimEnd('/')
                val userId = call.argument<String>("userId")
                    ?: (creds["userId"] as? String)
                    ?: "me"
                val apiKey = call.argument<String>("apiKey")
                    ?: (creds["apiKey"] as? String)
                val tapTarget = call.argument<String>("tapTarget") ?: "dashboard"
                val weekday = call.argument<Int>("weekday") ?: Calendar.SUNDAY
                val hour = call.argument<Int>("hour") ?: 9
                val minute = call.argument<Int>("minute") ?: 0

                val prefs = applicationContext.getSharedPreferences(
                    WeeklyBriefingNotificationWorker.PREFS_NAME,
                    Context.MODE_PRIVATE
                )
                prefs.edit()
                    .putBoolean(WeeklyBriefingNotificationWorker.KEY_ENABLED, true)
                    .putString(WeeklyBriefingNotificationWorker.KEY_HOST, host)
                    .putString(WeeklyBriefingNotificationWorker.KEY_USER_ID, userId)
                    .apply {
                        if (!apiKey.isNullOrBlank()) {
                            putString(WeeklyBriefingNotificationWorker.KEY_API_KEY, apiKey)
                        }
                    }
                    .putString(WeeklyBriefingNotificationWorker.KEY_TAP_TARGET, tapTarget)
                    .putInt(WeeklyBriefingNotificationWorker.KEY_WEEKDAY, weekday)
                    .putInt(WeeklyBriefingNotificationWorker.KEY_HOUR, hour)
                    .putInt(WeeklyBriefingNotificationWorker.KEY_MINUTE, minute)
                    .apply()

                val initialDelayMs = computeInitialDelayMs(weekday, hour, minute)
                val constraints = Constraints.Builder()
                    .setRequiredNetworkType(NetworkType.CONNECTED)
                    .build()
                val workRequest = PeriodicWorkRequestBuilder<WeeklyBriefingNotificationWorker>(7, TimeUnit.DAYS)
                    .setInitialDelay(initialDelayMs, TimeUnit.MILLISECONDS)
                    .setConstraints(constraints)
                    .build()

                WorkManager.getInstance(applicationContext).enqueueUniquePeriodicWork(
                    WeeklyBriefingNotificationWorker.WORK_NAME,
                    ExistingPeriodicWorkPolicy.UPDATE,
                    workRequest
                )
                Log.i(TAG, "Scheduled weekly Wellnizz briefing notification (target=$tapTarget, delay=${initialDelayMs / 60000}m)")
                result.success(true)
            } catch (e: Exception) {
                Log.e(TAG, "Failed to schedule weekly briefing notification: ${e.message}", e)
                result.error("schedule_weekly_briefing_failed", e.message, null)
            }
        }
    }

    private fun handleCancelWeeklyBriefingNotification(result: Result) {
        WorkManager.getInstance(applicationContext).cancelUniqueWork(WeeklyBriefingNotificationWorker.WORK_NAME)
        val prefs = applicationContext.getSharedPreferences(
            WeeklyBriefingNotificationWorker.PREFS_NAME,
            Context.MODE_PRIVATE
        )
        prefs.edit().putBoolean(WeeklyBriefingNotificationWorker.KEY_ENABLED, false).apply()
        result.success(null)
    }

    private fun handleGetWeeklyBriefingNotificationStatus(result: Result) {
        val prefs = applicationContext.getSharedPreferences(
            WeeklyBriefingNotificationWorker.PREFS_NAME,
            Context.MODE_PRIVATE
        )
        result.success(
            mapOf(
                "enabled" to prefs.getBoolean(WeeklyBriefingNotificationWorker.KEY_ENABLED, false),
                "tapTarget" to (prefs.getString(WeeklyBriefingNotificationWorker.KEY_TAP_TARGET, "dashboard") ?: "dashboard"),
                "weekday" to prefs.getInt(WeeklyBriefingNotificationWorker.KEY_WEEKDAY, Calendar.SUNDAY),
                "hour" to prefs.getInt(WeeklyBriefingNotificationWorker.KEY_HOUR, 9),
                "minute" to prefs.getInt(WeeklyBriefingNotificationWorker.KEY_MINUTE, 0)
            )
        )
    }
}
