package com.clipsync.clip_sync

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
  private var shareChannel: MethodChannel? = null

  // True once Dart has installed its onSharedText handler. Texts that
  // arrive before that (cold start) are stashed in pendingText and
  // pulled by Dart via getInitialSharedText.
  private var dartReady = false
  private var pendingText: String? = null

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
        "shareReady" -> {
          dartReady = true
          result.success(null)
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
}
