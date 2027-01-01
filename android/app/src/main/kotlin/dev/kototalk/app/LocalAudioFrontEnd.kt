package dev.kototalk.app

import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.log10
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Pure-Kotlin real-time 16 kHz PCM16 mono high-pass filter faithfully ported
 * from Voxt (https://github.com/sgl-project/sglang-omni), Copyright 2026
 * ActNow and the SGLang-Omni Team, Apache License 2.0
 * (`internal/dsp/highpass.go`).
 *
 * Key invariant (Voxt DSP architecture):
 * Only removes sub-80 Hz rumble/DC offset BEFORE VAD. Leveling runs AFTER VAD
 * in Dart's `VoxtLeveler` so gain changes can never pump ambient noise or
 * deafen voice-activity detection in noisy meeting rooms and cafes.
 */
class LocalAudioFrontEnd(
    private val sampleRate: Int = 16000,
    highPassHz: Double = 80.0,
) {
    private class Biquad(sr: Double, cutoff: Double, q: Double) {
        private val b0: Double
        private val b1: Double
        private val b2: Double
        private val a1: Double
        private val a2: Double
        private var s1 = 0.0
        private var s2 = 0.0

        init {
            val omega = 2.0 * Math.PI * cutoff / sr
            val cosW = cos(omega)
            val alpha = sin(omega) / (2.0 * q)
            val a0 = 1.0 + alpha
            b0 = ((1.0 + cosW) * 0.5) / a0
            b1 = -(1.0 + cosW) / a0
            b2 = ((1.0 + cosW) * 0.5) / a0
            a1 = (-2.0 * cosW) / a0
            a2 = (1.0 - alpha) / a0
        }

        fun step(x: Double): Double {
            val y = b0 * x + s1
            s1 = b1 * x - a1 * y + s2
            s2 = b2 * x - a2 * y
            return y
        }

        /** Settles filter state on constant DC input x0 so startup carries zero thump. */
        fun settle(x0: Double) {
            s2 = b2 * x0
            s1 = b1 * x0 + s2
        }

        fun reset() {
            s1 = 0.0
            s2 = 0.0
        }
    }

    private val sr = sampleRate.coerceAtLeast(8000).toDouble()
    private val hp1 = Biquad(sr, highPassHz, 0.541196100146197)
    private val hp2 = Biquad(sr, highPassHz, 1.3065629648763766)
    private val primeSamples = (sr * 0.02).toInt().coerceAtLeast(1) // 20 ms DC settling
    private var primed = false

    @Volatile var lastRawRmsDb: Double = -120.0
    @Volatile var lastOutRmsDb: Double = -120.0
    @Volatile var lastRawPeakAbs: Int = 0
    @Volatile var lastPeakAbs: Int = 0
    @Volatile var lastClippedCount: Int = 0
    @Volatile var lastAgcGainDb: Double = 0.0

    fun reset() {
        hp1.reset()
        hp2.reset()
        primed = false
        lastRawRmsDb = -120.0
        lastOutRmsDb = -120.0
        lastRawPeakAbs = 0
        lastPeakAbs = 0
        lastClippedCount = 0
    }

    fun processInPlace(pcm16le: ByteArray) {
        val samples = pcm16le.size / 2
        if (samples <= 0) return

        if (!primed) {
            primed = true
            val k = samples.coerceAtMost(primeSamples)
            var dcSum = 0.0
            for (i in 0 until k) {
                val lo = pcm16le[i * 2].toInt() and 0xFF
                val hi = pcm16le[i * 2 + 1].toInt()
                dcSum += ((hi shl 8) or lo).toShort().toDouble()
            }
            hp1.settle(dcSum / k)
        }

        var rawSq = 0.0
        var outSq = 0.0
        var peakRaw = 0
        var peakOut = 0
        var clipped = 0

        for (i in 0 until samples) {
            val lo = pcm16le[i * 2].toInt() and 0xFF
            val hi = pcm16le[i * 2 + 1].toInt()
            val rawShort = ((hi shl 8) or lo).toShort()
            val raw = rawShort.toDouble()
            val rawAbs = abs(rawShort.toInt())
            if (rawAbs > peakRaw) peakRaw = rawAbs
            rawSq += raw * raw

            val y = hp2.step(hp1.step(raw))
            val rounded = if (y.isNaN()) 0 else y.roundToInt()
            val clamped = when {
                rounded > 32767 -> {
                    clipped++
                    32767
                }
                rounded < -32768 -> {
                    clipped++
                    -32768
                }
                else -> rounded
            }
            val outAbs = abs(clamped)
            if (outAbs > peakOut) peakOut = outAbs
            outSq += clamped.toDouble() * clamped.toDouble()
            pcm16le[i * 2] = (clamped and 0xFF).toByte()
            pcm16le[i * 2 + 1] = ((clamped shr 8) and 0xFF).toByte()
        }

        val rawRms = sqrt(rawSq / samples)
        val outRms = sqrt(outSq / samples)
        lastRawRmsDb = if (rawRms > 1.0) 20.0 * log10(rawRms / 32768.0) else -120.0
        lastOutRmsDb = if (outRms > 1.0) 20.0 * log10(outRms / 32768.0) else -120.0
        lastRawPeakAbs = peakRaw
        lastPeakAbs = peakOut
        lastClippedCount = clipped
        lastAgcGainDb = 0.0
    }
}
