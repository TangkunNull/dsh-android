// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.shell

import android.util.Log
import java.io.ByteArrayInputStream
import java.io.File
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.PublicKey
import java.security.SecureRandom
import java.security.Signature
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import java.security.spec.PKCS8EncodedKeySpec
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * ADB 身份（一把 RSA 私钥 + 一张自签证书）。
 *
 * `adbd` 在 TLS 握手时要求客户端出示证书，并用**公钥**做授权判定（首次连接会在
 * 设备上弹「允许调试吗」）。所以：
 *
 * * 私钥必须**长期固定**：换一把等于换一台新电脑，用户每次都要重新点允许；
 * * 证书内容无所谓（`adbd` 不校验 subject / 有效期 / 签发者），但它必须是一张
 *   合法的 X.509 —— TLS 层会解析它；
 * * 权限必须 0600：私钥泄露 = 别人可以连这台机器的 adbd。
 *
 * ## 为什么不引第三方证书库
 *
 * 官方示例用 `sun.security-android`（`sun.security.x509.*`）生成证书，那是 JDK 内部
 * API 的移植；`libadb-android` 的 README 也把它列为可选依赖。这里手写 ~120 行 DER
 * 编码，换掉一个 hidden-API 依赖（可单元测试、不会被 ROM 移除），值这个代价。
 */
class AdbKeyMaterial(val privateKey: PrivateKey, val certificate: X509Certificate) {

    /** 公钥，日志/诊断用。 */
    val publicKey: PublicKey get() = certificate.publicKey

    companion object {
        /** RSA 2048：`adbd` 只接受 RSA，且 1024 在新版本上会被拒。 */
        const val KEY_SIZE = 2048

        /** 证书有效期。`adbd` 不看这个字段，给 10 年只是避免任何中间层因过期拒掉。 */
        const val VALID_DAYS = 3650L

        /** adbd 的公钥指纹会显示成 `CN=...` 里的名字（部分实现），保持可读。 */
        const val SIGNATURE_ALGORITHM = "SHA256withRSA"
    }
}

/**
 * 私钥 + 证书的落盘与复用。
 *
 * 两个文件都放在 `filesDir` 下并 chmod 0600。文件损坏（截断 / 换了算法 / 被别的
 * 版本写过）时**重新生成**而不是抛错：那把旧密钥对应的设备授权本来就失效了，
 * 报错的唯一结果是用户卡在一个自己修不了的界面上。
 */
object AdbKeyStore {

    private const val TAG = "DshShell"
    private const val KEY_FILE = "adbkey.pk8"
    private const val CERT_FILE = "adbkey.crt"

    fun keyFile(filesDir: File): File = File(filesDir, KEY_FILE)

    fun certFile(filesDir: File): File = File(filesDir, CERT_FILE)

    /** 读已有身份；不存在或读不出来就生成一份新的。 */
    @Synchronized
    fun loadOrCreate(filesDir: File): AdbKeyMaterial {
        read(filesDir)?.let { return it }
        val created = create()
        try {
            write(filesDir, created)
        } catch (e: Exception) {
            // 落盘失败不影响本次会话使用（内存里有），但下次启动会重新生成，
            // 用户会再被问一次「允许调试」—— 记日志便于解释这个现象。
            Log.w(TAG, "cannot persist adb key: ${e.javaClass.simpleName}")
        }
        return created
    }

    fun read(filesDir: File): AdbKeyMaterial? {
        val keyFile = keyFile(filesDir)
        val certFile = certFile(filesDir)
        if (!keyFile.isFile || !certFile.isFile) return null
        return try {
            val keyBytes = keyFile.readBytes()
            val certBytes = certFile.readBytes()
            val key = java.security.KeyFactory.getInstance("RSA")
                .generatePrivate(PKCS8EncodedKeySpec(keyBytes))
            val cert = CertificateFactory.getInstance("X.509")
                .generateCertificate(ByteArrayInputStream(certBytes)) as X509Certificate
            AdbKeyMaterial(key, cert)
        } catch (e: Exception) {
            Log.w(TAG, "stored adb key is unusable, regenerating: ${e.javaClass.simpleName}")
            null
        }
    }

