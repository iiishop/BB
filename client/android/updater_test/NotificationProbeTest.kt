package ai.bb.bb_mobile

fun main() {
    val session = NotificationProbeSession()
    var launches = 0
    fun start(generation: Long) = session.start(generation) { launches++ }

    check(start(1) && start(1) && launches == 1)
    check(start(2) && !session.stop(1) && session.activeGeneration == 2L)
    check(session.stop(2) && session.activeGeneration == null)
    check(!start(1) && !start(2))
    check(start(3))
    check(runCatching { session.start(4) { error("Start denied") } }.isFailure)
    check(session.activeGeneration == null && !start(3) && start(4))
    check(session.stop(4) && launches == 4)
    println("PASS foreground generation: repeat, account replacement, stale logout, denied start, retry")

    for (sdk in listOf(34, 35, 36)) {
        check(mayUseFullScreen(sdk) { true })
        check(!mayUseFullScreen(sdk) { false })
        println("PASS API$sdk full-screen allowed and heads-up fallback")
    }
    check(mayUseFullScreen(33) { error("API unavailable") })
}
