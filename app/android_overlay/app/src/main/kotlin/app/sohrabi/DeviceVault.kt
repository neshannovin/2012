package app.sohrabi

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

object DeviceVault {
    @Synchronized fun transform(seal: Boolean, purpose: String, value: String): String {
        val alias = "sohrabi.secrets.v1"
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val key = store.getKey(alias, null) as? SecretKey ?: run {
            require(seal)
            val generator = KeyGenerator.getInstance("AES", "AndroidKeyStore")
            generator.init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            generator.generateKey()
        }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        if (seal) {
            c.init(Cipher.ENCRYPT_MODE, key)
            c.updateAAD(purpose.toByteArray())
            require(c.iv.size == 12)
            return Base64.encodeToString(c.iv + c.doFinal(value.toByteArray()), Base64.NO_WRAP)
        }
        val data = Base64.decode(value, Base64.NO_WRAP)
        require(data.size >= 28)
        c.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, data, 0, 12))
        c.updateAAD(purpose.toByteArray())
        return String(c.doFinal(data, 12, data.size-12), Charsets.UTF_8)
    }
}
