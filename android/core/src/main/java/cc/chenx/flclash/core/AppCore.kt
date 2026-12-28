package cc.chenx.flclash.core

import com.google.gson.JsonObject
import com.google.gson.JsonParser
import java.net.InetSocketAddress

/**
 * The Core the app and its services call: the Go [Core], or the concord [ConcordCore] when the
 * build sets `android_core: concord` (BuildConfig.CONCORD_CORE). Callers keep the Go shapes and
 * the concord side translates them, so VpnService, keep-alive and the state machine stay as they
 * were. Nothing here touches the Go [Core] object in a concord build, so libcore.so is never loaded.
 */
object AppCore {
    val isConcord: Boolean = BuildConfig.CONCORD_CORE

    private val trafficLock = Any()
    private var trafficWatch: TrafficWatch? = null

    @Volatile
    private var lastInterface: String? = null

    fun forceGC() {
        if (isConcord) ConcordCore.forceGC() else Core.forceGC()
    }

    /** Loads the concord Core (JNI_OnLoad starts it) before Dart opens its FFI session. */
    fun load() {
        if (isConcord) ConcordCore.load()
    }

    /** Ends the FFI session Dart opened, when its engine goes away without closing it. */
    fun closeSession(session: Long) {
        if (isConcord && session != 0L) NativeCore.close(session)
    }

    fun startTun(
        fd: Int,
        protect: (Int) -> Boolean,
        resolveUid: (protocol: Int, source: InetSocketAddress, target: InetSocketAddress) -> Int,
        resolvePackage: (uid: Int) -> String,
        options: Core.TunOptions,
    ): Boolean {
        if (!isConcord) return Core.startTun(fd, protect, resolveUid, resolvePackage, options)
        // concord owns the descriptor from the adoption on and throws on a refusal.
        ConcordCore.startTun(fd, protect, resolveUid, resolvePackage, concordTunOptions(options))
        return true
    }

    fun stopTun() {
        if (isConcord) ConcordCore.stopTun() else Core.stopTun()
    }

    /** False when the concord session is not open yet: the caller keeps the list and tries again. */
    fun updateDns(dnsList: List<String>): Boolean {
        if (!isConcord) {
            Core.updateDNS(dnsList.joinToString(","))
            return true
        }
        return ConcordCore.updateNetwork(dnsList, false)
    }

    /** concord has no gateway: only a move to another interface closes the connections over the old one. */
    fun updateNetwork(interfaceName: String, gateway: String) {
        if (!isConcord) {
            Core.updateNetwork(interfaceName, gateway)
            return
        }
        if (interfaceName.isEmpty()) return
        val previous = lastInterface
        lastInterface = interfaceName
        if (previous != null && previous != interfaceName) ConcordCore.updateNetwork(null, true)
    }

    /** Current rates in bytes per second, (up, down). */
    fun traffic(onlyStatisticsProxy: Boolean): Pair<Long, Long> {
        if (!isConcord) return parseGoTraffic(Core.getTraffic(onlyStatisticsProxy))
        synchronized(trafficLock) {
            var watch = trafficWatch
            if (watch == null || watch.lost || watch.onlyProxy != onlyStatisticsProxy) {
                watch?.close()
                watch = TrafficWatch(onlyStatisticsProxy)
                trafficWatch = watch
            }
            return watch.latest
        }
    }

    /** The Go Core throws as it always did; concord reports its failure in the result. */
    fun startListener(): Result<Unit> {
        if (isConcord) return ConcordCore.startListener()
        Core.startListener()
        return Result.success(Unit)
    }

    fun stopListener() {
        if (!isConcord) {
            Core.stopListener()
            return
        }
        synchronized(trafficLock) {
            trafficWatch?.close()
            trafficWatch = null
        }
        ConcordCore.stopListener()
    }

    /** The Go method-call bridge; a concord build answers Dart over its own frame channel instead. */
    fun invokeMethod(
        data: String,
        callback: (String?) -> Unit,
    ) {
        if (isConcord) throw UnsupportedOperationException("the concord core takes calls over its frame channel")
        Core.invokeMethod(data, callback)
    }

    fun updateEventListener(callback: ((String?) -> Unit)?) {
        if (!isConcord) Core.updateEventListener(callback)
    }

    /** [callback] gets an empty string on success and the reason otherwise, as the Go Core answers. */
    fun quickSetup(
        initParams: String,
        setupParams: String,
        callback: (String) -> Unit,
    ) {
        if (!isConcord) {
            Core.quickSetup(initParams, setupParams) { result -> callback(result.orEmpty()) }
            return
        }
        val init: String
        val replay: String
        try {
            init = concordInitParams(initParams)
            replay = concordReplay(setupParams)
        } catch (error: Exception) {
            callback(failureText(error))
            return
        }
        ConcordCore.quickSetup(init, replay, trustsCa = { false }) { error ->
            callback(error?.let(::failureText).orEmpty())
        }
    }

    private class TrafficWatch(val onlyProxy: Boolean) {
        @Volatile
        var lost = false

        @Volatile
        var latest: Pair<Long, Long> = 0L to 0L

        private val handle: AutoCloseable? =
            runCatching {
                ConcordCore.watchTraffic(onlyProxy, { lost = true }) { up, down -> latest = up to down }
            }.onFailure { lost = true }.getOrNull()

        fun close() {
            runCatching { handle?.close() }
        }
    }
}

private fun failureText(error: Throwable): String =
    error.message?.takeIf { it.isNotBlank() } ?: error.javaClass.simpleName.ifEmpty { "core setup failed" }

private fun String.csv(): List<String> = split(",").map { it.trim() }.filter { it.isNotEmpty() }

/** The Go tun options as concord's `tun.start` takes them; stack and ICMP/NAT switches are not concord's to set here. */
internal fun concordTunOptions(options: Core.TunOptions): TunOptions =
    TunOptions(
        mtu = options.mtu,
        address = options.address.csv(),
        dns = options.dns.csv(),
        congestionController = options.congestionController.takeIf { it.isNotEmpty() },
    )

/** The Go `{"home-dir","version"}` init params as concord's `core.init` `{"home","sdkInt"}`. */
internal fun concordInitParams(goInit: String): String {
    val go = JsonParser.parseString(goInit).asJsonObject
    val home = go.get("home-dir")?.takeUnless { it.isJsonNull }?.asString
    require(!home.isNullOrEmpty()) { "init params have no home-dir" }
    return JsonObject().apply {
        addProperty("home", home)
        go.get("version")?.takeUnless { it.isJsonNull }?.let { addProperty("sdkInt", it.asInt) }
    }.toString()
}

/**
 * The Go setup params `{"test-url","selected-map"}` as a concord replay: the home's saved apply
 * when there is one, else the home's config.yaml with this selection and test URL.
 */
internal fun concordReplay(goSetup: String): String {
    val go = JsonParser.parseString(goSetup).asJsonObject
    val selection = (go.get("selected-map") as? JsonObject)?.deepCopy() ?: JsonObject()
    val testUrl = go.get("test-url")?.takeUnless { it.isJsonNull }?.asString.orEmpty()
    val legacy = JsonObject().apply {
        add("selection", selection)
        add("options", JsonObject().apply { addProperty("testUrl", testUrl) })
    }
    return JsonObject().apply {
        add("platform", JsonObject())
        add("legacy", legacy)
    }.toString()
}

internal fun parseGoTraffic(json: String): Pair<Long, Long> {
    val traffic = JsonParser.parseString(json).asJsonObject
    return traffic.get("up").asLong to traffic.get("down").asLong
}
