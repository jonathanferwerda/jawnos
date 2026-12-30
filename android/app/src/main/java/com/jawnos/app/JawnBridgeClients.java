package com.jawnos.app;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Semaphore;
import java.util.concurrent.SynchronousQueue;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * The device bridge's connection threads.
 *
 * A connection is served on its own thread and that thread waits for the next
 * request on it, so a client that keeps its socket open - the manager does, one
 * per worker - parks a thread for as long as it stays connected. A fixed pool
 * therefore caps how many clients can be *connected*, not how many are busy: a
 * handful of idle sockets plus any long call filled the old eight threads and
 * every other caller then waited for a thread to free (observed on the phone as
 * ten lost calls in a row, then a burst of answers).
 *
 * So the pool grows with the connections instead of capping them, and a permit
 * caps the connections themselves. A refused connection is closed rather than
 * queued: a caller that gets no thread learns at once that the bridge is full,
 * which is the same answer a timeout gives it, only faster.
 *
 * The threads are daemon, named ({@code jawn-device-client-N}) and an idle one
 * goes away after {@link #IDLE_SECONDS} seconds, instead of the cached pool's
 * default minute, so a burst of short-lived connections does not leave a pile
 * of parked threads in a process dump (the app's thread count is a battery and
 * memory cost).
 *
 * No Android types here: {@code JawnBridgeClientsTest} drives it on a plain
 * JVM and pins that a busy or parked connection does not stop the next one.
 */
final class JawnBridgeClients {

    /** Seconds an unused connection thread waits for another connection. */
    static final long IDLE_SECONDS = 15L;
    /** Name prefix on every connection thread (a process dump shows it). */
    static final String THREAD_PREFIX = "jawn-device-client-";

    private final ExecutorService pool;
    private final Semaphore permits;

    JawnBridgeClients(int maxConnections) {
        int max = maxConnections > 0 ? maxConnections : 1;
        permits = new Semaphore(max);
        pool = new ThreadPoolExecutor(0, max, IDLE_SECONDS, TimeUnit.SECONDS,
                new SynchronousQueue<Runnable>(), new ThreadFactory() {
                    private final AtomicInteger next = new AtomicInteger(1);

                    @Override public Thread newThread(Runnable run) {
                        Thread t = new Thread(run, THREAD_PREFIX + next.getAndIncrement());
                        t.setDaemon(true);
                        return t;
                    }
                });
    }

    /**
     * Serve one connection on its own thread. False when the bridge is already
     * at its connection limit; the caller closes the socket, and the thread is
     * released when the connection ends.
     */
    boolean serve(Runnable connection) {
        if (connection == null) return false;
        if (!permits.tryAcquire()) return false;
        try {
            pool.execute(() -> {
                try {
                    connection.run();
                } finally {
                    permits.release();
                }
            });
        } catch (Throwable gone) {
            // The executor refused it (shutdown): give the permit back.
            permits.release();
            return false;
        }
        return true;
    }

    void shutdown() {
        pool.shutdownNow();
    }
}
