package codes.liamzhao.javhub_desktop

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.net.DatagramPacket
import java.net.HttpURLConnection
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.MulticastSocket
import java.net.NetworkInterface
import java.net.SocketAddress
import java.net.SocketTimeoutException
import java.net.URL
import java.util.concurrent.Executors

/**
 * 投屏 on Android: finding the TVs (SSDP) and giving them commands (HTTP) over the Wi-Fi itself.
 *
 * An app's sockets go by the phone's default network. That is mobile data when the Wi-Fi has no
 * internet (a hotel room's casting Wi-Fi: the phone keeps using mobile data), or a VPN. Neither
 * reaches a TV, while the phone's own casting (a system app) does. Bound to the Wi-Fi network,
 * an app's sockets reach it too.
 */
class CastNet(private val context: Context) {
    private val pool = Executors.newCachedThreadPool()
    private val main = Handler(Looper.getMainLooper())
    private var multicastLock: WifiManager.MulticastLock? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "info" -> result.success(info())
            "search" -> background(result) { search(call) }
            "http" -> background(result) { http(call) }
            else -> result.notImplemented()
        }
    }

    private fun background(result: MethodChannel.Result, work: () -> Any?) {
        pool.execute {
            try {
                val out = work()
                main.post { result.success(out) }
            } catch (e: Exception) {
                val why = e.message ?: e.javaClass.simpleName
                main.post { result.error("net", why, null) }
            }
        }
    }

    private fun cm() = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

    /** The Wi-Fi (or a wired network: a TV box), whichever network is the default. */
    @Suppress("DEPRECATION")
    private fun lan(): Network? {
        val cm = cm()
        var wired: Network? = null
        for (n in cm.allNetworks) {
            val caps = cm.getNetworkCapabilities(n) ?: continue
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) return n
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) wired = n
        }
        return wired
    }

    /** What the search goes by (shown when no TV is found): the Wi-Fi, its addresses, the default network. */
    @Suppress("DEPRECATION")
    private fun info(): Map<String, Any?> {
        val cm = cm()
        val n = lan()
        val lp = n?.let { cm.getLinkProperties(it) }
        val caps = n?.let { cm.getNetworkCapabilities(it) }
        val vpn = cm.allNetworks.any { cm.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true }
        return mapOf(
            "lan" to (n != null),
            "iface" to lp?.interfaceName,
            "addresses" to (lp?.linkAddresses?.mapNotNull { (it.address as? Inet4Address)?.hostAddress } ?: emptyList<String>()),
            "isDefault" to (n != null && n == cm.activeNetwork),
            "internet" to (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true),
            "vpn" to vpn,
        )
    }

    /**
     * Sends the M-SEARCH [messages] to 239.255.255.250:1900 over the Wi-Fi (again at each of
     * resendMs), and collects the answers for timeoutMs. It also listens on 1900 for the TVs'
     * own announcements (NOTIFY), where the phone lets it.
     */
    private fun search(call: MethodCall): Map<String, Any?> {
        val n = lan() ?: throw IllegalStateException("没有连接 Wi-Fi")
        val messages = call.argument<List<String>>("messages") ?: emptyList()
        val timeout = (call.argument<Int>("timeoutMs") ?: 4000).toLong()
        val sendAt = ArrayDeque((listOf(0) + (call.argument<List<Int>>("resendMs") ?: listOf(800, 2000))).map { it.toLong() })
        val iface = cm().getLinkProperties(n)?.interfaceName?.let { NetworkInterface.getByName(it) }
        val group = InetAddress.getByName("239.255.255.250")
        val answers = ArrayList<Map<String, Any?>>()
        val problems = ArrayList<String>()
        val start = System.currentTimeMillis()
        val deadline = start + timeout
        holdMulticast(true)
        try {
            // the TVs' announcements
            val listener = Thread {
                try {
                    MulticastSocket(null as SocketAddress?).use { l ->
                        l.reuseAddress = true
                        l.bind(InetSocketAddress(1900))
                        n.bindSocket(l)
                        if (iface != null) l.joinGroup(InetSocketAddress(group, 1900), iface)
                        val buf = ByteArray(8192)
                        while (true) {
                            val left = deadline - System.currentTimeMillis()
                            if (left <= 0) break
                            l.soTimeout = left.toInt().coerceAtLeast(1)
                            val p = DatagramPacket(buf, buf.size)
                            try {
                                l.receive(p)
                            } catch (_: SocketTimeoutException) {
                                break
                            }
                            val text = String(p.data, 0, p.length, Charsets.ISO_8859_1)
                            if (text.startsWith("NOTIFY")) synchronized(answers) { answers.add(mapOf("from" to p.address.hostAddress, "text" to text)) }
                        }
                    }
                } catch (e: Exception) {
                    synchronized(problems) { problems.add("listen: ${e.message ?: e.javaClass.simpleName}") }
                }
            }
            listener.start()
            // the search, and its answers
            MulticastSocket(null as SocketAddress?).use { s ->
                s.reuseAddress = true
                s.bind(InetSocketAddress(0))
                n.bindSocket(s)
                if (iface != null) s.networkInterface = iface
                s.timeToLive = 4
                val buf = ByteArray(8192)
                while (true) {
                    val now = System.currentTimeMillis() - start
                    while (sendAt.isNotEmpty() && sendAt.first() <= now) {
                        sendAt.removeFirst()
                        for (m in messages) {
                            val b = m.toByteArray(Charsets.ISO_8859_1)
                            try {
                                s.send(DatagramPacket(b, b.size, group, 1900))
                            } catch (e: Exception) {
                                synchronized(problems) { problems.add("send: ${e.message ?: e.javaClass.simpleName}") }
                            }
                        }
                    }
                    val left = timeout - now
                    if (left <= 0) break
                    val next = sendAt.firstOrNull()?.let { it - now } ?: left
                    s.soTimeout = minOf(left, next).toInt().coerceAtLeast(1)
                    val p = DatagramPacket(buf, buf.size)
                    try {
                        s.receive(p)
                        val text = String(p.data, 0, p.length, Charsets.ISO_8859_1)
                        synchronized(answers) { answers.add(mapOf("from" to p.address.hostAddress, "text" to text)) }
                    } catch (_: SocketTimeoutException) {
                    }
                }
            }
            listener.join(1000)
        } finally {
            holdMulticast(false)
        }
        return mapOf(
            "answers" to synchronized(answers) { ArrayList(answers) },
            "problems" to synchronized(problems) { problems.distinct() },
        )
    }

    /** Wi-Fi drops multicast to save power unless an app holds this: held while searching. */
    private fun holdMulticast(on: Boolean) {
        try {
            val lock = multicastLock ?: (context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager)
                .createMulticastLock("javhub-cast").also { it.setReferenceCounted(false); multicastLock = it }
            if (on) lock.acquire() else if (lock.isHeld) lock.release()
        } catch (_: Exception) {
        }
    }

    /** One HTTP request over the Wi-Fi (a TV's description, a command to it): its status and body. */
    private fun http(call: MethodCall): Map<String, Any?> {
        val n = lan() ?: throw IllegalStateException("没有连接 Wi-Fi")
        val url = call.argument<String>("url") ?: throw IllegalArgumentException("no url")
        val c = n.openConnection(URL(url)) as HttpURLConnection
        try {
            val timeout = call.argument<Int>("timeoutMs") ?: 6000
            c.connectTimeout = timeout
            c.readTimeout = timeout
            c.instanceFollowRedirects = false
            c.useCaches = false
            c.requestMethod = call.argument<String>("method") ?: "GET"
            call.argument<Map<String, String>>("headers")?.forEach { (k, v) -> c.setRequestProperty(k, v) }
            val body = call.argument<String>("body")
            if (body != null) {
                val b = body.toByteArray(Charsets.UTF_8)
                c.doOutput = true
                c.setFixedLengthStreamingMode(b.size)
                c.outputStream.use { it.write(b) }
            }
            val code = c.responseCode
            val stream = if (code >= 400) c.errorStream else c.inputStream
            val text = stream?.use { String(it.readBytes(), Charsets.UTF_8) } ?: ""
            return mapOf("status" to code, "body" to text)
        } finally {
            c.disconnect()
        }
    }
}
