package com.tapsend.app

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.os.Build
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.ConnectException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.nio.channels.SelectionKey
import java.nio.channels.Selector
import java.nio.channels.SocketChannel
import java.util.Collections
import java.util.LinkedHashMap
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

object NativeNetworkHelper {
    private val NUD_STATES = setOf(
        "REACHABLE",
        "STALE",
        "DELAY",
        "PROBE",
        "PERMANENT",
        "NOARP",
        "FAILED",
        "INCOMPLETE",
    )

    private val EXCLUDED_IFACE_PREFIXES = listOf("rmnet", "ccmni", "tun", "ppp", "dummy", "lo")

    fun getWifiNetworkInfo(context: Context): Map<String, Any?> {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager

        var wifiNetwork: Network? = null
        var wifiCaps: NetworkCapabilities? = null
        if (cm != null) {
            val active = cm.activeNetwork
            val activeCaps = if (active != null) cm.getNetworkCapabilities(active) else null
            if (activeCaps != null && activeCaps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                wifiNetwork = active
                wifiCaps = activeCaps
            } else {
                @Suppress("DEPRECATION")
                for (net in cm.allNetworks) {
                    val caps = cm.getNetworkCapabilities(net)
                    if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                        wifiNetwork = net
                        wifiCaps = caps
                        break
                    }
                }
            }
        }

        val lp: LinkProperties? = if (cm != null && wifiNetwork != null) cm.getLinkProperties(wifiNetwork) else null
        var localIp = ""
        var prefixLength = 24
        var gatewayIp = ""
        var iface = lp?.interfaceName ?: ""

        if (lp != null) {
            for (linkAddr in lp.linkAddresses) {
                val addr = linkAddr.address
                if (addr is Inet4Address && !addr.isLoopbackAddress && !addr.isLinkLocalAddress) {
                    val host = addr.hostAddress ?: continue
                    if (isValidLanIpv4(host)) {
                        localIp = host
                        prefixLength = linkAddr.prefixLength.coerceIn(8, 30)
                        break
                    }
                }
            }
            for (route in lp.routes) {
                val gw = route.gateway
                if (route.isDefaultRoute && gw is Inet4Address) {
                    val host = gw.hostAddress ?: ""
                    if (isValidLanIpv4(host)) {
                        gatewayIp = host
                        break
                    }
                }
            }
        }

        if (localIp.isEmpty()) {
            try {
                val ifaces = Collections.list(NetworkInterface.getNetworkInterfaces())
                for (ni in ifaces) {
                    if (!ni.isUp || ni.isLoopback) continue
                    val name = ni.name?.lowercase() ?: ""
                    if (EXCLUDED_IFACE_PREFIXES.any { name.startsWith(it) }) continue
                    if (!(name.startsWith("wlan") || name.startsWith("ap") || name.startsWith("swlan") || name.startsWith("eth") || name.startsWith("en"))) {
                        continue
                    }
                    for (ia in ni.interfaceAddresses) {
                        val addr = ia.address
                        if (addr is Inet4Address && !addr.isLoopbackAddress && !addr.isLinkLocalAddress) {
                            val host = addr.hostAddress ?: continue
                            if (isValidLanIpv4(host)) {
                                localIp = host
                                prefixLength = ia.networkPrefixLength.toInt().coerceIn(8, 30)
                                iface = ni.name ?: iface
                                break
                            }
                        }
                    }
                    if (localIp.isNotEmpty()) break
                }
            } catch (_: Throwable) {}
        }

        if (gatewayIp.isEmpty() && wm != null) {
            try {
                @Suppress("DEPRECATION")
                val dhcp = wm.dhcpInfo
                if (dhcp != null && dhcp.gateway != 0) {
                    val ipInt = dhcp.gateway
                    val gw = "${ipInt and 0xff}.${(ipInt shr 8) and 0xff}.${(ipInt shr 16) and 0xff}.${(ipInt shr 24) and 0xff}"
                    if (isValidLanIpv4(gw)) {
                        gatewayIp = gw
                    }
                }
            } catch (_: Throwable) {}
        }

        if (gatewayIp == localIp) {
            gatewayIp = ""
        }

