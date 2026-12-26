package com.kelpie.browser.network

import okhttp3.ConnectionPool
import okhttp3.Dispatcher
import okhttp3.OkHttpClient
import java.util.concurrent.TimeUnit

/**
 * Shared OkHttpClient base for all Android Kelpie subsystems so HTTP traffic
 * shares a single bounded connection pool, SSL session cache, and dispatcher.
 */
object KelpieHttpClient {
    private val pool = ConnectionPool(4, 2, TimeUnit.MINUTES)
    private val dispatcher =
        Dispatcher().apply {
            maxRequests = 16
            maxRequestsPerHost = 6
        }

    val shared: OkHttpClient =
        OkHttpClient
            .Builder()
            .connectionPool(pool)
            .dispatcher(dispatcher)
            .build()

    fun evictIdleConnections() {
        // Closing pooled TLS sockets sends close_notify and triggers StrictMode on the main thread.
        dispatcher.executorService.execute {
            pool.evictAll()
        }
    }
}
