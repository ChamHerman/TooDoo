package com.chamherman.toodoo

import java.net.URI
import java.net.URISyntaxException

/**
 * Enforces strict HTTPS for all remote endpoints while permitting cleartext http://
 * strictly for loopback (localhost, 127.0.0.0/8, IPv6 ::1 forms) and RFC1918 private LAN
 * addresses (including ::ffff:-mapped IPv4 addresses), without triggering DNS lookups.
 */
object TooDooNetworkSecurity {
    fun isAllowedEndpointUrl(rawUrl: String): Boolean {
        val trimmed = rawUrl.trim()
        if (trimmed.isEmpty()) return false
        val uri = try {
            URI(trimmed)
        } catch (_: URISyntaxException) {
            return false
        }
        val scheme = uri.scheme?.lowercase() ?: return false
        if (uri.userInfo != null) return false
        val port = uri.port
        if (port != -1 && port !in 1..65535) return false

        val normalizedHost = normalizeHost(uri.host ?: return false)
        if (normalizedHost.isEmpty()) return false

        return when (scheme) {
            "https" -> true
            "http" -> isLoopbackOrRfc1918Host(normalizedHost)
            else -> false
        }
    }

    fun isLoopbackOrRfc1918Host(rawHost: String): Boolean {
        val host = normalizeHost(rawHost)
        if (host.isEmpty()) return false
        if (host == "localhost") return true
        if (isLoopbackOrRfc1918Ipv4(host)) return true
        return isLoopbackOrPrivateMappedIpv6(host)
    }

    private fun normalizeHost(rawHost: String): String {
        val stripped = rawHost.trim().removePrefix("[").removeSuffix("]")
        val zoneIdx = stripped.indexOf('%')
        val withoutZone = if (zoneIdx >= 0) stripped.substring(0, zoneIdx) else stripped
        return withoutZone.lowercase()
    }

    private fun isLoopbackOrRfc1918Ipv4(host: String): Boolean {
        val octets = parseStrictIpv4Octets(host) ?: return false
        val a = octets[0]
        val b = octets[1]
        return when {
            a == 127 -> true // 127.0.0.0/8 loopback
            a == 10 -> true // 10.0.0.0/8 RFC1918
            a == 172 && b in 16..31 -> true // 172.16.0.0/12 RFC1918
            a == 192 && b == 168 -> true // 192.168.0.0/16 RFC1918
            else -> false
        }
    }

    private fun isLoopbackOrPrivateMappedIpv6(host: String): Boolean {
        if (':' !in host) return false
        // Support IPv4-mapped IPv6 literals like ::ffff:192.168.1.10 or 0:0:0:0:0:ffff:127.0.0.1
        val lastColon = host.lastIndexOf(':')
        val tail = host.substring(lastColon + 1)
        if ('.' in tail) {
            val prefix = host.substring(0, lastColon).lowercase()
            if (prefix == "::ffff" || prefix == "0:0:0:0:0:ffff" || prefix == "::") {
                return isLoopbackOrRfc1918Ipv4(tail)
            }
            return false
        }
        val bytes = parseIpv6Bytes(host) ?: return false
        // ::1 loopback (15 zero bytes followed by 0x01)
        return (0 until 15).all { bytes[it].toInt() == 0 } && bytes[15].toInt() == 1
    }

    private fun parseIpv6Bytes(host: String): ByteArray? {
        if (host.contains(":::")) return null
        val halves = host.split("::")
        if (halves.size > 2) return null

        val leftGroups = if (halves[0].isEmpty()) emptyList() else halves[0].split(':')
        val rightGroups = if (halves.size == 2 && halves[1].isNotEmpty()) halves[1].split(':') else emptyList()
        if (halves.size == 1 && leftGroups.size != 8) return null
        val missing = 8 - (leftGroups.size + rightGroups.size)
        if (halves.size == 2 && missing < 1) return null

        val allGroups = leftGroups + List(if (halves.size == 2) missing else 0) { "0" } + rightGroups
        if (allGroups.size != 8) return null

        val out = ByteArray(16)
        allGroups.forEachIndexed { idx, group ->
            if (group.isEmpty() || group.length > 4) return@parseIpv6Bytes null
            val value = group.toIntOrNull(16) ?: return@parseIpv6Bytes null
            out[idx * 2] = ((value ushr 8) and 0xFF).toByte()
            out[idx * 2 + 1] = (value and 0xFF).toByte()
        }
        return out
    }

    private fun parseStrictIpv4Octets(host: String): IntArray? {
        val parts = host.split('.')
        if (parts.size != 4) return null
        val out = IntArray(4)
        for (i in 0 until 4) {
            val part = parts[i]
            if (part.isEmpty() || part.length > 3 || !part.all { it.isDigit() }) {
                return null
            }
            if (part.length > 1 && part[0] == '0') {
                return null
            }
            val value = part.toIntOrNull() ?: return null
            if (value !in 0..255) {
                return null
            }
            out[i] = value
        }
        return out
    }
}
