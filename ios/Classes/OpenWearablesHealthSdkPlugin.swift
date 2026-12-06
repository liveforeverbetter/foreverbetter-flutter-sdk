import Flutter
import UIKit
import UserNotifications
import OpenWearablesHealthSDK

/// Flutter plugin wrapper that delegates all functionality to OpenWearablesHealthSDK.
/// This is a thin bridge between Flutter method channels and the native iOS SDK.
@objc(OpenWearablesHealthSdkPlugin)
public class OpenWearablesHealthSdkPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {

    private let sdk = OpenWearablesHealthSDK.shared
    
    // Log event sink
    private var logEventSink: FlutterEventSink?
    private var logEventChannel: FlutterEventChannel?
    
    // Auth error event sink
    internal var authErrorEventSink: FlutterEventSink?
    private var authErrorEventChannel: FlutterEventChannel?

    // MARK: - Flutter Registration
    
    @objc public static func register(with registrar: FlutterPluginRegistrar) {
        NSLog("[OpenWearablesHealthSdkPlugin] Registering plugin...")
        let channel = FlutterMethodChannel(name: "open_wearables_health_sdk", binaryMessenger: registrar.messenger())
        let instance = OpenWearablesHealthSdkPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
        
        // Log event channel
        let logChannel = FlutterEventChannel(name: "open_wearables_health_sdk/logs", binaryMessenger: registrar.messenger())
        instance.logEventChannel = logChannel
        logChannel.setStreamHandler(instance)
        
        // Auth error event channel
        let authErrorChannel = FlutterEventChannel(name: "open_wearables_health_sdk/auth_errors", binaryMessenger: registrar.messenger())
        instance.authErrorEventChannel = authErrorChannel
        authErrorChannel.setStreamHandler(AuthErrorStreamHandler(plugin: instance))
        
        // Wire SDK callbacks to Flutter event channels
        instance.setupSDKCallbacks()
    }
    
