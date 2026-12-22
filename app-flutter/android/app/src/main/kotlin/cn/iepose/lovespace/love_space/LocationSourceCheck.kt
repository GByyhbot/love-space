package cn.iepose.lovespace.love_space

/**
 * 与采集器的 start/stop 共用锁。即便旧任务已从 Handler 出队，也必须在
 * 同一临界区确认自己仍属于当前会话，才能执行一次零回调检查。
 */
internal class LocationSourceCheck(
    private val lock: Any,
    private val post: (Runnable, Long) -> Boolean,
    private val remove: (Runnable) -> Unit,
) {
    private var pending: Runnable? = null

    fun arm(delayMs: Long, check: () -> Unit) {
        synchronized(lock) {
            cancel()
            val task = object : Runnable {
                override fun run() {
                    synchronized(lock) {
                        if (pending !== this) return
                        pending = null
                        check()
                    }
                }
            }
            pending = task
            if (!post(task, delayMs)) pending = null
        }
    }

    fun cancel() {
        synchronized(lock) {
            val old = pending ?: return
            pending = null
            remove(old)
        }
    }
}
