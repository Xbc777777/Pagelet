package com.leaflow.legado.spi

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong

/**
 * TaskId-scoped cancellation hook registry bridging both root `LegadoEngine.cancelTask(taskId)`
 * and per-source child coroutine timeouts (`withChildCancellation`) directly into blocking JVM
 * I/O primitives (OkHttp post-header body streams, TTS reads, rate-limiter waits, BackstageWebView)
 * so cancelled/timed-out tasks release threads & sockets within milliseconds.
 */
object TaskCancellationRegistry {
    private val cancelledTasks = ConcurrentHashMap<String, Long>()
    private val hooks = ConcurrentHashMap<String, CopyOnWriteArrayList<() -> Unit>>()
    private val childSeq = AtomicLong(1L)

    fun cancelTask(taskId: String?) {
        if (taskId.isNullOrEmpty()) return
        val now = System.currentTimeMillis()
        cancelledTasks[taskId] = now
        if (cancelledTasks.size > 256) {
            cancelledTasks.entries.removeIf { now - it.value > 60_000L }
        }
        hooks.remove(taskId)?.forEach { hook ->
            runCatching { hook() }
        }
    }

    fun prune(taskId: String?) {
        if (taskId.isNullOrEmpty()) return
        hooks.remove(taskId)
        cancelledTasks.remove(taskId)
    }

    fun isCancelled(taskId: String?): Boolean =
        !taskId.isNullOrEmpty() && cancelledTasks.containsKey(taskId)

    fun isCurrentTaskCancelled(): Boolean {
        val ctx = RequestContext.current() ?: return false
        return isCancelled(ctx.taskId) || isCancelled(ctx.subTaskId)
    }

    fun checkCurrentTaskCancelled() {
        if (isCurrentTaskCancelled()) {
            throw CancellationException("Cancelled by host")
        }
    }

    fun registerCancelHook(taskId: String?, hook: () -> Unit): AutoCloseable {
        if (taskId.isNullOrEmpty()) return AutoCloseable {}
        if (cancelledTasks.containsKey(taskId)) {
            runCatching { hook() }
            return AutoCloseable {}
        }
        val list = hooks.computeIfAbsent(taskId) { CopyOnWriteArrayList() }
        list.add(hook)
        if (cancelledTasks.containsKey(taskId)) {
            if (list.remove(hook)) {
                runCatching { hook() }
            }
            if (list.isEmpty()) hooks.remove(taskId, list)
            return AutoCloseable {}
        }
        return AutoCloseable {
            list.remove(hook)
            if (list.isEmpty()) {
                hooks.remove(taskId, list)
            }
        }
    }

    inline fun <T> withCurrentTaskCancelHook(noinline hook: () -> Unit, block: () -> T): T {
        val ctx = RequestContext.current()
        val rootId = ctx?.taskId?.takeIf { it.isNotEmpty() }
        val subId = ctx?.subTaskId?.takeIf { it.isNotEmpty() && it != rootId }
        if (isCancelled(rootId) || isCancelled(subId)) {
            runCatching { hook() }
            throw CancellationException("Cancelled by host")
        }
        val rootReg = registerCancelHook(rootId, hook)
        val subReg = if (subId != null) registerCancelHook(subId, hook) else null
        return try {
            block()
        } finally {
            subReg?.close()
            rootReg.close()
        }
    }

    /**
     * Executes blocking [block] while guaranteeing [hook] fires IMMEDIATELY when the enclosing
     * coroutine [Job] enters cancelling state (e.g. `withTimeout` / `job.cancel()`), as well as
     * when `LegadoEngine.cancelTask(taskId)` is invoked from the host.
     */
    suspend fun <T> withImmediateCancelHook(hook: () -> Unit, block: () -> T): T {
        val parentJob = currentCoroutineContext()[Job]
        val completed = java.util.concurrent.atomic.AtomicBoolean(false)
        val watcher = parentJob?.let { pj ->
            kotlinx.coroutines.CoroutineScope(pj + kotlinx.coroutines.Dispatchers.Unconfined)
                .launch(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) {
                    try {
                        kotlinx.coroutines.awaitCancellation()
                    } finally {
                        if (!completed.get()) {
                            runCatching { hook() }
                        }
                    }
                }
        }
        return try {
            withCurrentTaskCancelHook(hook, block)
        } catch (t: Throwable) {
            currentCoroutineContext().ensureActive()
            throw t
        } finally {
            completed.set(true)
            watcher?.cancel()
        }
    }

    /**
     * Scopes a per-item child `subTaskId` onto the current coroutine's [RequestContext] and binds
     * the child coroutine's [Job] cancellation (including `withTimeout`) directly to [cancelTask],
     * guaranteeing blocking socket reads & BackstageWebView waits unwind immediately on timeout.
     */
    suspend fun <T> withChildCancellation(block: suspend () -> T): T {
        val ctx = RequestContext.current()
            ?: currentCoroutineContext()[RequestContext]
            ?: return block()
        val rootId = ctx.taskId?.takeIf { it.isNotEmpty() } ?: "batch"
        val childId = "$rootId:c${childSeq.incrementAndGet()}"
        val childCtx = ctx.copy(subTaskId = childId)
        return withContext(childCtx) {
            val job = currentCoroutineContext()[Job]
            val completed = java.util.concurrent.atomic.AtomicBoolean(false)
            val watcher = job?.let { pj ->
                kotlinx.coroutines.CoroutineScope(pj + kotlinx.coroutines.Dispatchers.Unconfined)
                    .launch(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) {
                        try {
                            kotlinx.coroutines.awaitCancellation()
                        } finally {
                            if (!completed.get()) {
                                cancelTask(childId)
                            }
                        }
                    }
            }
            try {
                block()
            } finally {
                completed.set(true)
                watcher?.cancel()
                prune(childId)
            }
        }
    }
}