    @objc public static func setBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
        OpenWearablesHealthSDK.setBackgroundCompletionHandler(handler)
    }
    
    // MARK: - SDK Callback Wiring
    
    private func setupSDKCallbacks() {
        sdk.onLog = { [weak self] message in
            guard let self = self, let sink = self.logEventSink else { return }
            DispatchQueue.main.async {
                sink(message)
            }
        }
        
        sdk.onAuthError = { [weak self] statusCode, message in
            guard let self = self, let sink = self.authErrorEventSink else { return }
            DispatchQueue.main.async {
                sink(["statusCode": statusCode, "message": message])
            }
        }
    }

    // MARK: - Method Channel Handler
    
    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {

        case "configure":
            guard let args = call.arguments as? [String: Any],
                  let host = args["host"] as? String else {
                result(FlutterError(code: "bad_args", message: "Missing host", details: nil))
                return
            }
            sdk.configure(host: host)
            result(nil)

        case "signIn":
            guard let args = call.arguments as? [String: Any],
                  let userId = args["userId"] as? String else {
                result(FlutterError(code: "bad_args", message: "Missing userId", details: nil))
                return
            }
            let accessToken = args["accessToken"] as? String
            let refreshToken = args["refreshToken"] as? String
            let apiKey = args["apiKey"] as? String
            
            let hasTokens = accessToken != nil && refreshToken != nil
            let hasApiKey = apiKey != nil
            guard hasTokens || hasApiKey else {
                result(FlutterError(code: "bad_args", message: "Provide (accessToken + refreshToken) or (apiKey)", details: nil))
                return
            }
            
            sdk.signIn(userId: userId, accessToken: accessToken, refreshToken: refreshToken, apiKey: apiKey)
            result(nil)
            
        case "signOut":
            sdk.signOut()
            result(nil)
            
        case "restoreSession":
            result(sdk.restoreSession())
            
        case "isSessionValid":
            result(sdk.isSessionValid)
            
        case "isSyncActive":
            result(sdk.isSyncActive)
            
        case "updateTokens":
            guard let args = call.arguments as? [String: Any],
                  let accessToken = args["accessToken"] as? String else {
                result(FlutterError(code: "bad_args", message: "Missing accessToken", details: nil))
                return
            }
            let refreshToken = args["refreshToken"] as? String
            sdk.updateTokens(accessToken: accessToken, refreshToken: refreshToken)
            result(nil)
            
        case "getStoredCredentials":
            result(sdk.getStoredCredentials())

        case "requestAuthorization":
            guard let args = call.arguments as? [String: Any],
                  let typeStrings = args["types"] as? [String] else {
                result(FlutterError(code: "bad_args", message: "Missing types", details: nil))
                return
            }
            let healthTypes = typeStrings.compactMap { HealthDataType(rawValue: $0) }
            sdk.requestAuthorization(types: healthTypes) { ok in
                result(ok)
            }

        case "syncNow":
            sdk.syncNow { result(nil) }

        case "startBackgroundSync":
            guard sdk.isSessionValid else {
                result(FlutterError(code: "not_signed_in", message: "Not signed in", details: nil))
                return
            }
            let syncDaysBack = (call.arguments as? [String: Any])?["syncDaysBack"] as? Int
            sdk.startBackgroundSync(syncDaysBack: syncDaysBack) { canStart in
                result(canStart)
            }

        case "stopBackgroundSync":
            sdk.stopBackgroundSync()
            result(nil)

        case "resetAnchors":
            sdk.resetAnchors()
            result(nil)
            
        case "getSyncStatus":
            result(sdk.getSyncStatus())
            
        case "resumeSync":
            sdk.resumeSync { success in
                if success {
                    result(nil)
                } else {
                    result(FlutterError(code: "no_session", message: "No resumable sync session", details: nil))
                }
            }
            
        case "clearSyncSession":
            sdk.clearSyncSession()
            result(nil)

        case "setLogLevel":
            guard let args = call.arguments as? [String: Any],
                  let levelStr = args["level"] as? String else {
                result(FlutterError(code: "bad_args", message: "Missing level", details: nil))
                return
            }
            switch levelStr {
            case "none":   sdk.setLogLevel(.none)
            case "always": sdk.setLogLevel(.always)
            case "debug":  sdk.setLogLevel(.debug)
            default:       sdk.setLogLevel(.debug)
            }
            result(nil)

        case "setSyncNotification":
            result(nil)

        case "scheduleWeeklyBriefingNotification":
            handleScheduleWeeklyBriefing(call: call, result: result)

        case "cancelWeeklyBriefingNotification":
            handleCancelWeeklyBriefing(result: result)

        case "getWeeklyBriefingNotificationStatus":
            handleGetWeeklyBriefingStatus(result: result)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - Weekly Sunday Health Briefing Notifications

    private let weeklyNotifId = "wellnizz_weekly_briefing"
    private let weeklyEnabledKey = "wellnizz_weekly_briefing_enabled"
    private let weeklyTargetKey = "wellnizz_weekly_briefing_target"
    private let weeklyWeekdayKey = "wellnizz_weekly_briefing_weekday"
    private let weeklyHourKey = "wellnizz_weekly_briefing_hour"
    private let weeklyMinuteKey = "wellnizz_weekly_briefing_minute"

    private func handleScheduleWeeklyBriefing(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        let host = (args["host"] as? String ?? "https://app.wellnizz.com").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let tapTarget = args["tapTarget"] as? String ?? "dashboard"
        let weekday = args["weekday"] as? Int ?? 1 // 1 = Sunday in Apple DateComponents
        let hour = args["hour"] as? Int ?? 9
        let minute = args["minute"] as? Int ?? 0

        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error = error {
                DispatchQueue.main.async {
                    result(FlutterError(code: "notification_permission_error", message: error.localizedDescription, details: nil))
                }
                return
            }
            guard granted else {
                DispatchQueue.main.async { result(false) }
                return
            }

            let prompt = "Run my weekly Wellnizz health review via get_health_briefing. Start with any pending_notifications, summarize my 7-day wearable recovery trends and Biological Age progress, and give me 1-3 clear next steps for this week."
            let encodedPrompt = prompt.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            let deepLink: String
            switch tapTarget {
            case "claude": deepLink = "https://claude.ai/new?q=\(encodedPrompt)"
            case "chatgpt": deepLink = "https://chatgpt.com/?q=\(encodedPrompt)"
            default: deepLink = "\(host)/dashboard"
            }

            let content = UNMutableNotificationContent()
            content.title = "Your weekly Wellnizz briefing is ready"
            content.body = "Tap to review your 7-day wearable trends, Biological Age, and next steps."
            content.sound = .default
            content.userInfo = ["deepLink": deepLink, "tapTarget": tapTarget]

            var components = DateComponents()
            components.weekday = weekday
            components.hour = hour
            components.minute = minute
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
            let request = UNNotificationRequest(identifier: self.weeklyNotifId, content: content, trigger: trigger)

            center.removePendingNotificationRequests(withIdentifiers: [self.weeklyNotifId])
            center.add(request) { addError in
                DispatchQueue.main.async {
                    if let addError = addError {
                        result(FlutterError(code: "schedule_failed", message: addError.localizedDescription, details: nil))
                    } else {
                        let defaults = UserDefaults.standard
                        defaults.set(true, forKey: self.weeklyEnabledKey)
                        defaults.set(tapTarget, forKey: self.weeklyTargetKey)
                        defaults.set(weekday, forKey: self.weeklyWeekdayKey)
                        defaults.set(hour, forKey: self.weeklyHourKey)
                        defaults.set(minute, forKey: self.weeklyMinuteKey)
                        result(true)
                    }
                }
            }
        }
    }

    private func handleCancelWeeklyBriefing(result: @escaping FlutterResult) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [weeklyNotifId])
        UserDefaults.standard.set(false, forKey: weeklyEnabledKey)
        result(nil)
    }

    private func handleGetWeeklyBriefingStatus(result: @escaping FlutterResult) {
        let defaults = UserDefaults.standard
        result([
            "enabled": defaults.bool(forKey: weeklyEnabledKey),
            "tapTarget": defaults.string(forKey: weeklyTargetKey) ?? "dashboard",
            "weekday": defaults.object(forKey: weeklyWeekdayKey) as? Int ?? 1,
            "hour": defaults.object(forKey: weeklyHourKey) as? Int ?? 9,
            "minute": defaults.object(forKey: weeklyMinuteKey) as? Int ?? 0,
        ])
    }
    
    // MARK: - FlutterStreamHandler (Log channel)
    
    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        logEventSink = events
        return nil
    }
    
    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        logEventSink = nil
        return nil
    }
}

// MARK: - Auth Error Stream Handler

class AuthErrorStreamHandler: NSObject, FlutterStreamHandler {
    weak var plugin: OpenWearablesHealthSdkPlugin?
    
    init(plugin: OpenWearablesHealthSdkPlugin) {
        self.plugin = plugin
    }
    
    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        plugin?.authErrorEventSink = events
        return nil
    }
    
    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        plugin?.authErrorEventSink = nil
        return nil
    }
}
