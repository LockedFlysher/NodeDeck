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
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

data class ReleaseAssetInfo(
    val name: String,
    val size: Long,
    val downloadUrl: String
)

@Serializable
data class ReleaseUpdateInfo(
    val currentVersion: String,
    val latestVersion: String,
    val releaseTitle: String,
    val releaseNotes: String,
    val releaseUrl: String,
    val assetName: String,
    val downloadUrl: String,
    val assetSizeBytes: Long,
    val expectedSha256: String? = null
)

sealed class CachedUpdateStatus {
    data class Complete(val apkFile: File) : CachedUpdateStatus()
    data class Partial(val partFile: File, val downloadedBytes: Long) : CachedUpdateStatus()
    data object None : CachedUpdateStatus()
}

sealed class AppUpdateState {
    data object Idle : AppUpdateState()
    data object Checking : AppUpdateState()
    data class UpToDate(val currentVersion: String) : AppUpdateState()
    data class Available(
        val info: ReleaseUpdateInfo,
        val cachedPartialBytes: Long = 0L
    ) : AppUpdateState()
    data class Downloading(
        val info: ReleaseUpdateInfo,
        val bytesReceived: Long,
        val totalBytes: Long
    ) : AppUpdateState()
    data class Verifying(val info: ReleaseUpdateInfo) : AppUpdateState()
    data class ReadyToInstall(val info: ReleaseUpdateInfo, val apkFile: File) : AppUpdateState()
    data class Error(
        val message: String,
        val info: ReleaseUpdateInfo? = null,
        val cachedPartialBytes: Long = 0L
    ) : AppUpdateState()

    val availableInfo: ReleaseUpdateInfo?
        get() = when (this) {
            is Available -> info
            is Downloading -> info
            is Verifying -> info
            is ReadyToInstall -> info
            is Error -> info
            else -> null
        }

    val cachedBytes: Long
        get() = when (this) {
            is Available -> cachedPartialBytes
            is Error -> cachedPartialBytes
            is Downloading -> bytesReceived
            is ReadyToInstall -> apkFile.length()
            else -> 0L
        }

    val isBusy: Boolean
        get() = this is Checking || this is Downloading || this is Verifying
}

object AppUpdater {
    const val REPO_OWNER = "LockedFlysher"
    const val REPO_NAME = "NodeDeck"
    const val LATEST_RELEASE_API_URL = "https://api.github.com/repos/$REPO_OWNER/$REPO_NAME/releases/latest"
    const val RELEASES_PAGE_URL = "https://github.com/$REPO_OWNER/$REPO_NAME/releases/latest"
    private const val META_FILE_NAME = "update_meta.json"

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

    fun isNewerVersion(candidate: String, current: String): Boolean =
        uniffi.nodedeck_ffi.ffiIsNewerVersion(candidate, current)

    fun parseSha256Sums(text: String): Map<String, String> =
        uniffi.nodedeck_ffi.ffiParseSha256sums(text).associate { it.filename to it.sha256 }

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

    fun updatesDir(context: Context): File =
        File(context.filesDir, "updates").apply { mkdirs() }

    private fun legacyCacheUpdatesDir(context: Context): File =
        File(context.cacheDir, "updates")

