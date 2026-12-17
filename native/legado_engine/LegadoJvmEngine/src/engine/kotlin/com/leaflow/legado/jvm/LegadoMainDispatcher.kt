@file:Suppress("INVISIBLE_MEMBER", "INVISIBLE_REFERENCE", "OPT_IN_USAGE")

package com.leaflow.legado.jvm

import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.Delay
import kotlinx.coroutines.DisposableHandle
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.MainCoroutineDispatcher
import kotlinx.coroutines.Runnable
import kotlinx.coroutines.internal.MainDispatcherFactory
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import kotlin.coroutines.CoroutineContext

/**
 * Standard Kotlin Coroutines MainDispatcherFactory for OpenJDK Mobile JVM.
 *
 * Provides a single-threaded serial event loop (`Legado-Main`) so verbatim upstream
 * `Dispatchers.Main`, `MainScope()`, `Coroutine.kt`, `WebBook.kt`, `SourceCallBack.kt`,
 * `RssJsExtensions.kt`, and `android.os.Handler` execute with genuine Android MainLooper semantics.
 */
@InternalCoroutinesApi
class LegadoMainDispatcherFactory : MainDispatcherFactory {
    override val loadPriority: Int = 1

    override fun createDispatcher(allFactories: List<MainDispatcherFactory>): MainCoroutineDispatcher =
        LegadoMainDispatcher

    override fun hintOnError(): String = "LegadoMainDispatcher"
}

@OptIn(InternalCoroutinesApi::class)
object LegadoMainDispatcher : MainCoroutineDispatcher(), Delay {
    @Volatile
    private var mainThread: Thread? = null

    private val executor: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "Legado-Main").apply {
            isDaemon = true
            mainThread = this
        }
    }

    fun isCurrentThread(): Boolean = Thread.currentThread() === mainThread

    fun post(runnable: java.lang.Runnable) {
        val captured = com.leaflow.legado.spi.RequestContext.current()
        executor.execute {
            if (captured != null) com.leaflow.legado.spi.RequestContext.withContext(captured) { runnable.run() }
            else runnable.run()
        }
    }

    fun postDelayed(runnable: java.lang.Runnable, delayMillis: Long): java.util.concurrent.ScheduledFuture<*> {
        val delay = if (delayMillis < 0L) 0L else delayMillis
        val captured = com.leaflow.legado.spi.RequestContext.current()
        return executor.schedule({
            if (captured != null) com.leaflow.legado.spi.RequestContext.withContext(captured) { runnable.run() }
            else runnable.run()
        }, delay, TimeUnit.MILLISECONDS)
    }

    override val immediate: MainCoroutineDispatcher = Immediate

    override fun dispatch(context: CoroutineContext, block: Runnable) {
        executor.execute(block)
    }

    override fun scheduleResumeAfterDelay(timeMillis: Long, continuation: CancellableContinuation<Unit>) {
        val delay = if (timeMillis < 0L) 0L else timeMillis
        val future = executor.schedule({
            with(continuation) { resumeUndispatched(Unit) }
        }, delay, TimeUnit.MILLISECONDS)
        continuation.invokeOnCancellation { future.cancel(false) }
    }

    override fun invokeOnTimeout(timeMillis: Long, block: Runnable, context: CoroutineContext): DisposableHandle {
        val delay = if (timeMillis < 0L) 0L else timeMillis
        val future = executor.schedule(block, delay, TimeUnit.MILLISECONDS)
        return DisposableHandle { future.cancel(false) }
    }

    override fun toString(): String = "LegadoMainDispatcher"

    private object Immediate : MainCoroutineDispatcher(), Delay by LegadoMainDispatcher {
        override val immediate: MainCoroutineDispatcher get() = this

        override fun isDispatchNeeded(context: CoroutineContext): Boolean = !isCurrentThread()

        override fun dispatch(context: CoroutineContext, block: Runnable) {
            LegadoMainDispatcher.dispatch(context, block)
        }

        override fun toString(): String = "LegadoMainDispatcher.immediate"
    }
}
