package com.nodedeck.android.core

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

data class ReleaseAssetInfo(
    val name: String,
    val size: Long,
    val downloadUrl: String
)

data class ReleaseUpdateInfo(
    val currentVersion: String,
    val latestVersion: String,
    val releaseTitle: String,
    val releaseNotes: String,
    val releaseUrl: String,
    val assetName: String,
    val downloadUrl: String,
    val assetSizeBytes: Long,
    val expectedSha256: String?
)

sealed class AppUpdateState {
    data object Idle : AppUpdateState()
    data object Checking : AppUpdateState()
    data class UpToDate(val currentVersion: String) : AppUpdateState()
    data class Available(val info: ReleaseUpdateInfo) : AppUpdateState()
    data class Downloading(
        val info: ReleaseUpdateInfo,
        val bytesReceived: Long,
        val totalBytes: Long
    ) : AppUpdateState()
    data class Verifying(val info: ReleaseUpdateInfo) : AppUpdateState()
    data class ReadyToInstall(val info: ReleaseUpdateInfo, val apkFile: File) : AppUpdateState()
    data class Error(val message: String) : AppUpdateState()

    val availableInfo: ReleaseUpdateInfo?
        get() = when (this) {
            is Available -> info
            is Downloading -> info
            is Verifying -> info
            is ReadyToInstall -> info
            else -> null
        }

    val isBusy: Boolean
        get() = this is Checking || this is Downloading || this is Verifying
}

object AppUpdater {
    const val REPO_OWNER = "LockedFlysher"
    const val REPO_NAME = "NodeDeck"
    const val LATEST_RELEASE_API_URL = "https://api.github.com/repos/$REPO_OWNER/$REPO_NAME/releases/latest"
    const val RELEASES_PAGE_URL = "https://github.com/$REPO_OWNER/$REPO_NAME/releases/latest"

    fun currentAppVersion(context: Context): String {
        return try {
            val info = context.packageManager.getPackageInfo(context.packageName, 0)
            normalizeVersion(info.versionName ?: "2.3.9")
        } catch (_: Exception) {
            "2.3.9"
        }
    }

    fun normalizeVersion(raw: String): String {
        return raw.trim().removePrefix("v").removePrefix("V")
    }

    fun parseVersionComponents(raw: String): List<Long> {
        val core = normalizeVersion(raw).substringBefore('-')
        return core.split('.').filter { it.isNotEmpty() }.map { it.toLongOrNull() ?: 0L }
    }

    fun isNewerVersion(candidate: String, current: String): Boolean {
        val a = parseVersionComponents(candidate)
        val b = parseVersionComponents(current)
        if (a.isEmpty() || b.isEmpty()) return false
        val n = maxOf(a.size, b.size)
        for (i in 0 until n) {
            val av = a.getOrElse(i) { 0L }
            val bv = b.getOrElse(i) { 0L }
            if (av != bv) return av > bv
        }
        return false
    }

    fun parseSha256Sums(text: String): Map<String, String> {
        val result = mutableMapOf<String, String>()
        text.lineSequence().forEach { line ->
            val trimmed = line.trim()
            if (trimmed.isEmpty() || trimmed.startsWith("#")) return@forEach
            val idx = trimmed.indexOfFirst { it.isWhitespace() }
            if (idx <= 0) return@forEach
            val hash = trimmed.substring(0, idx).trim().lowercase()
            val name = trimmed.substring(idx).trim().removePrefix("*")
            if (hash.length == 64 && name.isNotEmpty()) {
                result[name] = hash
            }
        }
        return result
    }

    fun selectAndroidAsset(assets: List<ReleaseAssetInfo>): ReleaseAssetInfo? {
        return assets.firstOrNull {
            val lc = it.name.lowercase()
            lc.startsWith("nodedeck-android-arm64") && lc.endsWith(".apk")
        } ?: assets.firstOrNull { it.name.lowercase().endsWith(".apk") }
    }

    suspend fun checkLatestRelease(currentVersion: String): ReleaseUpdateInfo? = withContext(Dispatchers.IO) {
        val conn = (URL(LATEST_RELEASE_API_URL).openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            connectTimeout = 10_000
            readTimeout = 15_000
            setRequestProperty("Accept", "application/vnd.github+json")
            setRequestProperty("User-Agent", "NodeDeck-Android/$currentVersion")
        }
        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                throw IllegalStateException("GitHub Releases API returned HTTP $code")
            }
            val bodyText = conn.inputStream.bufferedReader().use { it.readText() }
            val json = JSONObject(bodyText)
            if (json.optBoolean("draft", false)) return@withContext null

            val latest = normalizeVersion(json.optString("tag_name", ""))
            if (!isNewerVersion(latest, currentVersion)) {
                return@withContext null
            }