    fun computeFileSha256(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        FileInputStream(file).use { input ->
            val buf = ByteArray(64 * 1024)
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                digest.update(buf, 0, n)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    private val metaJson = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    internal fun saveCachedReleaseInfoToDir(updatesDir: File, info: ReleaseUpdateInfo) {
        runCatching {
            updatesDir.mkdirs()
            val payload = metaJson.encodeToString(info)
            val tmp = File(updatesDir, "$META_FILE_NAME.tmp")
            val dst = File(updatesDir, META_FILE_NAME)
            tmp.writeText(payload)
            if (!tmp.renameTo(dst)) {
                tmp.copyTo(dst, overwrite = true)
                tmp.delete()
            }
        }
    }

    internal fun loadCachedReleaseInfoFromDir(updatesDir: File, currentVersion: String): ReleaseUpdateInfo? {
        val f = File(updatesDir, META_FILE_NAME)
        if (!f.exists() || !f.isFile) return null
        return runCatching {
            val decoded = metaJson.decodeFromString<ReleaseUpdateInfo>(f.readText())
            val latest = normalizeVersion(decoded.latestVersion)
            if (latest.isEmpty() || decoded.assetName.isEmpty() || decoded.downloadUrl.isEmpty()) return null
            decoded.copy(
                currentVersion = normalizeVersion(currentVersion),
                latestVersion = latest,
                releaseTitle = decoded.releaseTitle.ifBlank { "NodeDeck v$latest" },
                releaseUrl = decoded.releaseUrl.ifBlank { RELEASES_PAGE_URL },
                expectedSha256 = decoded.expectedSha256?.takeIf { it.isNotBlank() }
            )
        }.getOrNull()
    }

    internal fun inspectCachedUpdateInDir(
        updatesDir: File,
        info: ReleaseUpdateInfo,
        legacyDir: File? = null
    ): CachedUpdateStatus {
        updatesDir.mkdirs()
        val targetFile = File(updatesDir, info.assetName)
        val tmpFile = File(updatesDir, "${info.assetName}.part")

        // Migrate any completed APK previously saved in cacheDir/updates so existing downloads aren't lost.
        if (!targetFile.exists() && legacyDir != null) {
            val legacyApk = File(legacyDir, info.assetName)
            if (legacyApk.exists() && legacyApk.length() > 0L) {
                runCatching {
                    if (!legacyApk.renameTo(targetFile)) {
                        legacyApk.copyTo(targetFile, overwrite = true)
                        legacyApk.delete()
                    }
                }
            }
        }

        val expectedSha = info.expectedSha256?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (targetFile.exists() && targetFile.isFile && targetFile.length() > 0L) {
            val sizeOk = info.assetSizeBytes <= 0L || targetFile.length() == info.assetSizeBytes
            val shaOk = if (expectedSha != null) {
                runCatching { computeFileSha256(targetFile) == expectedSha }.getOrDefault(false)
            } else {
                sizeOk
            }
            if (shaOk) {
                if (tmpFile.exists()) tmpFile.delete()
                return CachedUpdateStatus.Complete(targetFile)
            } else {
                targetFile.delete()
            }
        }

        if (tmpFile.exists() && tmpFile.isFile && tmpFile.length() > 0L) {
            val len = tmpFile.length()
            if (info.assetSizeBytes > 0L && len > info.assetSizeBytes) {
                // Corrupt oversized partial file; discard safely.
                tmpFile.delete()
                return CachedUpdateStatus.None
            }
            if (info.assetSizeBytes > 0L && len == info.assetSizeBytes) {
                val shaOk = if (expectedSha != null) {
                    runCatching { computeFileSha256(tmpFile) == expectedSha }.getOrDefault(false)
                } else true
                if (shaOk) {
                    if (targetFile.exists()) targetFile.delete()
                    if (!tmpFile.renameTo(targetFile)) {
                        tmpFile.copyTo(targetFile, overwrite = true)
                        tmpFile.delete()
                    }
                    return CachedUpdateStatus.Complete(targetFile)
                } else {
                    tmpFile.delete()
                    return CachedUpdateStatus.None
                }
            }
            return CachedUpdateStatus.Partial(tmpFile, len)
        }
        return CachedUpdateStatus.None
    }

    suspend fun inspectCachedUpdate(context: Context, info: ReleaseUpdateInfo): CachedUpdateStatus =
        withContext(Dispatchers.IO) {
            inspectCachedUpdateInDir(updatesDir(context), info, legacyCacheUpdatesDir(context))
        }

    suspend fun resolveUpdateStateForRelease(context: Context, info: ReleaseUpdateInfo): AppUpdateState =
        withContext(Dispatchers.IO) {
            val dir = updatesDir(context)
            saveCachedReleaseInfoToDir(dir, info)
            when (val cached = inspectCachedUpdateInDir(dir, info, legacyCacheUpdatesDir(context))) {
                is CachedUpdateStatus.Complete -> AppUpdateState.ReadyToInstall(info, cached.apkFile)
                is CachedUpdateStatus.Partial -> AppUpdateState.Available(info, cached.downloadedBytes)
                CachedUpdateStatus.None -> AppUpdateState.Available(info, 0L)
            }
        }

    /**
     * Restores an already-downloaded (or partially downloaded) update from disk immediately on
     * app startup/restart (for example after Android restarts the app when granting
     * "Install unknown apps" permission), avoiding redundant downloads and mobile data loss.
     */
    suspend fun restoreCachedUpdateState(context: Context): AppUpdateState? = withContext(Dispatchers.IO) {
        val dir = updatesDir(context)
        val cur = currentAppVersion(context)
        val cachedInfo = loadCachedReleaseInfoFromDir(dir, cur) ?: return@withContext null
        if (!isNewerVersion(cachedInfo.latestVersion, cur)) {
            // Already upgraded to or past the cached release — clean up stale APK artifacts.
            cleanupUpdatesInDir(dir)
            cleanupUpdatesInDir(legacyCacheUpdatesDir(context))
            return@withContext null
        }
        when (val cached = inspectCachedUpdateInDir(dir, cachedInfo, legacyCacheUpdatesDir(context))) {
            is CachedUpdateStatus.Complete -> AppUpdateState.ReadyToInstall(cachedInfo, cached.apkFile)
            is CachedUpdateStatus.Partial -> AppUpdateState.Available(cachedInfo, cached.downloadedBytes)
            CachedUpdateStatus.None -> null
        }
    }

    suspend fun cleanupAllCachedUpdates(context: Context) = withContext(Dispatchers.IO) {
        cleanupUpdatesInDir(updatesDir(context))
        cleanupUpdatesInDir(legacyCacheUpdatesDir(context))
    }

    private fun cleanupUpdatesInDir(dir: File) {
        if (!dir.exists()) return
        dir.listFiles()?.forEach { runCatching { it.delete() } }
    }

    suspend fun downloadAndVerifyApk(
        context: Context,
        info: ReleaseUpdateInfo,
        onProgress: (Long, Long) -> Unit,
        onVerifying: () -> Unit
    ): File = downloadAndVerifyApkInDir(
        updatesDir = updatesDir(context),
        legacyDir = legacyCacheUpdatesDir(context),
        info = info,
        onProgress = onProgress,
        onVerifying = onVerifying
    )

    internal suspend fun downloadAndVerifyApkInDir(
        updatesDir: File,
        legacyDir: File? = null,
        info: ReleaseUpdateInfo,
        onProgress: (Long, Long) -> Unit,
        onVerifying: () -> Unit
    ): File = withContext(Dispatchers.IO) {
        updatesDir.mkdirs()
        saveCachedReleaseInfoToDir(updatesDir, info)

        // Clean stale APKs from OTHER versions only; preserve current version's APK and .part file!
        updatesDir.listFiles()?.forEach { f ->
            if (f.name != info.assetName && f.name != "${info.assetName}.part" && f.name != META_FILE_NAME) {
                f.delete()
            }
        }

        // Fast path: already downloaded & verified on disk -> 0 bytes transferred!
        when (val existing = inspectCachedUpdateInDir(updatesDir, info, legacyDir)) {
            is CachedUpdateStatus.Complete -> {
                val sz = existing.apkFile.length().coerceAtLeast(info.assetSizeBytes)
                onProgress(sz, sz)
                return@withContext existing.apkFile
            }
            else -> Unit
        }

        val targetFile = File(updatesDir, info.assetName)
        val tmpFile = File(updatesDir, "${info.assetName}.part")

        var attempt = 0
        while (attempt < 2) {
            attempt++
            val resumeFrom = if (tmpFile.exists() && tmpFile.isFile) tmpFile.length() else 0L
            if (resumeFrom > 0L) {
                onProgress(resumeFrom, info.assetSizeBytes.coerceAtLeast(resumeFrom))
            }

            val conn = (URL(info.downloadUrl).openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                instanceFollowRedirects = true
                connectTimeout = 15_000
                readTimeout = 60_000
                setRequestProperty("User-Agent", "NodeDeck-Android/${info.currentVersion}")
                if (resumeFrom > 0L) {
                    setRequestProperty("Range", "bytes=$resumeFrom-")
                }
            }
            try {
                val code = conn.responseCode
                if (code == HttpURLConnection.HTTP_ENTITY_TOO_LARGE || code == 416) {
                    // Range not satisfiable: either already complete or stale .part.
                    if (info.assetSizeBytes > 0L && tmpFile.length() == info.assetSizeBytes) {
                        break
                    }
                    tmpFile.delete()
                    if (attempt < 2) continue
                    throw IllegalStateException("APK download failed (HTTP $code)")
                }
                if (code != HttpURLConnection.HTTP_OK && code != HttpURLConnection.HTTP_PARTIAL) {
                    throw IllegalStateException("APK download failed (HTTP $code)")
                }

                val isResuming = (code == HttpURLConnection.HTTP_PARTIAL && resumeFrom > 0L)
                val contentLen = conn.contentLengthLong
                val total = when {
                    isResuming && contentLen > 0L -> resumeFrom + contentLen
                    !isResuming && contentLen > 0L -> contentLen
                    else -> info.assetSizeBytes
                }
                var received = if (isResuming) resumeFrom else 0L
                var lastEmit = 0L

                conn.inputStream.use { input ->
                    FileOutputStream(tmpFile, isResuming).use { out ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            currentCoroutineContext().ensureActive()
                            val read = input.read(buf)
                            if (read <= 0) break
                            out.write(buf, 0, read)
                            received += read
                            val now = System.currentTimeMillis()
                            if (now - lastEmit >= 120L || (total > 0L && received >= total)) {
                                lastEmit = now
                                onProgress(received, total)
                            }
                        }
                        out.flush()
                    }
                }
                break
            } catch (e: CancellationException) {
                // Keep .part file on disk so the user can resume without losing downloaded data!
                throw e
            } finally {
                conn.disconnect()
            }
        }

        onVerifying()
        val actualSha = computeFileSha256(tmpFile)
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
