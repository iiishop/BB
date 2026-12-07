package ai.bb.bb_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.core.content.ContextCompat

class NotificationProbeService : Service() {
    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val generation = intent?.getLongExtra(EXTRA_GENERATION, 0L)
        if (generation == null || generation != session.activeGeneration) {
            if (session.activeGeneration == null) stopSelfResult(startId)
            return START_NOT_STICKY
        }

        val manager = getSystemService(NotificationManager::class.java)
        val notification = if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "BB background connection", NotificationManager.IMPORTANCE_LOW)
                    .apply { setShowBadge(false) },
            )
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        }
        val openApp = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val status = notification
            .setContentTitle("BB")
            .setContentText("Background connection probe")
            .setSmallIcon(R.drawable.ic_notification_probe)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .setContentIntent(openApp)
            .build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIFICATION_ID, status, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, status)
        }
        runningGeneration = generation
        runningType = if (Build.VERSION.SDK_INT >= 29) foregroundServiceType else 0
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        stopForeground(STOP_FOREGROUND_REMOVE)
        runningGeneration = null
        runningType = null
        super.onDestroy()
    }

    companion object {
        internal const val CHANNEL_ID = "bb.background.probe"
        internal const val NOTIFICATION_ID = 670
        private const val EXTRA_GENERATION = "authGeneration"
        private val session = NotificationProbeSession()
        private var runningGeneration: Long? = null
        private var runningType: Int? = null

        internal fun status(context: Context): Map<String, Any?> {
            val manager = context.getSystemService(NotificationManager::class.java)
            val channel = if (Build.VERSION.SDK_INT >= 26) manager.getNotificationChannel(CHANNEL_ID) else null
            return mapOf(
                "generation" to runningGeneration,
                "isSpecialUse" to (Build.VERSION.SDK_INT >= 34 &&
                    runningType == ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE),
                "importance" to channel?.importance,
                "sdk" to Build.VERSION.SDK_INT,
            )
        }

        internal fun start(context: Context, generation: Long): Boolean {
            val intent = Intent(context, NotificationProbeService::class.java)
                .putExtra(EXTRA_GENERATION, generation)
            try {
                return session.start(generation) {
                    ContextCompat.startForegroundService(context, intent)
                }
            } catch (error: RuntimeException) {
                context.stopService(intent)
                throw error
            }
        }

        internal fun stop(context: Context, generation: Long): Boolean {
            if (!session.stop(generation)) return false
            context.stopService(Intent(context, NotificationProbeService::class.java))
            return true
        }

        internal fun canUseFullScreen(context: Context): Boolean = mayUseFullScreen(Build.VERSION.SDK_INT) {
            context.getSystemService(NotificationManager::class.java).canUseFullScreenIntent()
        }
    }
}
