package com.example.payment_tracker

import android.app.Activity
import android.content.Intent
import android.util.Base64
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors
import java.util.zip.GZIPInputStream
import java.util.zip.GZIPOutputStream
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "payment_tracker/backup"
        private const val CREATE_BACKUP_REQUEST = 4101
        private const val OPEN_BACKUP_REQUEST = 4102
        private const val BACKUP_FORMAT = "payment_tracker_release_encrypted_backup"
        // Version 2 compresses the snapshot before encrypting it. Version 1 files,
        // which are not compressed, can still be restored.
        private const val BACKUP_VERSION = 2
        private const val MAX_BACKUP_BYTES = 32 * 1024 * 1024
        private const val MAX_SNAPSHOT_BYTES = 64 * 1024 * 1024
        private const val PBKDF2_ITERATIONS = 310_000
    }

    private data class PendingCreate(
        val result: MethodChannel.Result,
        val content: String,
    )

    private class BackupTooLargeException : Exception()

    private val backupWorker = Executors.newSingleThreadExecutor()
    private var busy = false

    private var pendingCreate: PendingCreate? = null
    private var pendingOpenResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result -> handleBackupCall(call, result) }
    }

    private fun handleBackupCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "createEncryptedBackup" -> createEncryptedBackup(call, result)
            "chooseEncryptedBackup" -> chooseEncryptedBackup(result)
            "decryptBackup" -> decryptBackup(call, result)
            else -> result.notImplemented()
        }
    }

    private fun createEncryptedBackup(call: MethodCall, result: MethodChannel.Result) {
        if (!begin(result)) return
        val payload = call.argument<String>("payload")
        val password = call.argument<String>("password")
        val suggestedName = call.argument<String>("suggestedName")
        if (payload.isNullOrEmpty() || password.isNullOrEmpty() || suggestedName.isNullOrEmpty()) {
            fail(result, "invalid_arguments", "Backup details are missing.")
            return
        }
        backupWorker.execute {
            try {
                val snapshot = payload.toByteArray(Charsets.UTF_8)
                if (snapshot.size > MAX_SNAPSHOT_BYTES) throw BackupTooLargeException()
                val encrypted = encrypt(snapshot, password)
                // Never save a file that restore would refuse to read.
                if (encrypted.length > MAX_BACKUP_BYTES) throw BackupTooLargeException()
                runOnUiThread {
                    try {
                        check(!isFinishing && !isDestroyed)
                        pendingCreate = PendingCreate(result, encrypted)
                        startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "application/octet-stream"
                            putExtra(Intent.EXTRA_TITLE, suggestedName)
                        }, CREATE_BACKUP_REQUEST)
                    } catch (_: Exception) {
                        pendingCreate = null
                        fail(result, "picker_failed", "Could not open the document picker.")
                    }
                }
            } catch (_: BackupTooLargeException) {
                runOnUiThread { fail(result, "too_large", "There is too much data for one backup file. Nothing was saved.") }
            } catch (_: Exception) {
                runOnUiThread { fail(result, "encryption_failed", "Could not encrypt the backup. Nothing was saved.") }
            }
        }
    }

    private fun begin(result: MethodChannel.Result): Boolean {
        if (busy) {
            result.error("busy", "Another backup action is already in progress.", null)
            return false
        }
        busy = true
        return true
    }

    private fun fail(result: MethodChannel.Result, code: String, message: String) {
        busy = false
        result.error(code, message, null)
    }

    private fun chooseEncryptedBackup(result: MethodChannel.Result) {
        if (!begin(result)) return
        pendingOpenResult = result
        try {
            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "application/octet-stream"
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }, OPEN_BACKUP_REQUEST)
        } catch (_: Exception) {
            pendingOpenResult = null
            fail(result, "picker_failed", "Could not open the document picker.")
        }
    }

    private fun decryptBackup(call: MethodCall, result: MethodChannel.Result) {
        if (!begin(result)) return
        val content = call.argument<String>("encryptedContent")
        val password = call.argument<String>("password")
        if (content.isNullOrEmpty() || password.isNullOrEmpty()) {
            fail(result, "invalid_arguments", "Backup details are missing.")
            return
        }
        backupWorker.execute {
            try {
                require(content.toByteArray(Charsets.UTF_8).size <= MAX_BACKUP_BYTES)
                val payload = decrypt(content, password)
                runOnUiThread { busy = false; result.success(payload) }
            } catch (_: Exception) {
                runOnUiThread { fail(result, "decryption_failed", "Wrong password, unsupported format, or damaged backup file.") }
            }
        }
    }

    @Deprecated("Deprecated in Android SDK")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            CREATE_BACKUP_REQUEST -> finishCreateBackup(resultCode, data)
            OPEN_BACKUP_REQUEST -> finishOpenBackup(resultCode, data)
        }
    }

    private fun finishCreateBackup(resultCode: Int, data: Intent?) {
        val pending = pendingCreate ?: return
        pendingCreate = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            fail(pending.result, "cancelled", "Backup save cancelled.")
            return
        }
        backupWorker.execute {
            try {
                contentResolver.openOutputStream(uri, "wt")?.use {
                    it.write(pending.content.toByteArray(Charsets.UTF_8))
                } ?: throw IOException("Could not open selected file.")
                runOnUiThread { busy = false; pending.result.success(null) }
            } catch (_: Exception) {
                runOnUiThread { fail(pending.result, "write_failed", "Could not save the backup file.") }
            }
        }
    }

    private fun finishOpenBackup(resultCode: Int, data: Intent?) {
        val result = pendingOpenResult ?: return
        pendingOpenResult = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            fail(result, "cancelled", "Backup selection cancelled.")
            return
        }
        backupWorker.execute {
            try {
                val content = contentResolver.openInputStream(uri)?.use { stream ->
                    val output = ByteArrayOutputStream()
                    val buffer = ByteArray(8192)
                    while (true) {
                        val count = stream.read(buffer)
                        if (count < 0) break
                        require(output.size() + count <= MAX_BACKUP_BYTES)
                        output.write(buffer, 0, count)
                    }
                    output.toString("UTF-8")
                } ?: throw IOException("Could not open selected file.")
                runOnUiThread { busy = false; result.success(content) }
            } catch (_: Exception) {
                runOnUiThread { fail(result, "read_failed", "Could not read backup (maximum file size: 32 MB).") }
            }
        }
    }

    override fun onDestroy() {
        pendingCreate?.result?.error("cancelled", "Backup activity closed.", null)
        pendingOpenResult?.error("cancelled", "Backup activity closed.", null)
        pendingCreate = null
        pendingOpenResult = null
        backupWorker.shutdown()
        super.onDestroy()
    }

    private fun encrypt(snapshot: ByteArray, password: String): String {
        val salt = ByteArray(16).also { SecureRandom().nextBytes(it) }
        val nonce = ByteArray(12).also { SecureRandom().nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, passwordKey(password, salt), GCMParameterSpec(128, nonce))
        val ciphertext = cipher.doFinal(compress(snapshot))
        return JSONObject()
            .put("format", BACKUP_FORMAT)
            .put("format_version", BACKUP_VERSION)
            .put("kdf", "PBKDF2WithHmacSHA1")
            .put("iterations", PBKDF2_ITERATIONS)
            .put("salt", Base64.encodeToString(salt, Base64.NO_WRAP))
            .put("compression", "gzip")
            .put("cipher", "AES-256-GCM")
            .put("nonce", Base64.encodeToString(nonce, Base64.NO_WRAP))
            .put("ciphertext", Base64.encodeToString(ciphertext, Base64.NO_WRAP))
            .toString()
    }

    private fun decrypt(encryptedContent: String, password: String): String {
        val envelope = JSONObject(encryptedContent)
        val version = envelope.optInt("format_version")
        if (envelope.optString("format") != BACKUP_FORMAT ||
            version !in 1..BACKUP_VERSION ||
            (version == 2 && envelope.optString("compression") != "gzip") ||
            envelope.optString("kdf") != "PBKDF2WithHmacSHA1" ||
            envelope.optInt("iterations") != PBKDF2_ITERATIONS ||
            envelope.optString("cipher") != "AES-256-GCM") {
            throw IllegalArgumentException("Unsupported backup format.")
        }

        val salt = Base64.decode(envelope.getString("salt"), Base64.NO_WRAP)
        val nonce = Base64.decode(envelope.getString("nonce"), Base64.NO_WRAP)
        val ciphertext = Base64.decode(envelope.getString("ciphertext"), Base64.NO_WRAP)
        require(salt.size == 16 && nonce.size == 12 && ciphertext.size >= 16)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, passwordKey(password, salt), GCMParameterSpec(128, nonce))
        val plaintext = cipher.doFinal(ciphertext)
        return (if (version == 1) plaintext else decompress(plaintext)).toString(Charsets.UTF_8)
    }

    private fun compress(data: ByteArray): ByteArray {
        val output = ByteArrayOutputStream()
        GZIPOutputStream(output).use { it.write(data) }
        return output.toByteArray()
    }

    private fun decompress(data: ByteArray): ByteArray =
        GZIPInputStream(data.inputStream()).use { stream ->
            val output = ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            while (true) {
                val count = stream.read(buffer)
                if (count < 0) break
                require(output.size() + count <= MAX_SNAPSHOT_BYTES)
                output.write(buffer, 0, count)
            }
            output.toByteArray()
        }

    private fun passwordKey(password: String, salt: ByteArray): SecretKeySpec {
        val keySpec = PBEKeySpec(password.toCharArray(), salt, PBKDF2_ITERATIONS, 256)
        return try {
            val key = SecretKeyFactory.getInstance("PBKDF2WithHmacSHA1")
                .generateSecret(keySpec)
                .encoded
            SecretKeySpec(key, "AES")
        } finally {
            keySpec.clearPassword()
        }
    }
}
