package com.leaflow.legado.jvm.bridge

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Single-writer 200ms cadence frame emitter shared by all JVM batch pipelines
 * (search, changeSource, changeCover, checkBatch).
 *
 * Guarantees:
 * - Worker coroutines NEVER invoke JNI `onDomainEvent` concurrently; they only write O(1) dirty state
 *   and signal [markDirty].
 * - At most 1 frame is serialized & sent per [intervalMs] cadence (unless [requestImmediate] is called
 *   for first-paint responsiveness).
 * - [closeAndFlushFinal] deterministically drains & joins the emitter coroutine before `invoke()`
 *   returns, eliminating dangling `ScopedHost` callbacks after JNI teardown.
 */
internal class BatchFrameEmitter(
    scope: CoroutineScope,
    private val intervalMs: Long = 200L,
    private val onFlush: (isFinal: Boolean) -> Unit
) {
    private val dirty = AtomicBoolean(false)
    private val closed = AtomicBoolean(false)
    private val immediateRequested = AtomicBoolean(false)
    private val wakeChannel = Channel<Unit>(Channel.CONFLATED)

    private val loopJob: Job = scope.launch(Dispatchers.IO) {
        var lastEmitAt = 0L
        while (isActive && !closed.get()) {
            val wake = wakeChannel.receiveCatching()
            if (wake.isClosed || closed.get()) break

            val isImmediate = immediateRequested.getAndSet(false)
            if (!isImmediate && lastEmitAt > 0L) {
                val elapsed = System.currentTimeMillis() - lastEmitAt
                val remaining = intervalMs - elapsed
                if (remaining > 0L) {
                    delay(remaining)
                }
            }
            if (closed.get()) break
            if (dirty.getAndSet(false)) {
                lastEmitAt = System.currentTimeMillis()
                runCatching { onFlush(false) }
            }
        }
    }

    fun markDirty(immediate: Boolean = false) {
        if (closed.get()) return
        dirty.set(true)
        if (immediate) {
            immediateRequested.set(true)
        }
        wakeChannel.trySend(Unit)
    }

    suspend fun closeAndFlushFinal(emitFinal: Boolean = true) {
        if (!closed.compareAndSet(false, true)) return
        wakeChannel.close()
        loopJob.cancel()
        withTimeoutOrNull(1_000L) { loopJob.join() }
        if (emitFinal) {
            dirty.set(false)
            runCatching { onFlush(true) }
        }
    }
}
