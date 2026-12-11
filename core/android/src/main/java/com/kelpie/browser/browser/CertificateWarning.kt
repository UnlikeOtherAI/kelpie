package com.kelpie.browser.browser

import android.net.http.SslCertificate
import android.net.http.SslError
import android.os.Build
import java.net.URI
import java.security.MessageDigest
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate

data class CertificateWarning(
    val url: String,
    val host: String,
    val port: Int,
    val reason: String,
    val reasons: List<String>,
    val message: String,
    val subject: String,
    val issuer: String,
    val fingerprint: String,
) {
    val displayHost: String
        get() = if (port == 443) host else "$host:$port"

    fun toApiMap(): Map<String, Any> =
        mapOf(
            "url" to url,
            "host" to host,
            "port" to port,
            "reason" to reason,
            "reasons" to reasons,
            "message" to message,
            "subject" to subject,
            "issuer" to issuer,
            "fingerprint" to fingerprint,
        )

    fun navigationErrorMessage(): String {
        val base = message.ifEmpty { "The server certificate is not trusted." }
        val certDetail =
            if (subject.isNotEmpty() || issuer.isNotEmpty()) {
                val subjectLabel = subject.ifEmpty { "unknown" }
                val issuerLabel = issuer.ifEmpty { "unknown" }
                " [subject: $subjectLabel, issuer: $issuerLabel]"
            } else {
                ""
            }
        return "Certificate warning for $url: $base$certDetail " +
            "Call kelpie_handle_certificate_warning with action=\"proceed\" to trust this " +
            "certificate for this session and continue, or action=\"cancel\" to dismiss."
    }

    fun warningErrorResponse(): Map<String, Any> =
        mapOf(
            "success" to false,
            "error" to
                mapOf(
                    "code" to "CERTIFICATE_WARNING",
                    "message" to navigationErrorMessage(),
                    "certificate" to toApiMap(),
                ),
        )

    fun matchesNavigation(
        pendingUrl: String?,
        currentUrl: String?,
    ): Boolean {
        val candidates = listOfNotNull(pendingUrl, currentUrl).filter { it.isNotEmpty() }
        for (candidate in candidates) {
            val uri = runCatching { URI(candidate) }.getOrNull() ?: continue
            val candidateHost = uri.host?.lowercase() ?: continue
            val candidatePort = if (uri.port > 0) uri.port else 443
            if (candidateHost == host.lowercase() && candidatePort == port) {
                return true
            }
        }
        return candidates.isEmpty()
    }
}

object CertificateTrustStore {
    private data class Key(
        val partition: String,
        val host: String,
        val port: Int,
        val fingerprint: String,
    )

    private val lock = Any()
    private val allowed = mutableSetOf<Key>()

    fun allow(
        partition: String?,
        host: String,
        port: Int,
        fingerprint: String,
    ) {
        if (host.isEmpty() || fingerprint.isEmpty()) return
        synchronized(lock) {
            allowed.add(makeKey(partition, host, port, fingerprint))
        }
    }

    fun isAllowed(
        partition: String?,
        host: String,
        port: Int,
        fingerprint: String,
    ): Boolean {
        if (host.isEmpty() || fingerprint.isEmpty()) return false
        synchronized(lock) {
            return allowed.contains(makeKey(partition, host, port, fingerprint))
        }
    }

    fun clearPartition(partition: String) {
        synchronized(lock) {
            allowed.removeAll { it.partition == partition }
        }
    }

    fun clearAll() {
        synchronized(lock) {
            allowed.clear()
        }
    }

    private fun makeKey(
        partition: String?,
        host: String,
        port: Int,
        fingerprint: String,
    ): Key =
        Key(
            partition = partition ?: "default",
            host = host.lowercase(),
            port = if (port > 0) port else 443,
            fingerprint = fingerprint.uppercase(),
        )
}

object CertificateTrustEvaluator {
    data class Evaluation(
        val allowed: Boolean,
        val warning: CertificateWarning,
    )

    fun evaluate(
        error: SslError,
        partition: String?,
    ): Evaluation {
        val url = error.url.orEmpty()
        val uri = runCatching { URI(url) }.getOrNull()
        val host = uri?.host?.lowercase().orEmpty()
        val port = uri?.port?.takeIf { it > 0 } ?: 443
        val certificate = error.certificate
        val fingerprint = sha256Hex(certificate)
        val subject = formatDistinguishedName(certificate?.issuedTo)
        val issuer = formatDistinguishedName(certificate?.issuedBy)
        val (primary, reasons, message) = classifyReasons(error, host)
        val warning =
            CertificateWarning(
                url = url,
                host = host,
                port = port,
                reason = primary,
                reasons = reasons,
                message = message,
                subject = subject,
                issuer = issuer,
                fingerprint = fingerprint,
            )
        val allowed =
            fingerprint.isNotEmpty() &&
                CertificateTrustStore.isAllowed(partition, host, port, fingerprint)
        return Evaluation(allowed = allowed, warning = warning)
    }

    private fun sha256Hex(certificate: SslCertificate?): String {
        val encoded = extractDerBytes(certificate) ?: return ""
        val digest = MessageDigest.getInstance("SHA-256").digest(encoded)
        return digest.joinToString("") { "%02X".format(it) }
    }

    private fun extractDerBytes(certificate: SslCertificate?): ByteArray? {
        if (certificate == null) return null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            certificate.x509Certificate?.encoded?.let { return it }
        }
        val bundle = SslCertificate.saveState(certificate)
        val raw = bundle.getByteArray("x509-certificate") ?: return null
        return runCatching {
            val factory = CertificateFactory.getInstance("X.509")
            (factory.generateCertificate(raw.inputStream()) as? X509Certificate)?.encoded ?: raw
        }.getOrDefault(raw)
    }

    private fun formatDistinguishedName(dName: SslCertificate.DName?): String {
        if (dName == null) return ""
        val cn = dName.cName?.trim().orEmpty()
        if (cn.isNotEmpty()) return "CN=$cn"
        return dName.dName?.trim().orEmpty()
    }

    private fun classifyReasons(
        error: SslError,
        host: String,
    ): Triple<String, List<String>, String> {
        val reasons = mutableListOf<String>()
        val phrases = mutableListOf<String>()

        fun add(
            code: String,
            phrase: String,
        ) {
            if (code !in reasons) {
                reasons.add(code)
                phrases.add(phrase)
            }
        }

        if (error.hasError(SslError.SSL_UNTRUSTED)) {
            add("untrusted_root", "certificate authority is not trusted (self-signed or unknown CA)")
        }
        if (error.hasError(SslError.SSL_IDMISMATCH)) {
            add("hostname_mismatch", "certificate name does not match $host")
        }
        if (error.hasError(SslError.SSL_EXPIRED) ||
            error.hasError(SslError.SSL_NOTYETVALID) ||
            error.hasError(SslError.SSL_DATE_INVALID)
        ) {
            add("date_invalid", "certificate is expired or not yet valid")
        }
        if (reasons.isEmpty()) {
            add("invalid", "certificate failed TLS verification")
        }
        val summary = "The server presented an untrusted certificate: ${phrases.joinToString("; ")}."
        return Triple(reasons.first(), reasons, summary)
    }
}
