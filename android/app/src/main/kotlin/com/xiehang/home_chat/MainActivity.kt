package com.xiehang.home_chat

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.telephony.TelephonyManager
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pcmPlayer: VoicePcmPlayer? = null
    private lateinit var handsFree: MethodChannel
    private var pendingStart: MethodChannel.Result? = null
    private val handler = Handler(Looper.getMainLooper())
    private val audio by lazy { getSystemService(AudioManager::class.java) }
    private var enabled = false
    private var inCall = false
    private var watchingPhone = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        pcmPlayer = VoicePcmPlayer(messenger)
        handsFree = MethodChannel(messenger, "com.xiehang.home_chat/hands_free")
        handsFree.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val permissions = mutableListOf(Manifest.permission.READ_PHONE_STATE)
                    if (Build.VERSION.SDK_INT >= 33) permissions.add(Manifest.permission.POST_NOTIFICATIONS)
                    val missing = permissions.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
                    if (pendingStart != null) {
                        result.error("BUSY", "Permission request pending", null)
                    } else if (missing.isEmpty()) {
                        startHandsFree(result)
                    } else {
                        pendingStart = result
                        requestPermissions(missing.toTypedArray(), 710)
                    }
                }
                "stop" -> {
                    stopHandsFree()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, permissions, results)
        if (code == 710) {
            val result = pendingStart ?: return
            pendingStart = null
            startHandsFree(result)
        }
    }

    private fun startHandsFree(result: MethodChannel.Result) {
        try {
            val intent = Intent(this, HandsFreeService::class.java)
            if (Build.VERSION.SDK_INT >= 26) startForegroundService(intent) else startService(intent)
            enabled = true
            if (checkSelfPermission(Manifest.permission.READ_PHONE_STATE) == PackageManager.PERMISSION_GRANTED) {
                // Protected system broadcast. Re-read aggregate state for dual-SIM phones.
                ContextCompat.registerReceiver(
                    this, phoneState, IntentFilter(TelephonyManager.ACTION_PHONE_STATE_CHANGED),
                    ContextCompat.RECEIVER_EXPORTED,
                )
                watchingPhone = true
            } else {
                handler.post(checkCall)
            }
            inCall = callActive()
            result.success(inCall)
        } catch (e: Exception) {
            stopHandsFree()
            result.error("SERVICE", e.message, null)
        }
    }

    // MODE_IN_COMMUNICATION also describes HomeChat itself. Use the aggregate
    // cellular call state across SIMs, with audio mode as a permission fallback.
    @Suppress("DEPRECATION")
    private fun callActive(): Boolean {
        val phoneAudio = audio.mode == AudioManager.MODE_RINGTONE || audio.mode == AudioManager.MODE_IN_CALL
        if (!watchingPhone) return phoneAudio
        return try {
            getSystemService(TelephonyManager::class.java).callState != TelephonyManager.CALL_STATE_IDLE
        } catch (_: SecurityException) {
            phoneAudio
        } catch (_: UnsupportedOperationException) {
            phoneAudio
        }
    }

    private val phoneState = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == TelephonyManager.ACTION_PHONE_STATE_CHANGED) checkCall.run()
        }
    }

    private val checkCall = object : Runnable {
        override fun run() {
            if (!enabled) return
            val active = callActive()
            if (active != inCall) {
                inCall = active
                handsFree.invokeMethod("call", active)
            }
            if (!watchingPhone) handler.postDelayed(this, 250)
        }
    }

    private fun stopHandsFree() {
        enabled = false
        handler.removeCallbacks(checkCall)
        if (watchingPhone) {
            unregisterReceiver(phoneState)
            watchingPhone = false
        }
        stopService(Intent(this, HandsFreeService::class.java))
    }

    override fun onDestroy() {
        stopHandsFree()
        if (::handsFree.isInitialized) handsFree.setMethodCallHandler(null)
        pcmPlayer?.release()
        pcmPlayer = null
        super.onDestroy()
    }
}
