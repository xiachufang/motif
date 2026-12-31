package io.allsunday.motif

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.view.Surface
import java.nio.ByteBuffer

private const val HEVC = MediaFormat.MIMETYPE_VIDEO_HEVC

internal val desktopDecoders by lazy {
    MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { info ->
        !info.isEncoder && info.supportedTypes.any { it.equals(HEVC, true) }
    }.sortedByDescending { Build.VERSION.SDK_INT >= 29 && it.isHardwareAccelerated }
}

internal class DesktopDecoder {
    private var codec: MediaCodec? = null
    private var config: ByteArray? = null
    private var output: Surface? = null
    private val info = MediaCodec.BufferInfo()

    fun release() {
        runCatching { codec?.release() }
        codec = null
        output = null
        config = null
    }

    private fun start(w: Int, h: Int, target: Surface, csd: ByteArray, sample: ByteBuffer) {
        release()
        for (candidate in desktopDecoders) {
            val caps = candidate.getCapabilitiesForType(HEVC)
            if (caps.videoCapabilities?.isSizeSupported(w, h) != true) continue
            val format = MediaFormat.createVideoFormat(HEVC, w, h)
            format.setByteBuffer("csd-0", ByteBuffer.wrap(csd))
            format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxOf(1024 * 1024, w * h))
            if (Build.VERSION.SDK_INT >= 30 &&
                caps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            try {
                val next = MediaCodec.createByCodecName(candidate.name)
                codec = next
                next.configure(format, target, null, 0)
                next.start()
                // Some implementations accept the format but buffer multiple
                // pictures. Retry this independent sync sample on the next
                // decoder if the first one cannot output it on its own.
                render(next, sample.duplicate(), true)
                config = csd
                output = target
                return
            } catch (_: Exception) {
                release()
            }
        }
        error("Cannot decode HEVC at ${w}×${h}. Try a smaller virtual display.")
    }

    fun decode(data: ByteBuffer, sync: Boolean, w: Int, h: Int, target: Surface) {
        val configBytes = if (sync) {
            // Motif prefixes VPS/SPS/PPS with 16-bit lengths. Android
            // expects a single Annex B codec-specific buffer.
            val csd = ByteBuffer.allocate(minOf(data.remaining() + 6, 3 * (65535 + 4)))
            repeat(3) { index ->
                val length = data.u16()
                require(length in 2..data.remaining())
                require((data.get(data.position()).toInt() shr 1) and 63 == 32 + index)
                csd.putInt(1)
                csd.put(data.array(), data.position(), length)
                data.position(data.position() + length)
            }
            csd.array().copyOf(csd.position())
        } else null
        require(data.hasRemaining())
        // Replace the four-byte sample lengths in place with start codes.
        val sample = data.slice()
        while (data.hasRemaining()) {
            val start = data.position()
            val length = data.int
            require(length in 2..data.remaining())
            data.putInt(start, 1)
            data.position(data.position() + length)
        }
        if (configBytes != null && (output !== target || !configBytes.contentEquals(config))) {
            start(w, h, target, configBytes, sample)
        } else {
            render(checkNotNull(codec), sample, sync)
        }
    }

    private fun render(current: MediaCodec, sample: ByteBuffer, sync: Boolean) {
        val input = current.dequeueInputBuffer(1_000_000)
        check(input >= 0) { "HEVC decoder input timed out" }
        val bytes = sample.remaining()
        val buffer = checkNotNull(current.getInputBuffer(input))
        require(buffer.remaining() >= bytes) { "HEVC frame exceeds decoder buffer" }
        buffer.put(sample)
        val flags = if (sync) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
        current.queueInputBuffer(input, 0, bytes, System.nanoTime() / 1000, flags)
        // Only acknowledge after actual decoder output. No B-frames or
        // frame reordering are used by the desktop sender.
        while (true) {
            val index = current.dequeueOutputBuffer(info, 1_500_000)
            check(index != MediaCodec.INFO_TRY_AGAIN_LATER) { "HEVC decoder output timed out" }
            if (index < 0) continue
            val picture = info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0
            current.releaseOutputBuffer(index, picture)
            if (picture) return
        }
    }
}

internal fun ByteBuffer.u16() = short.toInt() and 0xffff