        var ssid = ""
        try {
            val info: WifiInfo? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && wifiCaps?.transportInfo is WifiInfo) {
                wifiCaps.transportInfo as? WifiInfo
            } else {
                @Suppress("DEPRECATION")
                wm?.connectionInfo
            }
            val rawSsid = info?.ssid?.trim() ?: ""
            if (rawSsid.isNotEmpty() && rawSsid != "<unknown ssid>" && rawSsid != "\"<unknown ssid>\"" && rawSsid != "0x") {
                ssid = rawSsid.removePrefix("\"").removeSuffix("\"")
            }
        } catch (_: Throwable) {}

        val connected = localIp.isNotEmpty()
        val signature = if (connected) "$iface|$localIp|$prefixLength|$gatewayIp|$ssid" else ""

        return mapOf(
            "connected" to connected,
            "localIp" to localIp,
            "gatewayIp" to gatewayIp,
            "prefixLength" to prefixLength,
            "ssid" to ssid,
            "iface" to iface,
            "signature" to signature,
        )
    }

    fun getArpNeighborsDetailed(allowedIface: String? = null): List<Map<String, String>> {
        val byIp = LinkedHashMap<String, Map<String, String>>()
        var process: Process? = null
        try {
            process = Runtime.getRuntime().exec(arrayOf("/system/bin/ip", "neigh", "show"))
            BufferedReader(InputStreamReader(process.inputStream)).use { reader ->
                var line: String? = reader.readLine()
                while (line != null) {
                    val parts = line.trim().split(Regex("\\s+"))
                    if (parts.isNotEmpty()) {
                        val ip = parts[0]
                        if (isValidLanIpv4(ip)) {
                            var dev = ""
                            var mac = ""
                            var state = "UNKNOWN"

                            val devIdx = parts.indexOf("dev")
                            if (devIdx != -1 && devIdx + 1 < parts.size) {
                                dev = parts[devIdx + 1].lowercase()
                            }

                            val lladdrIdx = parts.indexOf("lladdr")
                            if (lladdrIdx != -1 && lladdrIdx + 1 < parts.size) {
                                val cand = parts[lladdrIdx + 1].lowercase()
                                if (cand != "00:00:00:00:00:00" && cand != "ff:ff:ff:ff:ff:ff") {
                                    mac = cand
                                }
                            }

                            for (i in 1 until parts.size) {
                                val upper = parts[i].uppercase()
                                if (NUD_STATES.contains(upper)) {
                                    state = upper
                                    break
                                }
                            }

                            val devExcluded = dev.isNotEmpty() && EXCLUDED_IFACE_PREFIXES.any { dev.startsWith(it) }
                            val allowedClean = allowedIface?.trim()?.lowercase() ?: ""
                            val devMatches = allowedClean.isEmpty() ||
                                dev.isEmpty() ||
                                dev == allowedClean ||
                                dev.startsWith("wlan") ||
                                dev.startsWith("ap") ||
                                dev.startsWith("swlan") ||
                                dev.startsWith("eth") ||
                                dev.startsWith("en")

                            if (!devExcluded && devMatches) {
                                val existing = byIp[ip]
                                if (existing == null || statePriority(state) > statePriority(existing["state"] ?: "")) {
                                    byIp[ip] = mapOf(
                                        "ip" to ip,
                                        "mac" to mac,
                                        "dev" to dev,
                                        "state" to state,
                                    )
                                }
                            }
                        }
                    }
                    line = reader.readLine()
                }
            }
            process.waitFor(1, TimeUnit.SECONDS)
        } catch (_: Throwable) {
        } finally {
            try { process?.destroyForcibly() } catch (_: Throwable) {}
        }
        return byIp.values.toList()
    }

    private data class LiveHostEvidence(
        val ip: String,
        @Volatile var platformHint: String = "",
        @Volatile var hostname: String = "",
        @Volatile var isOpenTapSend: Boolean = false,
        @Volatile var hasRstOrOpenTcp: Boolean = false,
        @Volatile var hasIcmp: Boolean = false,
        @Volatile var hasLanServiceReply: Boolean = false,
    )

    fun probeSubnetHosts(
        ips: List<String>,
        tapSendPort: Int,
        beaconPort: Int = 45455,
        timeoutMs: Int,
        wakeBytes: ByteArray?,
        allowedIface: String?,
    ): Map<String, Any> {
        val cleanIps = ips.asSequence()
            .map { it.trim() }
            .filter { isValidLanIpv4(it) }
            .distinct()
            .take(512)
            .toList()

        val boundedTimeout = timeoutMs.coerceIn(180, 450)
        val openTapSendIps = ConcurrentHashMap<String, Boolean>()
        val evidenceByIp = ConcurrentHashMap<String, LiveHostEvidence>()

        fun evidenceFor(ip: String): LiveHostEvidence =
            evidenceByIp.computeIfAbsent(ip) { LiveHostEvidence(it) }

        val targetSet = cleanIps.toHashSet()
        val latch = CountDownLatch(3)

        // Phase A: Paced UDP (Tap Send wake + NetBIOS NBSTAT 137 + SSDP 1900 + WSD 3702 + mDNS 5353)
        val udpThread = Thread {
            var udpSocket: DatagramSocket? = null
            try {
                udpSocket = DatagramSocket()
                udpSocket.broadcast = true
                udpSocket.soTimeout = 140
                val nbstatQuery = buildNetBiosNbstatQuery()

                for ((idx, ip) in cleanIps.withIndex()) {
                    try {
                        if (wakeBytes != null && wakeBytes.isNotEmpty()) {
                            udpSocket.send(DatagramPacket(wakeBytes, wakeBytes.size, InetSocketAddress(ip, beaconPort)))
                        }
                        udpSocket.send(DatagramPacket(nbstatQuery, nbstatQuery.size, InetSocketAddress(ip, 137)))
                        val mdnsRev = buildMdnsReversePtrQuery(ip)
                        if (mdnsRev != null) {
                            udpSocket.send(DatagramPacket(mdnsRev, mdnsRev.size, InetSocketAddress(ip, 5353)))
                        }
                    } catch (_: Throwable) {}
                    if ((idx + 1) % 24 == 0) {
                        try { Thread.sleep(3L) } catch (_: InterruptedException) {}
                    }
                }

                // SSDP, WS-Discovery & mDNS multicast probes for Windows PCs, Smart TVs, iPhones, Macs, Printers
                try {
                    val ssdp = (
                        "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\n" +
                            "MAN: \"ssdp:discover\"\r\nMX: 1\r\nST: ssdp:all\r\n\r\n"
                        ).toByteArray(Charsets.US_ASCII)
                    udpSocket.send(DatagramPacket(ssdp, ssdp.size, InetSocketAddress("239.255.255.250", 1900)))
                } catch (_: Throwable) {}

                try {
                    val wsd = (
                        "<?xml version=\"1.0\" encoding=\"utf-8\"?>" +
                            "<s:Envelope xmlns:s=\"http://www.w3.org/2003/05/soap-envelope\" " +
                            "xmlns:a=\"http://schemas.xmlsoap.org/ws/2004/08/addressing\" " +
                            "xmlns:d=\"http://schemas.xmlsoap.org/ws/2005/04/discovery\">" +
                            "<s:Header><a:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</a:Action>" +
                            "<a:MessageID>urn:uuid:11111111-2222-3333-4444-555555555555</a:MessageID>" +
                            "<a:To>urn:schemas-xmlsoap-org:ws:2005:04:discovery</a:To></s:Header>" +
                            "<s:Body><d:Probe/></s:Body></s:Envelope>"
                        ).toByteArray(Charsets.UTF_8)
                    udpSocket.send(DatagramPacket(wsd, wsd.size, InetSocketAddress("239.255.255.250", 3702)))
                } catch (_: Throwable) {}

                try {
                    val mdnsMulti = buildMdnsMultiServiceQuery()
                    udpSocket.send(DatagramPacket(mdnsMulti, mdnsMulti.size, InetSocketAddress("224.0.0.251", 5353)))
                } catch (_: Throwable) {}

                val deadline = System.currentTimeMillis() + 680L
                val buf = ByteArray(2048)
                while (System.currentTimeMillis() < deadline) {
                    val pkt = DatagramPacket(buf, buf.size)
                    try {
                        udpSocket.receive(pkt)
                        val senderIp = pkt.address?.hostAddress ?: continue
                        if (!isValidLanIpv4(senderIp)) continue
                        if (targetSet.isNotEmpty() && !targetSet.contains(senderIp)) continue
                        val ev = evidenceFor(senderIp)
                        ev.hasLanServiceReply = true
                        if (pkt.port == 137) {
                            ev.platformHint = "desktop"
                            val nbName = parseNetBiosNbstatName(pkt.data, pkt.length)
                            if (nbName != null && nbName.isNotEmpty()) {
                                ev.hostname = nbName
                            }
                        } else if (pkt.port == 5353) {
                            val parsed = parseMdnsResponse(pkt.data, pkt.length)
                            if (parsed != null) {
                                val (mdnsName, mdnsPlat) = parsed
                                if (!mdnsName.isNullOrEmpty() && ev.hostname.isEmpty()) {
                                    ev.hostname = mdnsName
                                }
                                if (!mdnsPlat.isNullOrEmpty() && (ev.platformHint.isEmpty() || ev.platformHint == "unknown")) {
                                    ev.platformHint = mdnsPlat
                                }
                            }
                        } else if (pkt.port == 3702) {
                            if (ev.platformHint.isEmpty()) ev.platformHint = "desktop"
                        } else if (pkt.port == 1900) {
                            val txt = String(pkt.data, 0, minOf(pkt.length, 512), Charsets.US_ASCII).lowercase()
                            if (ev.platformHint.isEmpty()) {
                                ev.platformHint = when {
                                    txt.contains("windows") || txt.contains("desktop") -> "desktop"
                                    txt.contains("tv") ||
                                        txt.contains("bravia") ||
                                        txt.contains("webos") ||
                                        txt.contains("tizen") ||
                                        txt.contains("chromecast") ||
                                        txt.contains("google tv") ||
                                        txt.contains("fire") ||
                                        txt.contains("roku") ||
                                        txt.contains("mediarenderer") ||
                                        txt.contains("airplay") -> "tv"
                                    txt.contains("watch") || txt.contains("wearable") -> "watch"
                                    txt.contains("printer") || txt.contains("ipp") -> "printer"
                                    txt.contains("internetgatewaydevice") ||
                                        txt.contains("igd") ||
                                        txt.contains("router") -> "router"
                                    else -> "unknown"
                                }
                            }
                        }
                    } catch (_: Throwable) {
                        // soTimeout elapsed, loop until deadline
                    }
                }
            } catch (_: Throwable) {
            } finally {
                try { udpSocket?.close() } catch (_: Throwable) {}
                latch.countDown()
            }
        }.apply { isDaemon = true; start() }

        // Phase B: Multi-port Non-Blocking NIO TCP SYN + ECONNREFUSED RST proof (works even on Android 15 targetSdk 35)
        val nioThread = Thread {
            try {
                val probePorts = listOf(tapSendPort, 445, 5357, 62078, 8008, 8009, 80).distinct()
                val batchHosts = 64
                var start = 0
                while (start < cleanIps.size && !Thread.currentThread().isInterrupted) {
                    val end = minOf(start + batchHosts, cleanIps.size)
                    val batch = cleanIps.subList(start, end)
                    probeMultiPortChunkNio(batch, probePorts, tapSendPort, boundedTimeout, openTapSendIps) { ip, port, connected ->
                        val ev = evidenceFor(ip)
                        ev.hasRstOrOpenTcp = true
                        if (connected) {
                            when (port) {
                                tapSendPort -> ev.isOpenTapSend = true
                                445, 5357 -> ev.platformHint = "desktop"
                                62078 -> ev.platformHint = "ios"
                                8008, 8009 -> if (ev.platformHint.isEmpty() || ev.platformHint == "unknown") ev.platformHint = "tv"
                                80 -> if (ev.platformHint.isEmpty()) ev.platformHint = "unknown"
                            }
                        }
                    }
                    start = end
                }
            } catch (_: Throwable) {
            } finally {
                latch.countDown()
            }
        }.apply { isDaemon = true; start() }

        // Phase C: Unprivileged ICMP Echo (Android SOCK_DGRAM IPPROTO_ICMP via InetAddress.isReachable)
        val icmpThread = Thread {
            val pool = Executors.newFixedThreadPool(36)
            try {
                for (ip in cleanIps) {
                    pool.execute {
                        try {
                            if (InetAddress.getByName(ip).isReachable(200)) {
                                evidenceFor(ip).hasIcmp = true
                            }
                        } catch (_: Throwable) {}
                    }
                }
            } catch (_: Throwable) {
            } finally {
                pool.shutdown()
                try { pool.awaitTermination(900L, TimeUnit.MILLISECONDS) } catch (_: InterruptedException) {}
                pool.shutdownNow()
                latch.countDown()
            }
        }.apply { isDaemon = true; start() }

        try {
            latch.await(2200L, TimeUnit.MILLISECONDS)
        } catch (_: InterruptedException) {}
        udpThread.interrupt()
        nioThread.interrupt()
        icmpThread.interrupt()

        // Merge any ARP cache entries if permitted by OS/ROM
        val neighbors = getArpNeighborsDetailed(allowedIface)
        val macByIp = HashMap<String, String>()
        for (n in neighbors) {
            val ip = n["ip"] ?: continue
            val mac = n["mac"] ?: ""
            val state = n["state"] ?: ""
            if (mac.isNotEmpty() && state != "FAILED" && state != "INCOMPLETE") {
                macByIp[ip] = mac
            }
        }

        val liveHostsList = evidenceByIp.values.map { ev ->
            mapOf(
                "ip" to ev.ip,
                "mac" to (macByIp[ev.ip] ?: ""),
                "platform" to ev.platformHint,
                "hostname" to ev.hostname,
                "isOpenTapSend" to ev.isOpenTapSend,
            )
        }

        return mapOf(
            "neighbors" to neighbors,
            "openTapSendIps" to openTapSendIps.keys.toList(),
            "liveHosts" to liveHostsList,
        )
    }

    private fun probeMultiPortChunkNio(
        ips: List<String>,
        ports: List<Int>,
        tapSendPort: Int,
        timeoutMs: Int,
        openTapSendOut: MutableMap<String, Boolean>,
        onEvidence: (ip: String, port: Int, connected: Boolean) -> Unit,
    ) {
        var selector: Selector? = null
        val channels = ArrayList<SocketChannel>(ips.size * ports.size)
        try {
            selector = Selector.open()
            for (ip in ips) {
                if (Thread.currentThread().isInterrupted) break
                for (port in ports) {
                    var ch: SocketChannel? = null
                    try {
                        ch = SocketChannel.open()
                        ch.configureBlocking(false)
                        if (ch.connect(InetSocketAddress(ip, port))) {
                            if (port == tapSendPort) openTapSendOut[ip] = true
                            onEvidence(ip, port, true)
                            try { ch.close() } catch (_: Throwable) {}
                        } else {
                            ch.register(selector, SelectionKey.OP_CONNECT, Pair(ip, port))
                            channels.add(ch)
                        }
                    } catch (ce: ConnectException) {
                        try { ch?.close() } catch (_: Throwable) {}
                        if (ce.message?.contains("refused", ignoreCase = true) == true) {
                            onEvidence(ip, port, false)
                        }
                    } catch (_: Throwable) {
                        try { ch?.close() } catch (_: Throwable) {}
                    }
                }
            }

            val deadline = System.currentTimeMillis() + timeoutMs
            while (channels.isNotEmpty()) {
                val remaining = deadline - System.currentTimeMillis()
                if (remaining <= 0L) break
                val ready = selector.select(remaining.coerceAtMost(60L))
                if (ready == 0) continue
                val it = selector.selectedKeys().iterator()
                while (it.hasNext()) {
                    val key = it.next()
                    it.remove()
                    @Suppress("UNCHECKED_CAST")
                    val target = key.attachment() as? Pair<String, Int>
                    val ch = key.channel() as? SocketChannel
                    try {
                        if (ch != null && key.isValid && key.isConnectable && ch.finishConnect()) {
                            if (target != null) {
                                if (target.second == tapSendPort) openTapSendOut[target.first] = true
                                onEvidence(target.first, target.second, true)
                            }
                        }
                    } catch (ce: ConnectException) {
                        // Immediate TCP RST proves a real device answered at target.first!
                        if (target != null && ce.message?.contains("refused", ignoreCase = true) == true) {
                            onEvidence(target.first, target.second, false)
                        }
                    } catch (_: Throwable) {
                    } finally {
                        try { key.cancel() } catch (_: Throwable) {}
                        if (ch != null) {
                            channels.remove(ch)
                            try { ch.close() } catch (_: Throwable) {}
                        }
                    }
                }
            }
        } catch (_: Throwable) {
        } finally {
            for (ch in channels) {
                try { ch.close() } catch (_: Throwable) {}
            }
            try { selector?.close() } catch (_: Throwable) {}
        }
    }

    private fun encodeDnsName(name: String, out: java.io.ByteArrayOutputStream) {
        val parts = name.trim().trimEnd('.').split('.')
        for (part in parts) {
            val bytes = part.toByteArray(Charsets.UTF_8)
            if (bytes.isEmpty() || bytes.size > 63) continue
            out.write(bytes.size)
            out.write(bytes)
        }
        out.write(0)
    }

    private fun buildMdnsMultiServiceQuery(): ByteArray {
        val services = listOf(
            "_googlecast._tcp.local",
            "_airplay._tcp.local",
            "_raop._tcp.local",
            "_companion-link._tcp.local",
            "_ipp._tcp.local",
            "_printer._tcp.local",
        )
        val out = java.io.ByteArrayOutputStream(256)
        // Header: ID=0, Flags=0, QDCOUNT=services.size
        out.write(0); out.write(0)
        out.write(0); out.write(0)
        out.write((services.size shr 8) and 0xFF); out.write(services.size and 0xFF)
        out.write(0); out.write(0); out.write(0); out.write(0); out.write(0); out.write(0)
        for (svc in services) {
            encodeDnsName(svc, out)
            out.write(0x00); out.write(0x0C) // QTYPE = PTR
            out.write(0x80); out.write(0x01) // QCLASS = IN | QU (unicast reply)
        }
        return out.toByteArray()
    }

    private fun buildMdnsReversePtrQuery(ip: String): ByteArray? {
        val parts = ip.split('.')
        if (parts.size != 4) return null
        val rev = "${parts[3]}.${parts[2]}.${parts[1]}.${parts[0]}.in-addr.arpa"
        val out = java.io.ByteArrayOutputStream(64)
        out.write(0); out.write(0)
        out.write(0); out.write(0)
        out.write(0); out.write(1)
        out.write(0); out.write(0); out.write(0); out.write(0); out.write(0); out.write(0)
        encodeDnsName(rev, out)
        out.write(0x00); out.write(0x0C) // PTR
        out.write(0x80); out.write(0x01) // IN | QU
        return out.toByteArray()
    }

    private fun readDnsName(data: ByteArray, length: Int, startOffset: Int): Pair<String, Int>? {
        val labels = ArrayList<String>(8)
        var pos = startOffset
        var endPos = -1
        var jumps = 0
        val visited = HashSet<Int>()
        while (pos < length) {
            if (jumps > 16 || !visited.add(pos)) return null
            val len = data[pos].toInt() and 0xFF
            if (len == 0) {
                if (endPos == -1) endPos = pos + 1
                break
            }
            if ((len and 0xC0) == 0xC0) {
                if (pos + 1 >= length) return null
                val ptr = ((len and 0x3F) shl 8) or (data[pos + 1].toInt() and 0xFF)
                if (ptr >= length) return null
                if (endPos == -1) endPos = pos + 2
                pos = ptr
                jumps++
            } else if ((len and 0xC0) == 0) {
                pos++
                if (pos + len > length) return null
                labels.add(String(data, pos, len, Charsets.UTF_8))
                pos += len
            } else {
                return null
            }
        }
        if (endPos == -1) endPos = pos
        return Pair(labels.joinToString("."), endPos)
    }

    private fun sanitizeMdnsLabel(raw: String?): String? {
        if (raw.isNullOrBlank()) return null
        var s = raw.trim()
        s = s.replace(Regex("""\.(local|in-addr\.arpa)\.?$""", RegexOption.IGNORE_CASE), "")
        // Strip RAOP hex MAC prefix (e.g. "AABBCCDDEEFF@Living Room")
        s = s.replace(Regex("""^[0-9A-Fa-f]{12}@"""), "")
        // Strip trailing service suffix if present
        s = s.replace(Regex("""\._[a-z0-9-]+(\._(tcp|udp))?$""", RegexOption.IGNORE_CASE), "")
        s = s.replace(Regex("""[\x00-\x1F\x7F]"""), " ").replace(Regex("""\s+"""), " ").trim()
        if (s.length < 2) return null
        val lower = s.lowercase()
        if (lower.startsWith("_") || lower.endsWith(".in-addr.arpa") || isValidLanIpv4(s)) return null
        val junk = setOf("unknown", "localhost", "generic", "device", "router", "gateway", "dsldevice", "dhcp", "broadcom", "connected", "local")
        if (junk.contains(lower)) return null
        return if (s.length > 64) s.substring(0, 64).trim() else s
    }

    private fun parseMdnsResponse(data: ByteArray, length: Int): Pair<String?, String?>? {
        if (length < 12) return null
        val flags = ((data[2].toInt() and 0xFF) shl 8) or (data[3].toInt() and 0xFF)
        if ((flags and 0x8000) == 0) return null // Not a response
        val qdCount = ((data[4].toInt() and 0xFF) shl 8) or (data[5].toInt() and 0xFF)
        val anCount = ((data[6].toInt() and 0xFF) shl 8) or (data[7].toInt() and 0xFF)
        val nsCount = ((data[8].toInt() and 0xFF) shl 8) or (data[9].toInt() and 0xFF)
        val arCount = ((data[10].toInt() and 0xFF) shl 8) or (data[11].toInt() and 0xFF)
        val totalRr = minOf(anCount + nsCount + arCount, 64)
        var pos = 12
        for (i in 0 until minOf(qdCount, 32)) {
            val qName = readDnsName(data, length, pos) ?: return null
            pos = qName.second + 4
            if (pos > length) return null
        }

        var friendlyName: String? = null
        var srvTarget: String? = null
        var ptrName: String? = null
        var platformHint: String? = null

        fun hintFromService(svcLower: String) {
            if (platformHint != null) return
            platformHint = when {
                svcLower.contains("_googlecast") -> "tv"
                svcLower.contains("_ipp") || svcLower.contains("_printer") -> "printer"
                svcLower.contains("_raop") -> "speaker"
                svcLower.contains("_airplay") || svcLower.contains("_companion-link") -> "ios"
                else -> null
            }
        }

        fun hintFromModel(modelLower: String) {
            platformHint = when {
                modelLower.contains("watch") -> "watch"
                modelLower.contains("appletv") || modelLower.contains("chromecast") || modelLower.contains("tv") || modelLower.contains("bravia") -> "tv"
                modelLower.contains("ipad") -> "tablet"
                modelLower.contains("iphone") -> "ios"
                modelLower.contains("mac") -> "laptop"
                modelLower.contains("homepod") || modelLower.contains("speaker") || modelLower.contains("audio") -> "speaker"
                else -> platformHint
            }
        }

        for (i in 0 until totalRr) {
            val rrNameRes = readDnsName(data, length, pos) ?: break
            val rrName = rrNameRes.first
            val rrNameLower = rrName.lowercase()
            hintFromService(rrNameLower)
            pos = rrNameRes.second
            if (pos + 10 > length) break
            val rrType = ((data[pos].toInt() and 0xFF) shl 8) or (data[pos + 1].toInt() and 0xFF)
            val rdLen = ((data[pos + 8].toInt() and 0xFF) shl 8) or (data[pos + 9].toInt() and 0xFF)
            pos += 10
            val rdEnd = pos + rdLen
            if (rdEnd > length) break

            when (rrType) {
                12 -> { // PTR
                    val targetRes = readDnsName(data, length, pos)
                    if (targetRes != null) {
                        val target = targetRes.first
                        hintFromService(target.lowercase())
                        if (rrNameLower.contains(".in-addr.arpa")) {
                            ptrName = ptrName ?: sanitizeMdnsLabel(target)
                        } else {
                            // Strip "._googlecast._tcp.local" instance suffix to get human instance name
                            val inst = target.substringBefore("._")
                            val cleaned = sanitizeMdnsLabel(inst)
                            if (cleaned != null && ptrName == null) ptrName = cleaned
                        }
                    }
                }
                33 -> { // SRV (priority 2 + weight 2 + port 2 + target)
                    if (rdLen > 6) {
                        val targetRes = readDnsName(data, length, pos + 6)
                        if (targetRes != null) {
                            srvTarget = srvTarget ?: sanitizeMdnsLabel(targetRes.first)
                        }
                    }
                }
                16 -> { // TXT key=value pairs
                    var tPos = pos
                    while (tPos < rdEnd) {
                        val txtLen = data[tPos].toInt() and 0xFF
                        tPos++
                        if (txtLen == 0 || tPos + txtLen > rdEnd) break
                        val kv = String(data, tPos, txtLen, Charsets.UTF_8)
                        tPos += txtLen
                        val eq = kv.indexOf('=')
                        if (eq > 0) {
                            val k = kv.substring(0, eq).lowercase()
                            val v = kv.substring(eq + 1)
                            if (k == "fn" || k == "n" || k == "ty") {
                                val cleaned = sanitizeMdnsLabel(v)
                                if (cleaned != null) friendlyName = cleaned
                            } else if (k == "md" || k == "model" || k == "am") {
                                hintFromModel(v.lowercase())
                                if (friendlyName == null) {
                                    val cleaned = sanitizeMdnsLabel(v)
                                    if (cleaned != null) friendlyName = cleaned
                                }
                            }
                        }
                    }
                }
            }
            pos = rdEnd
        }

        val bestName = friendlyName ?: ptrName ?: srvTarget
        if (bestName == null && platformHint == null) return null
        return Pair(bestName, platformHint)
    }

    private fun buildNetBiosNbstatQuery(): ByteArray {
        val pkt = ByteArray(50)
        pkt[0] = 0x13
        pkt[1] = 0x37
        pkt[5] = 0x01 // 1 question
        pkt[12] = 0x20 // NetBIOS encoded length (32)
        pkt[13] = 'C'.code.toByte()
        pkt[14] = 'K'.code.toByte()
        for (i in 15 until 45) pkt[i] = 'A'.code.toByte()
        pkt[45] = 0x00 // root null label
        pkt[47] = 0x21 // Type: NBSTAT (0x0021)
        pkt[49] = 0x01 // Class: IN (0x0001)
        return pkt
    }

    private fun parseNetBiosNbstatName(data: ByteArray, length: Int): String? {
        if (length < 75) return null
        // Locate NBSTAT response RR marker (0x00 0x21 0x00 0x01) after header (offset 12)
        var i = 12
        var rdataStart = -1
        while (i + 10 < length) {
            if (data[i] == 0x00.toByte() && data[i + 1] == 0x21.toByte() &&
                data[i + 2] == 0x00.toByte() && data[i + 3] == 0x01.toByte()
            ) {
                // Skip TYPE(2) + CLASS(2) + TTL(4) + RDLENGTH(2) = 10 bytes
                rdataStart = i + 10
                break
            }
            i++
        }
        if (rdataStart < 0 || rdataStart >= length) return null
        val numNames = data[rdataStart].toInt() and 0xFF
        var pos = rdataStart + 1
        for (n in 0 until minOf(numNames, 16)) {
            if (pos + 18 > length) break
            val suffix = data[pos + 15].toInt() and 0xFF
            val flags = ((data[pos + 16].toInt() and 0xFF) shl 8) or (data[pos + 17].toInt() and 0xFF)
            val isGroup = (flags and 0x8000) != 0
            if (!isGroup && (suffix == 0x00 || suffix == 0x20)) {
                val raw = String(data, pos, 15, Charsets.US_ASCII).trim()
                if (raw.isNotEmpty() && !raw.startsWith("__")) {
                    return raw
                }
            }
            pos += 18
        }
        return null
    }

    private fun statePriority(state: String): Int = when (state) {
        "REACHABLE" -> 5
        "DELAY", "PROBE" -> 4
        "PERMANENT", "NOARP" -> 3
        "STALE" -> 2
        "INCOMPLETE" -> 1
        "FAILED" -> 0
        else -> 1
    }

    private fun isValidLanIpv4(ip: String): Boolean {
        val parts = ip.split('.')
        if (parts.size != 4) return false
        val octets = IntArray(4)
        for (i in 0..3) {
            val v = parts[i].toIntOrNull() ?: return false
            if (v < 0 || v > 255) return false
            octets[i] = v
        }
        val b0 = octets[0]
        if (b0 == 0 || b0 == 127 || b0 >= 224) return false
        if (b0 == 169 && octets[1] == 254) return false
        if (octets[3] == 0 || octets[3] == 255) return false
        return true
    }
}
