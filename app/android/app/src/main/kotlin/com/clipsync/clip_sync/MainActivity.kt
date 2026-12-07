package com.clipsync.clip_sync

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.util.Base64
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File

class MainActivity : FlutterActivity() {
  private var shareChannel: MethodChannel? = null
  private var clipboardChannel: MethodChannel? = null

  // True once Dart has installed its onSharedText handler. Texts that
  // arrive before that (cold start) are stashed in pendingText and
  // pulled by Dart via getInitialSharedText.
  private var dartReady = false
  private var pendingText: String? = null

  // Phase 5: same stash for a shared image (base64).
  private var pendingImage: String? = null

  // Phase 5: images handed to Dart are capped so a huge shared file
  // cannot OOM the app (the sync cap is 5MB after compression; the
  // raw share can be bigger, but 20MB raw is the sanity bound).
  private val maxSharedImageBytes = 20 * 1024 * 1024

  override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)
    shareChannel = MethodChannel(
      flutterEngine.dartExecutor.binaryMessenger, "clip_sync/share")
    shareChannel?.setMethodCallHandler { call, result ->
      when (call.method) {
        "getInitialSharedText" -> {
          result.success(pendingText)
          pendingText = null
        }
        "getInitialSharedImage" -> {
          result.success(pendingImage)
          pendingImage = null
        }
        "shareReady" -> {
          dartReady = true
          result.success(null)
        }
        else -> result.notImplemented()
      }
    }
    // Phase 5: clipboard images (read the foreground clipboard, write
    // an image back). The channel is the same one desktop uses.
    clipboardChannel = MethodChannel(
      flutterEngine.dartExecutor.binaryMessenger, "clip_sync/clipboard")
    clipboardChannel?.setMethodCallHandler { call, result ->
      when (call.method) {
        "getClipboardImage" -> result.success(readClipboardImage())
        "setClipboardImage" -> {
          val args = call.arguments as? Map<*, *>
          val data = args?.get("data") as? String
          result.success(data != null && writeClipboardImage(data))
        }
        else -> result.notImplemented()
      }
    }
    handleSharedIntent(intent)
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    setIntent(intent)
    handleSharedIntent(intent)
  }

  private fun handleSharedIntent(intent: Intent?) {
    if (intent?.action == Intent.ACTION_SEND) {
      // Phase 5: an image share (EXTRA_STREAM) wins over the caption
      // text — the image is what the user wants synced.
      val stream: Uri? = if (android.os.Build.VERSION.SDK_INT >= 33) {
        intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
      } else {
        @Suppress("DEPRECATION")
        intent.getParcelableExtra(Intent.EXTRA_STREAM)
      }
      if (stream != null) {
        val bytes = readUriBytes(stream)
        if (bytes != null) {
          val b64 = Base64.encodeToString(bytes, Base64.NO_WRAP)
          if (dartReady) {
            shareChannel?.invokeMethod("onSharedImage", b64)
          } else {
            pendingImage = b64
          }
          return
        }
        // Unreadable or oversize image: fall through to the text.
      }
    }
    val text = when (intent?.action) {
      Intent.ACTION_SEND -> intent.getStringExtra(Intent.EXTRA_TEXT)
      Intent.ACTION_PROCESS_TEXT ->
        intent.getStringExtra(Intent.EXTRA_PROCESS_TEXT)
      else -> null
    } ?: return
    if (dartReady) {
      shareChannel?.invokeMethod("onSharedText", text)
    } else {
      pendingText = text
    }
  }

  /// Read up to [maxSharedImageBytes] from a content URI. Null when
  /// the stream cannot be opened or the image is over the cap.
  private fun readUriBytes(uri: Uri): ByteArray? {
    return try {
      contentResolver.openInputStream(uri)?.use { stream ->
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        var total = 0
        while (true) {
          val n = stream.read(buf)
          if (n < 0) break
          total += n
          if (total > maxSharedImageBytes) return null
          out.write(buf, 0, n)
        }
        out.toByteArray()
      }
    } catch (_: Exception) {
      null
    }
  }

  /// Foreground clipboard image (Phase 5): the first clip item whose
  /// URI actually holds an image, read through the ContentResolver.
  /// Null when the clipboard holds no image. (Android 10+ only lets
  /// the foreground app read the clipboard at all; background reads
  /// return nothing, which is expected — sync runs foreground.)
  /// The format tag is a label only — Dart decodes by content
  /// (only 'dib' changes the decoding path).
  private fun readClipboardImage(): Map<String, String>? {
    val clipboard =
      getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    val clip = clipboard.primaryClip ?: return null
    // Cheap gate first: if the clip description advertises no image
    // MIME type, don't touch any URI (a copied file/document URI
    // must not be read as an "image").
    val description = clip.description
    var advertisesImage = false
    for (i in 0 until description.mimeTypeCount) {
      if (description.getMimeType(i).startsWith("image/")) {
        advertisesImage = true
        break
      }
    }
    if (!advertisesImage) return null
    for (i in 0 until clip.itemCount) {
      val uri = clip.getItemAt(i).uri ?: continue
      val mime = contentResolver.getType(uri) ?: continue
      if (!mime.startsWith("image/")) continue
      val bytes = readUriBytes(uri) ?: continue
      val format = when {
        mime.contains("jpeg") || mime.contains("jpg") -> "jpeg"
        mime.contains("webp") -> "webp"
        mime.contains("gif") -> "gif"
        else -> "png"
      }
      return mapOf(
        "format" to format,
        "data" to Base64.encodeToString(bytes, Base64.NO_WRAP),
      )
    }
    return null
  }

  /// Write a PNG image to the clipboard (Phase 5, restoring an image
  /// from history). The bytes go through a FileProvider cache file
  /// and ClipData.newUri, which is how Android shares image URIs on
  /// the clipboard — the pasting app is granted read access.
  private fun writeClipboardImage(base64Png: String): Boolean {
    val bytes = try {
      Base64.decode(base64Png, Base64.DEFAULT)
    } catch (_: IllegalArgumentException) {
      return false
    }
    return try {
      val dir = File(cacheDir, "shared_images").apply { mkdirs() }
      // Unique name per write: reusing one file lets a pasting app
      // serve its cached copy of the previous image.
      val file = File(dir, "clip-${System.currentTimeMillis()}.png")
      file.writeBytes(bytes)
      val uri = FileProvider.getUriForFile(
        this, "${applicationContext.packageName}.fileprovider", file)
      val clipboard =
        getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
      clipboard.setPrimaryClip(
        ClipData.newUri(contentResolver, "ClipPup image", uri))
      true
    } catch (_: Exception) {
      false
    }
  }
}
