package ai.bb.bb_mobile

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

internal class AndroidNotifications(
    activity: Activity,
    private val channel: MethodChannel,
) {
    private var activity: Activity? = activity
    private val context = activity.applicationContext
    private var pending: String? = null

    fun attach() {
        createChannels(manager(context))
        activity?.intent?.let(::receive)
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "show" -> {
                        show(call)
                        result.success(null)
                    }
                    "cancel" -> {
                        cancel(context, call.arguments as String)
                        result.success(null)
                    }
                    "activatePending" -> {
                        ready = true
                        result.success(pending)
                        pending = null
                    }
                    "retain" -> result.success(BbNotificationService.retain(context, owner(call)))
                    "release", "suspend" -> result.success(
                        BbNotificationService.release(context, owner(call), retire = call.method == "release"),
                    )
                    "permissions" -> result.success(permissions())
                    "dismissLockscreen" -> {
                        (activity as? MainActivity)?.showIncomingOverLockscreen(false)
                        result.success(null)
                    }
                    "permission" -> {
                        permission(call.arguments as String)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: RuntimeException) {
                result.error("notification_unavailable", error.javaClass.simpleName, null)
            }
        }
    }

    fun detachActivity() {
        activity = null
    }

    fun receive(intent: Intent) {
        val id = intent.data?.takeIf { it.scheme == "bbnotification" }?.schemeSpecificPart
        if (intent.action != ACTION || id == null || !validId.matches(id)) return
        intent.data = null
        if (urgentId == id && BbNotificationService.canUseFullScreen(context)) {
            (activity as? MainActivity)?.showIncomingOverLockscreen(true)
        }
        if (ready) channel.invokeMethod("activate", id) else pending = id
    }

    private fun owner(call: MethodCall) = NotificationOwner(
        requireNotNull(call.argument<String>("server")),
        requireNotNull(call.argument<String>("user")),
        requireNotNull(call.argument<String>("authGeneration")),
    )

    private fun show(call: MethodCall) {
        val manager = manager(context)
        if (!manager.areNotificationsEnabled()) return
        val id = requireNotNull(call.argument<String>("id"))
        require(validId.matches(id))
        val urgent = call.argument<Boolean>("urgent") ?: false
        val deadline = call.argument<Number>("expiresAt")?.toLong()
        val remaining = deadline?.minus(System.currentTimeMillis())
        if (urgent && (remaining == null || remaining <= 0)) return
        val channelId = if (urgent) CALLS else REGULAR
        val settings = if (Build.VERSION.SDK_INT >= 26) manager.getNotificationChannel(channelId) else null
        if (settings?.importance == NotificationManager.IMPORTANCE_NONE) return
        val intent = Intent(context, MainActivity::class.java)
            .setAction(ACTION)
            .setData(Uri.fromParts("bbnotification", id, null))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        val open = PendingIntent.getActivity(context, 0, intent, PendingIntent.FLAG_IMMUTABLE)
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(context, channelId).apply {
                if (remaining != null) setTimeoutAfter(remaining)
            }
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context).apply {
                setPriority(if (urgent) Notification.PRIORITY_HIGH else Notification.PRIORITY_DEFAULT)
                if (!urgent) setDefaults(Notification.DEFAULT_SOUND or Notification.DEFAULT_VIBRATE)
            }
        }
        builder.setContentTitle("BB")
            .setContentText(call.argument<String>("body"))
            .setSmallIcon(R.drawable.ic_notification_probe)
            .setContentIntent(open)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setOnlyAlertOnce(true)
            .setAutoCancel(!urgent)
            .setCategory(if (urgent) Notification.CATEGORY_CALL else Notification.CATEGORY_MESSAGE)
        if (urgent && (settings?.importance ?: NotificationManager.IMPORTANCE_HIGH) >= NotificationManager.IMPORTANCE_HIGH &&
            BbNotificationService.canUseFullScreen(context)
        ) builder.setFullScreenIntent(open, true)

        if (urgent) urgentId = id
        manager.notify(id, NOTIFICATION_ID, builder.build())
        visible.add(id)
        if (!urgent || ringing?.id == id ||
            (settings?.importance ?: NotificationManager.IMPORTANCE_HIGH) < NotificationManager.IMPORTANCE_HIGH
        ) return
        ringing?.let { cancel(context, it.id) }
        if (manager.currentInterruptionFilter == NotificationManager.INTERRUPTION_FILTER_ALL ||
            manager.currentInterruptionFilter == NotificationManager.INTERRUPTION_FILTER_UNKNOWN
        ) {
            ringing = CallAlertHandle(context, id, remaining!!, settings)
        }
    }

    private fun permissions(): Map<String, Boolean> = mapOf(
        "notifications" to manager(context).areNotificationsEnabled(),
        "fullscreen" to BbNotificationService.canUseFullScreen(context),
        "battery" to context.getSystemService(PowerManager::class.java)
            .isIgnoringBatteryOptimizations(context.packageName),
    )

    private fun permission(kind: String) {
        val open = activity ?: return
        val packageUri = Uri.fromParts("package", context.packageName, null)
        val intent = when (kind) {
            "notifications" -> {
                if (Build.VERSION.SDK_INT >= 33 &&
                    open.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
                    !open.getPreferences(Context.MODE_PRIVATE).getBoolean("askedNotifications", false)
                ) {
                    open.getPreferences(Context.MODE_PRIVATE).edit().putBoolean("askedNotifications", true).apply()
                    open.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 673)
                    return
                }
                if (Build.VERSION.SDK_INT >= 26) {
                    Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                } else Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri)
            }
            "fullscreen" -> {
                if (Build.VERSION.SDK_INT < 34) return
                Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, packageUri)
            }
            "battery" -> Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            "app" -> Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri)
            else -> return
        }
        if (intent.resolveActivity(open.packageManager) != null) open.startActivity(intent)
    }

    companion object {
        private var ready = false
        private var urgentId: String? = null
        fun resetChannel() { ready = false }
        fun handOffCall() {
            ringing?.stop()
            ringing = null
        }

        private const val ACTION = "ai.bb.bb_mobile.OPEN_BB_NOTIFICATION"
        private const val REGULAR = "bb.messages"
        private const val CALLS = "bb.calls"
        private const val NOTIFICATION_ID = 673
        private val validId = Regex("[A-Za-z0-9_-]{1,96}")
        private val visible = mutableSetOf<String>()
        private var ringing: CallAlertHandle? = null

        private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)

        private fun createChannels(manager: NotificationManager) {
            if (Build.VERSION.SDK_INT < 26) return
            manager.createNotificationChannel(
                NotificationChannel(REGULAR, "消息与活动", NotificationManager.IMPORTANCE_DEFAULT)
                    .apply { enableVibration(true) },
            )
            manager.createNotificationChannel(
                NotificationChannel(CALLS, "语音来电", NotificationManager.IMPORTANCE_HIGH)
                    .apply {
                        // Explicit sound/vibration belong to the cancellable lease.
                        setSound(null, null)
                        enableVibration(true)
                        vibrationPattern = longArrayOf(0, 15)
                    },
            )
        }

        fun cancel(context: Context, id: String) {
            if (urgentId == id) urgentId = null
            if (ringing?.id == id) {
                ringing?.stop()
                ringing = null
            }
            if (visible.remove(id)) manager(context).cancel(id, NOTIFICATION_ID)
        }

        fun clear(context: Context) = visible.toList().forEach { cancel(context, it) }

        @Suppress("DEPRECATION")
        private class CallAlertHandle(
            private val context: Context,
            val id: String,
            remaining: Long,
            settings: NotificationChannel?,
        ) {
            private val timer = Handler(Looper.getMainLooper())
            private val expire = Runnable { cancel(context, id) }
            private val vibrator = context.getSystemService(Vibrator::class.java)
            private val audio = context.getSystemService(AudioManager::class.java)
            private val ringtoneUsage = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE).build()
            private var ringtone: Ringtone? = null
            private var vibrating = false
            private val repeat = object : Runnable {
                override fun run() {
                    ringtone?.let { if (!it.isPlaying) it.play() }
                    timer.postDelayed(this, 600)
                }
            }

            init {
                val mode = audio.ringerMode
                if (mode == AudioManager.RINGER_MODE_NORMAL && settings?.sound == null) {
                    runCatching {
                        ringtone = RingtoneManager.getRingtone(
                            context, RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE),
                        )?.apply {
                            audioAttributes = ringtoneUsage
                            if (Build.VERSION.SDK_INT >= 28) isLooping = true
                            play()
                        }
                        if (Build.VERSION.SDK_INT < 28) timer.postDelayed(repeat, 600)
                    }
                }
                if (mode != AudioManager.RINGER_MODE_SILENT && settings?.shouldVibrate() != false) {
                    runCatching {
                        val wave = longArrayOf(0, 350, 180, 350, 1400)
                        if (Build.VERSION.SDK_INT >= 33) {
                            vibrator.vibrate(
                                VibrationEffect.createWaveform(wave, 0),
                                VibrationAttributes.createForUsage(VibrationAttributes.USAGE_RINGTONE),
                            )
                        } else if (Build.VERSION.SDK_INT >= 26) {
                            vibrator.vibrate(VibrationEffect.createWaveform(wave, 0), ringtoneUsage)
                        } else vibrator.vibrate(wave, 0, ringtoneUsage)
                        vibrating = true
                    }
                }
                timer.postDelayed(expire, remaining)
            }

            fun stop() {
                timer.removeCallbacks(expire)
                timer.removeCallbacks(repeat)
                ringtone?.stop()
                if (vibrating) vibrator.cancel()
            }
        }
    }
}
