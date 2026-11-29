package com.chamherman.toodoo

import android.security.NetworkSecurityPolicy
import java.net.URI

/**
 * Enforces strict HTTPS for all public endpoints while permitting cleartext http://
 * strictly for loopback (localhost, 127.0.0.0/8, ::1) and RFC1918 private LAN ranges.
 */
object TooDooNetworkSecurity {
    fun isAllowedEndpointUrl(rawUrl: String): Boolean {
        val trimmed = rawUrl.trim()
        if (trimmed.isEmpty()) return false
        val uri = try {
            URI(trimmed)
        } catch (_: IllegalArgumentException) {
            return false
        }
        val scheme = uri.scheme?.lowercase() ?: return false
        val rawHost = uri.host ?: return false
        val host = rawHost.removePrefix("[").removeSuffix("]").lowercase()
        if (host.isEmpty()) return false

        return when (scheme) {
            "https" -> true
            "http" -> isLoopbackOrRfc1918Host(host)
            else -> false
        }
    }

    fun isLoopbackOrRfc1918Host(rawHost: String): Boolean {
        val host = rawHost.trim().removePrefix("[").removeSuffix("]").lowercase()
        if (host.isEmpty()) return false
        if (host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1") {
            return true
        }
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

    fun isPlatformCleartextPermitted(host: String): Boolean =
        NetworkSecurityPolicy.getInstance().isCleartextTrafficPermitted(host)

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
