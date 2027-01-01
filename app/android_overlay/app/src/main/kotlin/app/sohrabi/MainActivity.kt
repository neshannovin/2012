package app.sohrabi

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import app.sohrabi.core.mobile.Mobile
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.FutureTask

class MainActivity : FlutterActivity() {
    private var picker: MethodChannel.Result? = null
    private var channel: MethodChannel? = null
    private var pendingVpnResult: MethodChannel.Result? = null
    private var pendingLink: String? = null
    private val main = Handler(Looper.getMainLooper())
    private val pendingProbes = ConcurrentHashMap.newKeySet<FutureTask<Unit>>()
    @Volatile private var disposed = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pendingLink = intent?.dataString
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "app.sohrabi/core")
        channel = ch
        ch.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "prepareVpn" -> {
                        if (pendingVpnResult != null) {
                            result.error("busy", "VPN consent is already open", null)
                        } else {
                            requestNotificationPermission()
                            val prepare = VpnService.prepare(this)
                            if (prepare == null) result.success(true) else {
                                pendingVpnResult = result
                                // FlutterActivity's consent callback remains compatible down to minSdk.
                                @Suppress("DEPRECATION")
                                startActivityForResult(prepare, REQ_VPN)
                            }
                        }
                    }
                    "start" -> {
                        val args = StartArgs(
                            profile = call.argument<String>("profile") ?: "",
                            mode = call.argument<String>("mode") ?: "vpn",
                            splitMode = call.argument<String>("splitMode") ?: "off",
                            apps = ArrayList(call.argument<List<String>>("apps") ?: emptyList()),
                        )
                        require(args.mode in listOf("vpn", "proxy")) { "Invalid connection mode" }
                        require(args.splitMode in listOf("off", "include", "exclude")) { "Invalid split mode" }
                        if (args.mode == "vpn" && VpnService.prepare(this) != null) {
                            result.error("vpn_permission", "Call prepareVpn before start", null)
                        } else {
                            requestNotificationPermission()
                            SohrabiVpnService.start(this, args)
                            // Accepted, not connected: the status JSON carries the actual state.
                            result.success(true)
                        }
                    }
                    "stop" -> {
                        SohrabiVpnService.stop(this) { stopped ->
                            main.post {
                                if (!disposed) {
                                    if (stopped) result.success(true)
                                    else result.error("STOP", "Native shutdown failed", null)
                                }
                            }
                        }
                    }
                    "updateRoutes" -> {
                        val body = call.arguments as String
                        background(result) { Mobile.updateRoutes(body); true }
                    }
                    "status" -> background(result) { SohrabiVpnService.statusJSON() }
                    "logs" -> {
                        val after = (call.argument<Number>("after") ?: 0).toLong()
                        val max = (call.argument<Number>("max") ?: 500).toLong().coerceIn(1, 2000)
                        background(result) { Mobile.logs(after, max) }
                    }
                    "clearLogs" -> background(result) { Mobile.clearLogs(); true }
                    "scanStart" -> {
                        val profile = call.argument<String>("profile") ?: ""
                        background(result) { Mobile.scanStart(profile); true }
                    }
                    "scanStatus" -> background(result) { Mobile.scanStatus() }
                    "scanStop" -> background(result) { Mobile.scanStop(); true }
                    "importLinks" -> {
                        val text = call.argument<String>("text") ?: ""
                        // Parsing is pure Go. A missing optional runtime asset must
                        // not block discovery, Stop or a pending VPN start.
                        CoreRuntime.imports.execute {
                            if (disposed) return@execute
                            try {
                                val json = Mobile.importLinks(text)
                                main.post { if (!disposed) result.success(json) }
                            } catch (_: Exception) {
                                main.post {
                                    if (!disposed) result.error("IMPORT", "No supported profiles", null)
                                }
                            }
                        }
                    }
                    "ping" -> {
                        val profile = call.argument<String>("profile") ?: ""
                        backgroundProbe(result, isPing = true) { Mobile.ping(profile) }
                    }
                    "pickDns" -> {
                        if (picker != null) result.error("busy", "File picker active", null)
                        else {
                            picker = result
                            try {
                                startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                                    addCategory(Intent.CATEGORY_OPENABLE)
                                    type = "*/*"
                                }, 4208)
                            } catch (e: Exception) { picker = null; throw e }
                        }
                    }
                    "vault" -> {
                        val seal = call.argument<Boolean>("seal") == true
                        val purpose = call.argument<String>("purpose") ?: ""
                        val value = call.argument<String>("value") ?: ""
                        background(result) { DeviceVault.transform(seal, purpose, value) }
                    }
                    "cloudSetup" -> {
                        val body = call.argument<String>("body") ?: ""
                        backgroundProbe(result) { Mobile.cloudSetup(body) }
                    }
                    "radarRead" -> {
                        val body = call.argument<String>("body") ?: ""
                        backgroundProbe(result) { Mobile.radarRead(body) }
                    }
                    "pingInfo" -> {
                        val profile = call.argument<String>("profile") ?: ""
                        val geo = call.argument<Boolean>("geo") ?: true
                        backgroundProbe(result, isPing = true) { Mobile.pingInfo(profile, geo) }
                    }
                    "capabilities" -> background(result) { Mobile.capabilities() }
                    "leakCheck" -> backgroundProbe(result) { Mobile.leakCheck() }
                    "openVpnSettings" -> {
                        // Always-on + "Block connections without VPN" are explicit user choices.
                        startActivity(Intent(Settings.ACTION_VPN_SETTINGS))
                        result.success(true)
                    }
                    "apps" -> background(result) { listApps() }
                    "takeLink" -> {
                        result.success(pendingLink)
                        pendingLink = null
                    }
                    "version" -> background(result) { Mobile.version() }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("sohrabi", e.message ?: e.javaClass.simpleName, null)
            }
        }
    }

    private fun background(result: MethodChannel.Result, work: () -> Any?) {
        val ctx = applicationContext
        CoreRuntime.io.execute {
            if (disposed) return@execute
            try {
                CoreRuntime.ensureInit(ctx)
            } catch (e: Exception) {
                main.post {
                    if (!disposed) result.error("CORE", e.message ?: e.javaClass.simpleName, null)
                }
                return@execute
            }
            try {
                val value = work()
                main.post { if (!disposed) result.success(value) }
            } catch (e: Exception) {
                main.post {
                    if (!disposed) result.error("sohrabi", e.message ?: e.javaClass.simpleName, null)
                }
            }
        }
    }

    private fun backgroundProbe(result: MethodChannel.Result, isPing: Boolean = false, work: () -> Any?) {
        val ctx = applicationContext
        val generation = CoreRuntime.generation
        CoreRuntime.io.execute {
            if (disposed) return@execute
            try {
                CoreRuntime.ensureInit(ctx)
            } catch (e: Exception) {
                main.post { if (!disposed) result.error("CORE", e.message ?: e.javaClass.simpleName, null) }
                return@execute
            }
            lateinit var task: FutureTask<Unit>
            task = FutureTask(Callable {
                try {
                    if (generation != CoreRuntime.generation) {
                        main.post { if (!disposed) result.error("CANCELLED", "Session ended", null) }
                    } else if (!disposed) {
                        // Go uses separate, bounded sessions for probes; never touches the TUN.
                        val value = work()
                        main.post { if (!disposed) result.success(value) }
                    }
                } catch (e: Exception) {
                    // Only this Go prefix denotes a real network probe failure. Unsupported
                    // binaries and config parsing must not poison profile scoring/pruning.
                    val code = if (isPing && e.message.orEmpty().contains("probe_failed:")) {
                        "PROBE_FAILED"
                    } else "CORE"
                    main.post { if (!disposed) result.error(code, e.message ?: e.javaClass.simpleName, null) }
                } finally {
                    pendingProbes.remove(task)
                }
                Unit
            })
            pendingProbes.add(task)
            if (disposed) {
                task.cancel(true)
                pendingProbes.remove(task)
            } else {
                CoreRuntime.probes.execute(task)
            }
        }
    }

    private fun listApps(): List<Map<String, String>> {
        val pm = packageManager
        // API 33's typed flags replace this overload; remove fallback when minSdk reaches 33.
        val installed = if (Build.VERSION.SDK_INT >= 33) {
            pm.getInstalledApplications(PackageManager.ApplicationInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            pm.getInstalledApplications(0)
        }
        return installed.filter {
            it.packageName != packageName && pm.getLaunchIntentForPackage(it.packageName) != null
        }.map { mapOf("pkg" to it.packageName, "label" to pm.getApplicationLabel(it).toString()) }
    }

    private fun requestNotificationPermission() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_NOTIF)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val link = intent.dataString ?: return
        val ch = channel
        if (ch != null) ch.invokeMethod("onLink", link) else pendingLink = link
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == 4208) {
            val reply = picker ?: return
            picker = null
            val uri = data?.data
            if (resultCode != RESULT_OK || uri == null) reply.success(null)
            else background(reply) {
                require(uri.scheme == "content")
                requireNotNull(contentResolver.openInputStream(uri)).use { input ->
                    val output = java.io.ByteArrayOutputStream()
                    val buf = ByteArray(8192)
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        require(output.size()+n <= 1048576)
                        output.write(buf, 0, n)
                    }
                    output.toByteArray()
                }
            }
            return
        }
        if (requestCode == REQ_VPN) {
            pendingVpnResult?.success(resultCode == RESULT_OK)
            pendingVpnResult = null
        }
    }

    override fun onDestroy() {
        disposed = true
        // Queued probes are cancelled; in-flight native calls have Go-side timeouts and their
        // late results are discarded. Thread interruption alone cannot cancel a gomobile call.
        pendingProbes.forEach { it.cancel(true) }
        pendingProbes.clear()
        pendingVpnResult?.error("cancelled", "Activity closed during VPN consent", null)
        pendingVpnResult = null
        channel?.setMethodCallHandler(null)
        channel = null
        super.onDestroy()
    }

    companion object {
        private const val REQ_VPN = 4201
        private const val REQ_NOTIF = 4202
    }
}
