package io.legado.app.utils

import com.leaflow.legado.spi.RequestContext
import com.leaflow.legado.spi.TaskCancellationRegistry
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.buffer
import kotlinx.coroutines.flow.channelFlow
import kotlinx.coroutines.flow.flatMapMerge
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.sync.Semaphore

// LEAFLOW-SEAM: Pure Kotlin Flow concurrency helpers from upstream FlowExtensions.kt
// (Android Lifecycle/Room repeatOnLifecycle removed; optional RequestContext.batchProgressSink hook
// and per-item TaskCancellationRegistry.withChildCancellation in batch mode)
@OptIn(ExperimentalCoroutinesApi::class)
inline fun <T> Flow<T>.onEachParallel(
    concurrency: Int,
    crossinline action: suspend (T) -> Unit
): Flow<T> = flatMapMerge(concurrency.coerceAtLeast(1)) { value ->
    flow {
        if (RequestContext.current()?.isBatchMode == true) {
            TaskCancellationRegistry.withChildCancellation { action(value) }
        } else {
            action(value)
        }
        emit(value)
    }
}.buffer(0)

@OptIn(ExperimentalCoroutinesApi::class)
inline fun <T> Flow<T>.onEachParallelSafe(
    concurrency: Int,
    crossinline action: suspend (T) -> Unit
): Flow<T> = flatMapMerge(concurrency.coerceAtLeast(1)) { value ->
    flow {
        try {
            if (RequestContext.current()?.isBatchMode == true) {
                TaskCancellationRegistry.withChildCancellation { action(value) }
            } else {
                action(value)
            }
        } catch (_: Throwable) {
            currentCoroutineContext().ensureActive()
        }
        emit(value)
    }
}.buffer(0)

@OptIn(ExperimentalCoroutinesApi::class)
inline fun <T, R> Flow<T>.mapParallel(
    concurrency: Int,
    crossinline transform: suspend (T) -> R
): Flow<R> = flatMapMerge(concurrency.coerceAtLeast(1)) { value ->
    flow {
        val result = if (RequestContext.current()?.isBatchMode == true) {
            TaskCancellationRegistry.withChildCancellation { transform(value) }
        } else {
            transform(value)
        }
        emit(result)
    }
}.buffer(0)

@OptIn(ExperimentalCoroutinesApi::class)
inline fun <T, R> Flow<T>.mapParallelSafe(
    concurrency: Int,
    crossinline transform: suspend (T) -> R
): Flow<R> = flatMapMerge(concurrency.coerceAtLeast(1)) { value ->
    flow {
        var succeeded = false
        try {
            val result = if (RequestContext.current()?.isBatchMode == true) {
                TaskCancellationRegistry.withChildCancellation { transform(value) }
            } else {
                transform(value)
            }
            succeeded = true
            emit(result)
        } catch (_: Throwable) {
            currentCoroutineContext().ensureActive()
        } finally {
            RequestContext.current()?.batchProgressSink?.onItemFinished(succeeded)
        }
    }
}.buffer(0)

inline fun <T> Flow<T>.onEachIndexed(
    crossinline action: suspend (index: Int, T) -> Unit
): Flow<T> = flow {
    var index = 0
    collect { value ->
        action(index++, value)
        emit(value)
    }
}

inline fun <T, R> Flow<T>.mapIndexed(
    crossinline action: suspend (index: Int, T) -> R
): Flow<R> = flow {
    var index = 0
    collect { value ->
        emit(action(index++, value))
    }
}

inline fun <T, R> Flow<T>.mapAsync(
    concurrency: Int,
    crossinline transform: suspend (T) -> R
): Flow<R> = if (concurrency <= 1) {
    map { transform(it) }
} else {
    Semaphore(concurrency).let { semaphore ->
        channelFlow {
            collect {
                semaphore.acquire()
                send(async { transform(it) })
            }
        }.map {
            it.await()
        }.onEach { semaphore.release() }
    }.buffer(0)
}
