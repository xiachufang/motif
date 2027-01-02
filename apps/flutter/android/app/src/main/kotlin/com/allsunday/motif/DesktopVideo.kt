package io.allsunday.motif

import android.view.InputDevice
import android.os.Handler
import android.os.Looper
import android.view.Surface
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.nio.ByteBuffer
import java.util.concurrent.Executors

/** Texture ownership stays on the platform thread. All codec calls, including
 * release, are serialized off that thread. Dart awaits each decoded frame. */
internal class DesktopVideo(engine: FlutterEngine) {
    private val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "motif/desktop")
    private val textures = engine.renderer
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val active = mutableMapOf<Long, Stream>()

    init {
        channel.setMethodCallHandler(::handle)
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "hardwareKeyboard" -> result.success(InputDevice.getDeviceIds().any { id ->
                val device = InputDevice.getDevice(id)
                device != null && !device.isVirtual &&
                    device.keyboardType == InputDevice.KEYBOARD_TYPE_ALPHABETIC
            })
            "supported" -> worker.execute {
                val supported = runCatching { desktopDecoders.isNotEmpty() }.getOrDefault(false)
                main.post { result.success(supported) }
            }
            "open" -> {
                val producer = textures.createSurfaceProducer()
                active[producer.id()] = Stream(producer)
                result.success(producer.id())
            }
            "close" -> {
                active.remove(call.argument<Number>("id")?.toLong())?.close()
                result.success(null)
            }
            "frame" -> {
                val stream = active[call.argument<Number>("id")?.toLong()]
                val packet = call.argument<ByteArray>("data")
                if (stream == null || packet == null) {
                    result.error("closed", "Desktop closed", null)
                    return
                }
                try {
                    stream.submit(packet, result)
                } catch (e: Exception) {
                    result.error("frame", e.message ?: "Invalid desktop frame", null)
                }
            }
            else -> result.notImplemented()
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        active.values.forEach { it.close() }
        active.clear()
        worker.shutdown()
    }

    private inner class Stream(private val producer: TextureRegistry.SurfaceProducer) {
        private val decoder = DesktopDecoder()
        private var surface: Surface? = null
        private var width = 0
        private var height = 0

        init {
            producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
                override fun onSurfaceCleanup() {
                    surface = null
                }
            })
        }

        fun submit(packet: ByteArray, result: MethodChannel.Result) {
            val data = ByteBuffer.wrap(packet)
            data.position(4)
            val w = data.u16()
            val h = data.u16()
            val sync = data.get().toInt()
            require(w in 1..2880 && h in 1..2880 && sync in 0..1)
            if (surface == null || width != w || height != h) {
                require(sync == 1) { "Display changed. Reconnect to resume." }
                width = w
                height = h
                producer.setSize(w, h)
                surface = producer.surface
            }
            val target = checkNotNull(surface)
            worker.execute {
                try {
                    decoder.decode(data, sync == 1, w, h, target)
                    main.post { result.success(null) }
                } catch (e: Exception) {
                    main.post { result.error("decode", e.message ?: "HEVC decoding failed", null) }
                }
            }
        }

        fun close() {
            producer.setCallback(null)
            worker.execute {
                decoder.release()
                main.post { producer.release() }
            }
        }
    }
}
