import Foundation
#if os(iOS)
import Flutter
import GameController
#elseif canImport(FlutterMacOS)
import FlutterMacOS
#endif
#if os(iOS) || canImport(FlutterMacOS)
extension DesktopVideo: FlutterTexture {}
#endif
import VideoToolbox

/// Only compressed access units cross the platform channel. The raster thread
/// reads the most recently decoded NV12 surface directly from VideoToolbox.
final class DesktopVideo: NSObject {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private let queue = DispatchQueue(label: "motif.desktop.decode", qos: .userInteractive)

    #if os(iOS) || canImport(FlutterMacOS)
    static func register(_ registrar: FlutterPluginRegistrar) {
        #if os(iOS)
        let textures = registrar.textures()
        let channel = FlutterMethodChannel(name: "motif/desktop", binaryMessenger: registrar.messenger())
        #else
        let textures = registrar.textures
        let channel = FlutterMethodChannel(name: "motif/desktop", binaryMessenger: registrar.messenger)
        #endif
        var active: [Int64: DesktopVideo] = [:]
        channel.setMethodCallHandler { call, result in
            #if os(iOS)
            if call.method == "hardwareKeyboard" {
                result(GCKeyboard.coalesced != nil)
                return
            }
            #endif
            if call.method == "open" {
                let texture = DesktopVideo()
                let id = textures.register(texture)
                active[id] = texture
                result(id)
                return
            }
            guard let args = call.arguments as? [String: Any],
                  let id = (args["id"] as? NSNumber)?.int64Value, let video = active[id] else {
                result(FlutterError(code: "closed", message: "Desktop closed", details: nil))
                return
            }
            if call.method == "close" {
                active.removeValue(forKey: id)
                textures.unregisterTexture(id)
                video.queue.async { video.reset() }
                result(nil)
                return
            }
            guard call.method == "frame", let frame = args["data"] as? FlutterStandardTypedData else {
                result(FlutterMethodNotImplemented)
                return
            }
            video.queue.async {
                let ok = video.decode(frame.data)
                DispatchQueue.main.async {
                    if ok, active[id] === video {
                        textures.textureFrameAvailable(id)
                        result(nil)
                    } else {
                        result(FlutterError(code: "decode", message: "HEVC hardware decode failed", details: nil))
                    }
                }
            }
        }
    }

    #endif

    func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
        lock.lock()
        defer { lock.unlock() }
        return latest.map { Unmanaged.passRetained($0) }
    }

    func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }

    private func configure(_ pointers: [UnsafePointer<UInt8>], _ sizes: [Int]) -> Bool {
        reset()
        var desc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: nil, parameterSetCount: 3, parameterSetPointers: pointers,
            parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil,
            formatDescriptionOut: &desc) == noErr, let desc else { return false }
        let size = CMVideoFormatDescriptionGetDimensions(desc)
        guard (1...2880).contains(size.width), (1...2880).contains(size.height) else { return false }
        format = desc
        #if targetEnvironment(simulator)
        // The simulator may only expose a software HEVC decoder.
        let options: CFDictionary? = nil
        #else
        let options = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
        #endif
        let attrs = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                     kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        return VTDecompressionSessionCreate(allocator: nil, formatDescription: desc,
            decoderSpecification: options, imageBufferAttributes: attrs,
            outputCallback: nil, decompressionSessionOut: &session) == noErr
    }

    // BE32 sequence, BE16 width, BE16 height, sync flag, optional VPS/SPS/PPS
    // (BE16 lengths), then one complete 4-byte length-prefixed HEVC sample.
    func decode(_ data: Data) -> Bool {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard raw.count > 9, let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var offset = 9
            if raw[8] == 1 {
                var pointers = [UnsafePointer<UInt8>]()
                var sizes = [Int]()
                for _ in 0..<3 {
                    guard offset + 2 <= raw.count else { return false }
                    let size = Int(raw[offset]) * 256 + Int(raw[offset+1])
                    offset += 2
                    guard size > 0, offset + size <= raw.count else { return false }
                    pointers.append(base.advanced(by: offset))
                    sizes.append(size)
                    offset += size
                }
                guard configure(pointers, sizes) else { return false }
            }
            guard let session, let format, offset < raw.count else { return false }
            var length = raw.count - offset
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil,
                blockLength: length, blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: length, flags: 0, blockBufferOut: &block) == noErr,
                let block, CMBlockBufferReplaceDataBytes(with: base.advanced(by: offset),
                    blockBuffer: block, offsetIntoDestination: 0, dataLength: length) == noErr else { return false }
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format,
                sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                sampleSizeEntryCount: 1, sampleSizeArray: &length, sampleBufferOut: &sample) == noErr,
                let sample else { return false }
            // No async or temporal processing flags. Callback completes before return.
            var output: CVPixelBuffer?
            let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
                flags: [], infoFlagsOut: nil) { status, _, pixel, _, _ in
                if status == noErr { output = pixel }
            }
            guard status == noErr, let output else { return false }
            lock.lock()
            latest = output
            lock.unlock()
            return true
        }
    }
}