    fun create(): AdbKeyMaterial {
        val generator = KeyPairGenerator.getInstance("RSA")
        generator.initialize(AdbKeyMaterial.KEY_SIZE, SecureRandom())
        val pair = generator.generateKeyPair()
        // java.security.KeyPair 的访问器是 getPrivate()/getPublic()，
        // 不是 getPrivateKey()/getPublicKey() —— 写错会得到 Unresolved reference。
        val cert = SelfSignedCertificate.create(pair.private, pair.public)
        return AdbKeyMaterial(pair.private, cert)
    }

    private fun write(filesDir: File, material: AdbKeyMaterial) {
        val keyTarget = keyFile(filesDir)
        val certTarget = certFile(filesDir)
        writePrivate(keyTarget, material.privateKey.encoded)
        writePrivate(certTarget, material.certificate.encoded)
    }

    private fun writePrivate(target: File, bytes: ByteArray) {
        val tmp = File(target.parentFile, "${target.name}.tmp")
        tmp.writeBytes(bytes)
        chmod600(tmp)
        if (!tmp.renameTo(target)) {
            target.delete()
            if (!tmp.renameTo(target)) throw java.io.IOException("cannot replace ${target.absolutePath}")
        }
        chmod600(target)
    }

    /** 0600：属主可读写。与 `PhoneSettings.privatePermissions` 同一个口径。 */
    private fun chmod600(file: File) {
        runCatching {
            file.setReadable(false, false)
            file.setWritable(false, false)
            file.setReadable(true, true)
            file.setWritable(true, true)
        }
    }
}

/**
 * 最小 X.509 v3 自签证书生成器。
 *
 * 只覆盖 ADB 需要的那几个字段：version / serial / signature / issuer / validity /
 * subject / SubjectPublicKeyInfo。**不带任何扩展** —— `adbd` 不读扩展，多写一段
 * 就多一段可能写错的地方。
 *
 * 结构（RFC 5280 §4.1）：
 *
 * ```
 * Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }
 * TBSCertificate ::= SEQUENCE {
 *     version [0] EXPLICIT INTEGER, serialNumber INTEGER,
 *     signature AlgorithmIdentifier, issuer Name,
 *     validity SEQUENCE { notBefore Time, notAfter Time },
 *     subject Name, subjectPublicKeyInfo BIT STRING-wrapper }
 * ```
 */
object SelfSignedCertificate {

    fun create(privateKey: PrivateKey, publicKey: PublicKey): X509Certificate {
        val now = System.currentTimeMillis()
        val notBefore = now - 24L * 3600 * 1000
        val notAfter = now + AdbKeyMaterial.VALID_DAYS * 24 * 3600 * 1000

        val serial = BigInteger(1, randomSerialBytes())
        val algorithm = Der.sequence(
            Der.oid(OID_SHA256_WITH_RSA),
            Der.nullValue(),
        )
        val name = Der.sequence(
            Der.set(
                Der.sequence(
                    Der.oid(OID_COMMON_NAME),
                    Der.utf8String("DSH Android"),
                ),
            ),
        )
        val tbs = Der.sequence(
            Der.explicit(0, Der.integer(BigInteger.valueOf(2))),
            Der.integer(serial),
            algorithm,
            name,
            Der.sequence(Der.utcTime(notBefore), Der.utcTime(notAfter)),
            name,
            publicKey.encoded,
        )
        val signature = Signature.getInstance(AdbKeyMaterial.SIGNATURE_ALGORITHM).run {
            initSign(privateKey)
            update(tbs)
            sign()
        }
        val der = Der.sequence(tbs, algorithm, Der.bitString(signature))
        val certificate = CertificateFactory.getInstance("X.509")
            .generateCertificate(ByteArrayInputStream(der)) as X509Certificate
        // 立刻自检一次：能解出来不代表签名对得上，而签名错了要到 adbd 握手时才暴露，
        // 那时的错误信息是 "certificate verify failed"，与本函数毫无关联。
        certificate.verify(publicKey)
        return certificate
    }

    private fun randomSerialBytes(): ByteArray {
        val bytes = ByteArray(16)
        SecureRandom().nextBytes(bytes)
        bytes[0] = (bytes[0].toInt() and 0x7f).toByte() // 保证正数
        if (bytes[0].toInt() == 0) bytes[0] = 1
        return bytes
    }

    private const val OID_SHA256_WITH_RSA = "1.2.840.113549.1.1.11"
    private const val OID_COMMON_NAME = "2.5.4.3"
}