            val assetsArr = json.optJSONArray("assets")
            val assets = mutableListOf<ReleaseAssetInfo>()
            if (assetsArr != null) {
                for (i in 0 until assetsArr.length()) {
                    val obj = assetsArr.optJSONObject(i) ?: continue
                    val name = obj.optString("name", "")
                    val url = obj.optString("browser_download_url", "")
                    val size = obj.optLong("size", 0L)
                    if (name.isNotEmpty() && url.isNotEmpty()) {
                        assets += ReleaseAssetInfo(name = name, size = size, downloadUrl = url)
                    }
                }
            }

            val apkAsset = selectAndroidAsset(assets)
                ?: throw IllegalStateException("No Android APK found in release v$latest")

            var expectedSha: String? = null
            val sumsAsset = assets.firstOrNull { it.name.equals("SHA256SUMS.txt", ignoreCase = true) }
            if (sumsAsset != null) {
                expectedSha = runCatching {
                    val sConn = (URL(sumsAsset.downloadUrl).openConnection() as HttpURLConnection).apply {
                        connectTimeout = 6_000
                        readTimeout = 8_000
                        setRequestProperty("User-Agent", "NodeDeck-Android/$currentVersion")
                    }
                    try {
                        if (sConn.responseCode in 200..299) {
                            val txt = sConn.inputStream.bufferedReader().use { it.readText() }
                            parseSha256Sums(txt)[apkAsset.name]
                        } else null
                    } finally {
                        sConn.disconnect()
                    }
                }.getOrNull()
            }

            ReleaseUpdateInfo(
                currentVersion = normalizeVersion(currentVersion),
                latestVersion = latest,
                releaseTitle = json.optString("name", "").ifBlank { "NodeDeck v$latest" },
                releaseNotes = json.optString("body", ""),
                releaseUrl = json.optString("html_url", RELEASES_PAGE_URL),
                assetName = apkAsset.name,
                downloadUrl = apkAsset.downloadUrl,
                assetSizeBytes = apkAsset.size,
                expectedSha256 = expectedSha
            )
        } finally {
            conn.disconnect()
        }
    }

    suspend fun downloadAndVerifyApk(
        context: Context,
        info: ReleaseUpdateInfo,
        onProgress: (Long, Long) -> Unit,
        onVerifying: () -> Unit
    ): File = withContext(Dispatchers.IO) {
        val updatesDir = File(context.cacheDir, "updates").apply { mkdirs() }
        // Clean stale APKs from previous updates
        updatesDir.listFiles()?.forEach { if (it.name != info.assetName) it.delete() }
        val targetFile = File(updatesDir, info.assetName)
        val tmpFile = File(updatesDir, "${info.assetName}.part")
        if (tmpFile.exists()) tmpFile.delete()

        val conn = (URL(info.downloadUrl).openConnection() as HttpURLConnection).apply {
            requestMethod = "GET"
            instanceFollowRedirects = true
            connectTimeout = 15_000
            readTimeout = 60_000
            setRequestProperty("User-Agent", "NodeDeck-Android/${info.currentVersion}")
        }
        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                throw IllegalStateException("APK download failed (HTTP $code)")
            }
            val total = conn.contentLengthLong.takeIf { it > 0 } ?: info.assetSizeBytes
            val digest = MessageDigest.getInstance("SHA-256")
            var received = 0L
            var lastEmit = 0L

            conn.inputStream.use { input ->
                FileOutputStream(tmpFile).use { out ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        currentCoroutineContext().ensureActive()
                        val read = input.read(buf)
                        if (read <= 0) break
                        out.write(buf, 0, read)
                        digest.update(buf, 0, read)
                        received += read
                        val now = System.currentTimeMillis()
                        if (now - lastEmit >= 120L || received == total) {
                            lastEmit = now
                            onProgress(received, total)
                        }
                    }
                    out.flush()
                }
            }

            onVerifying()
            val actualSha = digest.digest().joinToString("") { "%02x".format(it) }
            val expected = info.expectedSha256?.trim()?.lowercase()
            if (!expected.isNullOrEmpty() && actualSha != expected) {
                tmpFile.delete()
                throw IllegalStateException(
                    "SHA-256 verification failed (expected ${expected.take(12)}..., got ${actualSha.take(12)}...)"
                )
            }

            if (targetFile.exists()) targetFile.delete()
            if (!tmpFile.renameTo(targetFile)) {
                tmpFile.copyTo(targetFile, overwrite = true)
                tmpFile.delete()
            }
            targetFile
        } catch (e: CancellationException) {
            tmpFile.delete()
            throw e
        } catch (e: Exception) {
            tmpFile.delete()
            throw e
        } finally {
            conn.disconnect()
        }
    }

    /**
     * Launches Android's native package installer for the verified APK.
     * Returns `true` if installer UI was launched, or `false` if we redirected the user to grant
     * "Install unknown apps" permission first.
     */
    fun triggerApkInstall(context: Context, apkFile: File): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !context.packageManager.canRequestPackageInstalls()) {
            val permIntent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${context.packageName}")
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(permIntent)
            return false
        }

        val apkUri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            apkFile
        )
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(apkUri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(installIntent)
        return true
    }
}
