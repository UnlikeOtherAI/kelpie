package com.kelpie.browser.browser

import android.app.ActivityManager
import android.content.ComponentCallbacks2
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import com.kelpie.browser.ai.LocalInference
import com.kelpie.browser.connect.NessieConnection
import com.kelpie.browser.network.KelpieHttpClient
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * Coordinates MRU background tab hibernation and Android ComponentCallbacks2
 * memory-pressure trimming, mirroring `core/apple/ios/Browser/TabStore+Memory.swift`.
 */
class TabMemoryManager(
    private val tabStore: TabStore,
) {
    private val handler = Handler(Looper.getMainLooper())
    private val ioScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var running = false
    private val mediaProbePending = mutableSetOf<String>()

    private val maintenanceTask =
        object : Runnable {
            override fun run() {
                if (!running) return
                performMaintenance()
                handler.postDelayed(this, MAINTENANCE_INTERVAL_MS)
            }
        }

    fun start() {
        if (running) return
        running = true
        handler.postDelayed(maintenanceTask, MAINTENANCE_INTERVAL_MS)
    }

    fun stop() {
        running = false
        handler.removeCallbacks(maintenanceTask)
        mediaProbePending.clear()
    }

    internal fun foregroundWarmBackgroundLimit(): Int {
        val manager = tabStore.context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        val info = ActivityManager.MemoryInfo()
        manager?.getMemoryInfo(info)
        return if (info.totalMem > 0L && info.totalMem < HIGH_RAM_THRESHOLD_BYTES) 1 else 2
    }

    fun hasActiveAgentLease(
        tab: BrowserTab,
        nowMs: Long = SystemClock.elapsedRealtime(),
    ): Boolean {
        val touched = tab.lastAgentActivityAtMs ?: return false
        return (nowMs - touched) < AGENT_ACTIVITY_PROTECTION_MS
    }

    fun performMaintenance(nowMs: Long = SystemClock.elapsedRealtime()) {
        val warmLimit = foregroundWarmBackgroundLimit()
        val backgroundLive = backgroundLiveTabsSortedByRecency()
        if (backgroundLive.isEmpty()) return

        backgroundLive.forEachIndexed { index, tab ->
            if (hasActiveAgentLease(tab, nowMs)) return@forEachIndexed
            val idleMs = nowMs - tab.lastActiveAtMs
            val exceedsWarm = index >= warmLimit && idleMs >= EXCESS_BACKGROUND_DISCARD_DELAY_MS
            val exceedsDeepIdle = index >= 1 && idleMs >= DEEP_IDLE_DISCARD_DELAY_MS
            if (exceedsWarm || exceedsDeepIdle) {
                hibernateTabIfSafe(tab)
            }
        }
    }

    /** Reclaim memory when the host Activity stops or enters the background. */
    fun handleBackgrounded() {
        tabStore.discardPreviews()
        hibernateBackgroundTabs(keepWarm = 0)
        NetworkTrafficStore.trimMemory()
        KelpieHttpClient.evictIdleConnections()
        ioScope.launch { LocalInference.unloadIfIdle() }
    }

    /** Tiered response to Android's ComponentCallbacks2.onTrimMemory levels. */
    @Suppress("DEPRECATION")
    fun handleTrimMemory(level: Int) {
        when {
            level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL ||
                level >= ComponentCallbacks2.TRIM_MEMORY_COMPLETE -> {
                tabStore.discardPreviews()
                hibernateBackgroundTabs(keepWarm = 0)
                tabStore.tabs.value.forEach { it.diagnostics.trimMemory() }
                tabStore.activeTab?.liveWebView?.clearCache(false)
                NetworkTrafficStore.trimMemory()
                KelpieHttpClient.evictIdleConnections()
                ioScope.launch { LocalInference.unloadImmediately() }
            }
            level >= ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN ||
                level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE -> {
                tabStore.discardPreviews()
                val keepWarm = if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW) 0 else 1
                hibernateBackgroundTabs(keepWarm = keepWarm)
                tabStore.tabs.value.forEach { it.diagnostics.trimMemory() }
                NetworkTrafficStore.trimMemory()
                KelpieHttpClient.evictIdleConnections()
                ioScope.launch { LocalInference.unloadIfIdle() }
            }
        }
    }

    internal fun hibernateBackgroundTabs(keepWarm: Int) {
        val backgroundLive = backgroundLiveTabsSortedByRecency()
        backgroundLive.drop(keepWarm.coerceAtLeast(0)).forEach(::hibernateTabIfSafe)
    }

    private fun backgroundLiveTabsSortedByRecency(): List<BrowserTab> {
        val activeId = tabStore.activeTabId.value
        return tabStore.tabs.value
            .filter { it.id != activeId && it.hasLiveWebView }
            .sortedByDescending { it.lastActiveAtMs }
    }

    internal fun isSyncSafeToHibernate(
        tab: BrowserTab,
        nowMs: Long = SystemClock.elapsedRealtime(),
    ): Boolean {
        val wv = tab.liveWebView ?: return false
        if (tab.id == tabStore.activeTabId.value) return false
        if (hasActiveAgentLease(tab, nowMs)) return false
        if (tab.isLoading || tab.certificateWarning != null) return false
        if (NessieConnection.isTabPinned(tab.id)) return false
        val activeDialog = tabStore.handlerContext.dialogState.current
        if (activeDialog?.tabId == tab.id) return false
        if (tabStore.popupPresenter?.hasPopupFor(wv) == true) return false
        if (BrowserDownloads.hasActiveDownload(tab.id)) return false
        if (tabStore.microphonePermission?.hasPendingFor(wv) == true) return false
        return true
    }

    /**
     * Checks synchronous guards and asynchronously probes the background WebView
     * for active audio/video playback (fail-closed) before discarding it.
     */
    internal fun hibernateTabIfSafe(tab: BrowserTab) {
        if (!isSyncSafeToHibernate(tab)) return
        val wv = tab.liveWebView ?: return
        if (!mediaProbePending.add(tab.id)) return

        try {
            wv.evaluateJavascript(MEDIA_PLAYBACK_PROBE_JS) { raw ->
                mediaProbePending.remove(tab.id)
                // Fail-closed: only discard when JS explicitly reports "false".
                if (raw?.trim() != "false") return@evaluateJavascript
                if (!isSyncSafeToHibernate(tab) || tab.liveWebView !== wv) return@evaluateJavascript
                val detached = tab.detachForHibernation(preserveState = true) ?: return@evaluateJavascript
                tabStore.teardownWebView(detached)
            }
        } catch (_: Throwable) {
            mediaProbePending.remove(tab.id)
        }
    }

    companion object {
        private const val MAINTENANCE_INTERVAL_MS = 10_000L
        internal const val EXCESS_BACKGROUND_DISCARD_DELAY_MS = 12_000L
        internal const val DEEP_IDLE_DISCARD_DELAY_MS = 25_000L
        internal const val AGENT_ACTIVITY_PROTECTION_MS = 300_000L
        private const val HIGH_RAM_THRESHOLD_BYTES = 6L * 1024L * 1024L * 1024L

        private const val MEDIA_PLAYBACK_PROBE_JS =
            """
            (function() {
                try {
                    if (navigator.mediaSession && navigator.mediaSession.playbackState === 'playing') return true;
                    function hasPlaying(root) {
                        if (!root || !root.querySelectorAll) return false;
                        var media = root.querySelectorAll('audio,video');
                        for (var i = 0; i < media.length; i++) {
                            if (!media[i].paused && !media[i].ended && media[i].readyState > 0) return true;
                        }
                        var all = root.querySelectorAll('*');
                        for (var j = 0; j < all.length; j++) {
                            if (all[j].shadowRoot && hasPlaying(all[j].shadowRoot)) return true;
                        }
                        if (root.querySelectorAll) {
                            var frames = root.querySelectorAll('iframe');
                            for (var k = 0; k < frames.length; k++) {
                                try {
                                    if (frames[k].contentDocument && hasPlaying(frames[k].contentDocument)) return true;
                                } catch (e) {}
                            }
                        }
                        return false;
                    }
                    return hasPlaying(document);
                } catch (e) {
                    return true;
                }
            })()
            """
    }
}
