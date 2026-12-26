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

class BbNotificationService : Service() {
    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val generation = intent?.getLongExtra(EXTRA_GENERATION, 0L)
        val expectedOwner = intent?.getStringExtra(EXTRA_OWNER)
        val owner = lease.current
        val probe = expectedOwner == null && generation != null && generation == session.activeGeneration
        if (!probe && (owner == null || expectedOwner != owner.generation)) {
            if (owner == null && session.activeGeneration == null) stopSelfResult(startId)
            return START_NOT_STICKY
        }

        val manager = getSystemService(NotificationManager::class.java)
        val notification = if (Build.VERSION.SDK_INT >= 26) {
            // MIN can trigger an extra system warning for foreground services.
            // Keep the channel ID so installed users retain their settings.
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "后台消息连接", NotificationManager.IMPORTANCE_LOW)
                    .apply {
                        setSound(null, null)
                        enableVibration(false)
                        enableLights(false)
                        setShowBadge(false)
                    },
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
            .setContentText("后台连接中")
            .setSmallIcon(R.drawable.ic_notification_probe)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setShowWhen(false)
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

    override fun onTaskRemoved(rootIntent: Intent?) {
        lease.current?.let { release(this, it, retire = false) }
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        stopForeground(STOP_FOREGROUND_REMOVE)
        runningGeneration = null
        runningType = null
        super.onDestroy()
    }

    companion object {
        internal const val CHANNEL_ID = "bb.background"
        private const val EXTRA_OWNER = "notificationOwner"
        private val lease = NotificationLease()
        internal val retained: Boolean get() = lease.current != null

        internal fun retain(context: Context, owner: NotificationOwner): Boolean =
            lease.retain(owner) {
                val service = Intent(context, BbNotificationService::class.java)
                    .putExtra(EXTRA_OWNER, owner.generation)
                ContextCompat.startForegroundService(context, service)
            }

        internal fun release(context: Context, owner: NotificationOwner, retire: Boolean = true): Boolean {
            if (!lease.release(owner, retire)) return false
            AndroidNotifications.clear(context)
            context.stopService(Intent(context, BbNotificationService::class.java))
            return true
        }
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
                "silent" to (Build.VERSION.SDK_INT >= 26 && channel != null &&
                    channel.sound == null && !channel.shouldVibrate() &&
                    !channel.shouldShowLights() && !channel.canShowBadge()),
                "sdk" to Build.VERSION.SDK_INT,
            )
        }

        internal fun start(context: Context, generation: Long): Boolean {
            val intent = Intent(context, BbNotificationService::class.java)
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
            context.stopService(Intent(context, BbNotificationService::class.java))
            return true
        }

        internal fun canUseFullScreen(context: Context): Boolean = mayUseFullScreen(Build.VERSION.SDK_INT) {
            context.getSystemService(NotificationManager::class.java).canUseFullScreenIntent()
        }
    }
}
