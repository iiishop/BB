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
