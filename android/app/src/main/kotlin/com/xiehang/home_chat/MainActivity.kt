package com.xiehang.home_chat

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var pcmPlayer: VoicePcmPlayer? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pcmPlayer = VoicePcmPlayer(flutterEngine.dartExecutor.binaryMessenger)
    }

    override fun onDestroy() {
        pcmPlayer?.release()
        pcmPlayer = null
        super.onDestroy()
    }
}
