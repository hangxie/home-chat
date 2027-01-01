package com.xiehang.home_chat

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRouting
import android.media.AudioTrack
import android.os.Build
import android.util.Log
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.LinkedBlockingQueue

/**
 * Low-latency streaming 16-bit LE mono PCM player backed by Android AudioTrack.
 *
 * Uses USAGE_VOICE_COMMUNICATION + CONTENT_TYPE_SPEECH when full-duplex barge-in
 * is enabled so Android's hardware Acoustic Echo Canceler (AEC) cancels TTS
 * playback cleanly on physical devices, and USAGE_MEDIA otherwise for full media
 * speaker quality and volume.
 */
class VoicePcmPlayer(messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val samples = LinkedBlockingQueue<ByteArray>()

    @Volatile
    private var running = false
    @Volatile private var paused = false
    private var playbackThread: Thread? = null
    private var audioTrack: AudioTrack? = null
    private var totalFeeds: Long = 0
    private var lastZeroFeed: Long = -1

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "setup" -> {
                    val sampleRate = call.argument<Int>("sample_rate") ?: 24000
                    val channels = call.argument<Int>("num_channels") ?: 1
                    val voiceComm = call.argument<Boolean>("voice_communication") ?: false
                    setup(sampleRate, channels, voiceComm)
                    result.success(true)
                }
                "feed" -> {
                    val bytes = call.argument<ByteArray>("buffer") ?: ByteArray(0)
                    if (!running) {
                        result.error("NOT_READY", "setup must be called before feed", null)
                        return
                    }
                    if (bytes.isNotEmpty()) {
                        synchronized(samples) {
                            // Split into ~20 ms chunks for responsive interruption on stop().
                            val chunkSize = 960
                            var offset = 0
                            while (offset < bytes.size) {
                                val end = minOf(offset + chunkSize, bytes.size)
                                samples.add(bytes.copyOfRange(offset, end))
                                offset = end
                            }
                            totalFeeds += 1
                        }
                    }
                    result.success(true)
                }
                "pause" -> {
                    paused = call.arguments == true
                    if (paused) audioTrack?.pause() else audioTrack?.play()
                    result.success(null)
                }
                "release" -> {
                    release()
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("AUDIO_ERROR", e.message, null)
        }
    }

    private fun setup(sampleRate: Int, channels: Int, voiceCommunication: Boolean) {
        release()

        val channelMask = if (channels == 2) {
            AudioFormat.CHANNEL_OUT_STEREO
        } else {
            AudioFormat.CHANNEL_OUT_MONO
        }
        val minBuf = AudioTrack.getMinBufferSize(
            sampleRate,
            channelMask,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        require(minBuf > 0) { "Invalid AudioTrack buffer size: $minBuf" }
        val bufferBytes = maxOf(minBuf * 2, sampleRate * channels * 2 / 10)

        val attributes = AudioAttributes.Builder()
            .setUsage(
                if (voiceCommunication) {
                    AudioAttributes.USAGE_VOICE_COMMUNICATION
                } else {
                    AudioAttributes.USAGE_MEDIA
                },
            )
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()

        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(sampleRate)
            .setChannelMask(channelMask)
            .build()

        val track = AudioTrack.Builder()
            .setAudioAttributes(attributes)
            .setAudioFormat(format)
            .setBufferSizeInBytes(bufferBytes)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()

        check(track.state == AudioTrack.STATE_INITIALIZED) {
            track.release()
            "AudioTrack failed to initialize"
        }

        synchronized(samples) {
            samples.clear()
            totalFeeds = 0
            lastZeroFeed = -1
        }

        if (Build.VERSION.SDK_INT >= 24) {
            // Record only route types, never device names, addresses or speech.
            track.addOnRoutingChangedListener(AudioRouting.OnRoutingChangedListener { output ->
                Log.i("HomeChatAudio", "TTS usage=${attributes.usage} output=${output.routedDevice?.type}")
            }, mainHandler)
        }
        audioTrack = track
        paused = false
        track.play()
        running = true
        playbackThread = Thread({ playbackLoop(track) }, "HomeChatPcmPlayback").apply {
            priority = Thread.MAX_PRIORITY
            start()
        }
    }

    private fun playbackLoop(track: AudioTrack) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
        while (running) {
            val chunk = try {
                samples.take()
            } catch (_: InterruptedException) {
                break
            }
            if (!running) break

            // pause() can interrupt a blocking write after a partial transfer.
            var offset = 0
            while (running && offset < chunk.size) {
                if (paused) {
                    try {
                        Thread.sleep(20)
                    } catch (_: InterruptedException) {
                        break
                    }
                    continue
                }
                val count = track.write(chunk, offset, chunk.size - offset, AudioTrack.WRITE_BLOCKING)
                if (count < 0) break
                offset += count
            }

            var notifyDrained = false
            synchronized(samples) {
                if (samples.isEmpty() && lastZeroFeed != totalFeeds) {
                    lastZeroFeed = totalFeeds
                    notifyDrained = true
                }
            }
            if (notifyDrained && running) {
                mainHandler.post {
                    channel.invokeMethod("onDrained", null)
                }
            }
        }

        try {
            track.pause()
            track.flush()
            track.stop()
        } catch (_: IllegalStateException) {
            // Already stopped.
        } finally {
            track.release()
        }
    }

    fun release() {
        running = false
        audioTrack?.pause()
        val thread = playbackThread
        playbackThread = null
        synchronized(samples) {
            samples.clear()
        }
        if (thread != null) {
            thread.interrupt()
            try {
                thread.join(500)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
        audioTrack = null
    }

    companion object {
        const val CHANNEL_NAME = "com.xiehang.home_chat/pcm_player"
    }
}
