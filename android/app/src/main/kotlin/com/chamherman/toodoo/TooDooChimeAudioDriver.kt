package com.chamherman.toodoo

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Build
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import kotlin.math.PI
import kotlin.math.sin

/** Contract for Alarm-stream chime playback so Seam 2 unit tests can verify lifecycle cleanly. */
interface AlarmAudioDriver {
    fun start(context: Context, chimeId: String, vibrationOnly: Boolean)
    fun stop()
}

/** Synthesizes the 4 built-in offline chimes on USAGE_ALARM alongside haptic waveforms. */
class TooDooChimeAudioDriver : AlarmAudioDriver {
    private val lock = Any()
    private var audioTrack: AudioTrack? = null
    private var vibrator: Vibrator? = null

    override fun start(context: Context, chimeId: String, vibrationOnly: Boolean) {
        synchronized(lock) {
            stopLocked()
            startVibrationLocked(context, chimeId)
            if (!vibrationOnly) {
                startAudioLocked(chimeId)
            }
        }
    }

    override fun stop() {
        synchronized(lock) {
            stopLocked()
        }
    }

    private fun startAudioLocked(chimeId: String) {
        val samples = synthesizeChimePcm(chimeId)
        val bufferBytes = samples.size * 2
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(SAMPLE_RATE)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
            .build()

        var track: AudioTrack? = null
        try {
            track = AudioTrack.Builder()
                .setAudioAttributes(attributes)
                .setAudioFormat(format)
                .setBufferSizeInBytes(bufferBytes)
                .setTransferMode(AudioTrack.MODE_STATIC)
                .build()
            track.write(samples, 0, samples.size)
            track.setLoopPoints(0, samples.size, -1)
            track.play()
            audioTrack = track
        } catch (_: Throwable) {
            try {
                track?.release()
            } catch (_: Throwable) {
            }
            // Gracefully tolerate headless environments without an active audio mixer.
        }
    }

    @Suppress("DEPRECATION")
    private fun startVibrationLocked(context: Context, chimeId: String) {
        val manager = context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
        val vib = manager?.defaultVibrator ?: return
        if (!vib.hasVibrator()) return

        val timings = when (chimeId) {
            "soft_pulse" -> longArrayOf(0, 220, 280, 220, 680)
            "phosphor_bell" -> longArrayOf(0, 320, 180, 320, 580)
            "retro_radar" -> longArrayOf(0, 180, 140, 180, 140, 240, 520)
            else -> longArrayOf(0, 260, 160, 260, 520)
        }
        val amplitudes = when (chimeId) {
            "soft_pulse" -> intArrayOf(0, 140, 0, 140, 0)
            else -> intArrayOf(0, 255, 0, 255, 0).take(timings.size).let { base ->
                if (base.size == timings.size) base.toIntArray()
                else IntArray(timings.size) { index -> if (index % 2 == 1) 255 else 0 }
            }
        }
        val effect = VibrationEffect.createWaveform(timings, amplitudes, 0)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                vib.vibrate(
                    effect,
                    VibrationAttributes.createForUsage(VibrationAttributes.USAGE_ALARM),
                )
            } else {
                val alarmAudioAttrs = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
                vib.vibrate(effect, alarmAudioAttrs)
            }
            vibrator = vib
        } catch (_: Throwable) {
            // Ignore vibration failures in restricted environments.
        }
    }

    private fun stopLocked() {
        try {
            vibrator?.cancel()
        } catch (_: Throwable) {
        }
        vibrator = null

        val track = audioTrack
        audioTrack = null
        if (track != null) {
            try {
                if (track.playState == AudioTrack.PLAYSTATE_PLAYING) {
                    track.pause()
                    track.flush()
                    track.stop()
                }
            } catch (_: Throwable) {
            } finally {
                try {
                    track.release()
                } catch (_: Throwable) {
                }
            }
        }
    }

    companion object {
        private const val SAMPLE_RATE = 22_050

        internal fun synthesizeChimePcm(chimeId: String): ShortArray {
            val patternHz = when (chimeId) {
                "phosphor_bell" -> doubleArrayOf(659.25, 880.0, 659.25, 0.0)
                "soft_pulse" -> doubleArrayOf(440.0, 0.0, 523.25, 0.0)
                "retro_radar" -> doubleArrayOf(587.33, 783.99, 1046.50, 0.0)
                else -> doubleArrayOf(880.0, 0.0, 880.0, 0.0) // classic_beep
            }
            val stepSamples = (SAMPLE_RATE * 0.25).toInt()
            val totalSamples = stepSamples * patternHz.size
            val output = ShortArray(totalSamples)
            val fadeSamples = (SAMPLE_RATE * 0.015).toInt().coerceAtLeast(1)

            for (stepIndex in patternHz.indices) {
                val freq = patternHz[stepIndex]
                if (freq <= 0.0) continue
                val startOffset = stepIndex * stepSamples
                for (i in 0 until stepSamples) {
                    val env = when {
                        i < fadeSamples -> i.toDouble() / fadeSamples
                        i > stepSamples - fadeSamples -> (stepSamples - i).toDouble() / fadeSamples
                        else -> 1.0
                    }
                    val angle = 2.0 * PI * freq * i / SAMPLE_RATE
                    output[startOffset + i] = (sin(angle) * env * 18_000.0).toInt().toShort()
                }
            }
            return output
        }
    }
}
