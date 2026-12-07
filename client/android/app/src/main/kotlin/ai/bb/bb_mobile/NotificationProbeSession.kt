package ai.bb.bb_mobile

// All requests and service callbacks are dispatched on the Android main thread.
internal class NotificationProbeSession {
    private var newestGeneration = 0L
    var activeGeneration: Long? = null
        private set

    fun start(generation: Long, launch: () -> Unit): Boolean {
        if (generation == activeGeneration) return true
        if (generation <= newestGeneration) return false
        activeGeneration = null
        launch()
        newestGeneration = generation
        activeGeneration = generation
        return true
    }

    fun stop(generation: Long): Boolean {
        if (activeGeneration != generation) return false
        activeGeneration = null
        return true
    }
}

internal fun mayUseFullScreen(sdk: Int, granted: () -> Boolean): Boolean =
    sdk < 34 || granted()

internal data class NotificationOwner(val server: String, val user: String, val generation: String)

internal class NotificationLease {
    var current: NotificationOwner? = null
        private set
    private val retired = mutableSetOf<String>()

    fun retain(owner: NotificationOwner, start: () -> Unit): Boolean {
        if (owner == current) return true
        if (owner.generation in retired || current != null) return false
        start()
        current = owner
        return true
    }

    fun release(owner: NotificationOwner, retire: Boolean = true): Boolean {
        if (retire) retired.add(owner.generation)
        if (owner != current) return false
        current = null
        return true
    }
}