/** 够用就好的 DER 编码器（只实现本文件用到的类型）。 */
internal object Der {

    fun sequence(vararg parts: ByteArray): ByteArray = tlv(TAG_SEQUENCE, concat(parts))

    fun set(vararg parts: ByteArray): ByteArray = tlv(TAG_SET, concat(parts))

    /** 上下文相关、构造类型、显式标签（`[n]`）。 */
    fun explicit(tagNumber: Int, body: ByteArray): ByteArray =
        tlv(0xa0 or tagNumber, body)

    fun integer(value: BigInteger): ByteArray {
        val raw = value.toByteArray() // 已带符号位，正数可能多一个 0x00
        return tlv(TAG_INTEGER, raw)
    }

    fun oid(dotted: String): ByteArray {
        val arcs = dotted.split('.').map { it.toInt() }
        require(arcs.size >= 2) { "OID 至少两段：$dotted" }
        val out = ArrayList<Byte>(arcs.size + 2)
        out.add((arcs[0] * 40 + arcs[1]).toByte())
        for (index in 2 until arcs.size) {
            out.addAll(base128(arcs[index]))
        }
        return tlv(TAG_OID, out.toByteArray())
    }

    fun nullValue(): ByteArray = byteArrayOf(TAG_NULL.toByte(), 0)

    fun utf8String(value: String): ByteArray = tlv(TAG_UTF8_STRING, value.toByteArray(Charsets.UTF_8))

    /** UTCTime：`YYMMDDHHMMSSZ`（UTC，秒精度）。 */
    fun utcTime(epochMillis: Long): ByteArray {
        val format = SimpleDateFormat("yyMMddHHmmss'Z'", Locale.US)
        format.timeZone = TimeZone.getTimeZone("UTC")
        return tlv(TAG_UTC_TIME, format.format(Date(epochMillis)).toByteArray(Charsets.US_ASCII))
    }

    fun bitString(bytes: ByteArray): ByteArray = tlv(TAG_BIT_STRING, byteArrayOf(0) + bytes)

    /** 大长度（>127 字节）用长形式编码，否则证书在 128 字节处会直接解析失败。 */
    fun tlv(tag: Int, body: ByteArray): ByteArray {
        val header = ByteArray(1 + 5)
        header[0] = tag.toByte()
        val lengthBytes = encodeLength(body.size)
        System.arraycopy(lengthBytes, 0, header, 1, lengthBytes.size)
        val out = ByteArray(1 + lengthBytes.size + body.size)
        System.arraycopy(header, 0, out, 0, 1 + lengthBytes.size)
        System.arraycopy(body, 0, out, 1 + lengthBytes.size, body.size)
        return out
    }

    private fun encodeLength(length: Int): ByteArray {
        if (length < 0x80) return byteArrayOf(length.toByte())
        var value = length
        val stack = ArrayList<Byte>()
        while (value > 0) {
            stack.add((value and 0xff).toByte())
            value = value shr 8
        }
        val out = ByteArray(stack.size + 1)
        out[0] = (0x80 or stack.size).toByte()
        for (i in stack.indices) out[i + 1] = stack[stack.size - 1 - i]
        return out
    }

    private fun base128(value: Int): List<Byte> {
        require(value >= 0) { "OID 段不能为负" }
        if (value == 0) return listOf(0)
        val out = ArrayList<Byte>()
        var rest = value
        while (rest > 0) {
            out.add(0, (rest and 0x7f).toByte())
            rest = rest shr 7
        }
        // 除最后一个字节外，其余字节的最高位置 1
        for (i in 0 until out.size - 1) {
            out[i] = (out[i].toInt() or 0x80).toByte()
        }
        return out
    }

    private fun concat(parts: Array<out ByteArray>): ByteArray {
        var size = 0
        for (part in parts) size += part.size
        val out = ByteArray(size)
        var offset = 0
        for (part in parts) {
            System.arraycopy(part, 0, out, offset, part.size)
            offset += part.size
        }
        return out
    }

    private const val TAG_INTEGER = 0x02
    private const val TAG_BIT_STRING = 0x03
    private const val TAG_NULL = 0x05
    private const val TAG_OID = 0x06
    private const val TAG_UTF8_STRING = 0x0c
    private const val TAG_SEQUENCE = 0x30
    private const val TAG_SET = 0x31
    private const val TAG_UTC_TIME = 0x17
}
