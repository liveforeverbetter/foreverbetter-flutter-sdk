package com.openwearables.health.sdk

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

/**
 * Periodic Android WorkManager worker that runs on Sunday mornings, fetches the
 * user's compact weekly health summary from `/users/:userId/weekly-briefing-notification`,
 * and posts a native notification tapping straight into their private dashboard,
 * Claude, or ChatGPT.
 */
class WeeklyBriefingNotificationWorker(
    appContext: Context,
    workerParams: WorkerParameters
) : CoroutineWorker(appContext, workerParams) {

    companion object {
        const val TAG = "WellnizzWeeklyBriefing"
        const val WORK_NAME = "wellnizz_weekly_briefing"
        const val PREFS_NAME = "wellnizz_weekly_briefing_prefs"
        const val CHANNEL_ID = "wellnizz_weekly_briefing_channel"
        const val NOTIFICATION_ID = 4109

        const val KEY_ENABLED = "enabled"
        const val KEY_HOST = "host"
        const val KEY_USER_ID = "user_id"
        const val KEY_API_KEY = "api_key"
        const val KEY_TAP_TARGET = "tap_target" // dashboard | claude | chatgpt
        const val KEY_WEEKDAY = "weekday" // 1=Sunday .. 7=Saturday (Calendar.DAY_OF_WEEK)
        const val KEY_HOUR = "hour"
        const val KEY_MINUTE = "minute"
    }

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val prefs = applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (!prefs.getBoolean(KEY_ENABLED, false)) {
            return@withContext Result.success()
        }

        val host = (prefs.getString(KEY_HOST, null) ?: "https://app.wellnizz.com").trimEnd('/')
        val userId = prefs.getString(KEY_USER_ID, null)?.takeIf { it.isNotBlank() } ?: "me"
        val apiKey = prefs.getString(KEY_API_KEY, null)
        val tapTarget = prefs.getString(KEY_TAP_TARGET, "dashboard") ?: "dashboard"

        var title = "Your weekly Wellnizz briefing is ready"
        var body = "Tap to review your 7-day wearable trends, Biological Age, and next steps."
        var deepLink = defaultDeepLink(host, tapTarget)

        if (!apiKey.isNullOrBlank()) {
            try {
                val url = URL("$host/users/${Uri.encode(userId)}/weekly-briefing-notification")
                val conn = (url.openConnection() as HttpURLConnection).apply {
                    requestMethod = "GET"
                    connectTimeout = 10_000
                    readTimeout = 10_000
                    setRequestProperty("Accept", "application/json")
                    setRequestProperty("Authorization", "Bearer $apiKey")
                    setRequestProperty("X-API-Key", apiKey)
                }
                if (conn.responseCode in 200..299) {
                    val raw = conn.inputStream.bufferedReader().use { it.readText() }
                    val json = JSONObject(raw)
                    json.optString("title").takeIf { it.isNotBlank() }?.let { title = it }
                    json.optString("body").takeIf { it.isNotBlank() }?.let { body = it }
                    val links = json.optJSONObject("deep_links")
                    if (links != null) {
                        val chosen = when (tapTarget) {
                            "claude" -> links.optString("claude")
                            "chatgpt" -> links.optString("chatgpt")
                            else -> links.optString("dashboard")
                        }
                        if (chosen.isNotBlank()) deepLink = chosen
                    }
                } else {
                    Log.w(TAG, "Weekly briefing fetch returned HTTP ${conn.responseCode}; using fallback copy")
                }
                conn.disconnect()
            } catch (e: Exception) {
                Log.w(TAG, "Weekly briefing fetch failed (${e.message}); using fallback copy")
            }
        }

        showNotification(title, body, deepLink)
        Result.success()
    }

    private fun defaultDeepLink(host: String, tapTarget: String): String {
        val prompt = Uri.encode(
            "Run my weekly Wellnizz health review via get_health_briefing. Start with any pending_notifications, summarize my 7-day wearable recovery trends and Biological Age progress, and give me 1-3 clear next steps for this week."
        )
        return when (tapTarget) {
            "claude" -> "https://claude.ai/new?q=$prompt"
            "chatgpt" -> "https://chatgpt.com/?q=$prompt"
            else -> "$host/dashboard"
        }
    }

    private fun showNotification(title: String, body: String, deepLink: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                applicationContext,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) {
                Log.w(TAG, "POST_NOTIFICATIONS not granted; skipping weekly briefing notification")
                return
            }
        }

        val manager = applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Weekly Health Briefings",
                NotificationManager.IMPORTANCE_DEFAULT
            ).apply {
                description = "Weekly Sunday summary of wearable trends, Biological Age, and next steps."
            }
            manager.createNotificationChannel(channel)
        }

        val tapIntent = Intent(Intent.ACTION_VIEW, Uri.parse(deepLink)).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val pendingIntent = PendingIntent.getActivity(applicationContext, NOTIFICATION_ID, tapIntent, pendingFlags)

        val smallIcon = applicationContext.applicationInfo.icon
        val notification = NotificationCompat.Builder(applicationContext, CHANNEL_ID)
            .setSmallIcon(smallIcon)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .build()

        NotificationManagerCompat.from(applicationContext).notify(NOTIFICATION_ID, notification)
    }
}
