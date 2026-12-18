// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.shell

import java.io.File
import java.security.interfaces.RSAPublicKey
import java.util.Base64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ADB 身份与自签证书的**纯 JVM** 验证。
 *
 * 为什么值得单独测：证书内容 adbd 不看，但它必须是一张结构合法的 X.509，而
 * DER 编码写错的表现是「设备上和 adbd 握手时 verify 失败」——那条链路没有设备
 * 就跑不起来，本地能提前抓到的只有这一层。手写的长度编码是最容易错的地方
 * （128 字节整数边界），所以这里对长形式长度、签名可验、公钥一致都做了断言。
 */
class AdbKeyMaterialTest {

    @Test
    fun `self signed certificate parses and verifies`() {
        val material = AdbKeyStore.create()
        val certificate = material.certificate

        // 结构：能被 CertificateFactory 解析出来（DER 合法）。
        assertNotNull(certificate)
        // 签名：用证书自己的公钥验签。写错签名算法/编码时这里就会失败。
        certificate.verify(certificate.publicKey)
        // subject 是我们写的 CN，adbd 的授权弹窗里显示的就是它。
        assertTrue(
            "subject 应包含 CN=DSH Android，实际 ${certificate.subjectX500Principal.name}",
            certificate.subjectX500Principal.name.contains("CN=DSH Android"),
        )
        // 有效期必须覆盖「现在」：adbd 不看，但中间层（如公司代理）会看。
        certificate.checkValidity()
    }

    @Test
    fun `certificate carries an rsa 2048 public key`() {
        val material = AdbKeyStore.create()
        val publicKey = material.publicKey as RSAPublicKey
        assertEquals(2048, publicKey.modulus.bitLength())
    }

    @Test
    fun `der encoding handles long form lengths`() {
        val material = AdbKeyStore.create()
        val encoded = material.certificate.encoded
        // RSA 2048 的证书一定超过 128 字节，也就是一定走 DER 的长形式长度。
        // 这条断言保证 `encodeLength` 的长形式分支真的被覆盖率到（短形式写错
        // 只会在更大的输入上才暴露）。
        assertTrue("证书长度 ${encoded.size} 应大于 128", encoded.size > 128)
        // 第一字节是 SEQUENCE，第二字节高位为 1 = 长形式。
        assertEquals(0x30, encoded[0].toInt() and 0xff)
        assertTrue("长度字节应为长形式", (encoded[1].toInt() and 0x80) != 0)
    }

    @Test
    fun `key material round trips through files`() {
        val dir = createTempDir()
        try {
            val first = AdbKeyStore.loadOrCreate(dir)
            val second = AdbKeyStore.loadOrCreate(dir)

            // 复用同一把私钥是硬要求：换一把等于换一台「电脑」，用户每次都要
            // 在设备上重新点「允许调试」。
            assertEquals(
                Base64.getEncoder().encodeToString(first.privateKey.encoded),
                Base64.getEncoder().encodeToString(second.privateKey.encoded),
            )
            assertNotNull(AdbKeyStore.keyFile(dir).takeIf { it.isFile })
            assertNotNull(AdbKeyStore.certFile(dir).takeIf { it.isFile })
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `corrupted key files are regenerated instead of throwing`() {
        val dir = createTempDir()
        try {
            AdbKeyStore.loadOrCreate(dir)
            // 模拟「上一版写了别的格式」：文件在，但内容不是 PKCS#8。
            AdbKeyStore.keyFile(dir).writeText("not a key")
            val recovered = AdbKeyStore.loadOrCreate(dir)
            recovered.certificate.verify(recovered.certificate.publicKey)
        } finally {
            dir.deleteRecursively()
        }
    }

    private fun createTempDir(): File =
        File.createTempFile("dsh-adbkey", "").let { file ->
            file.delete()
            file.mkdirs()
            file
        }
}
