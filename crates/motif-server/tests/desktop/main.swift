import Foundation
import CoreVideo

let decoder = DesktopVideo()
for seq in 1...3 {
    let bytes = try Data(contentsOf: URL(fileURLWithPath: String(seq)))
    precondition(bytes[3] == seq && (seq != 1 || bytes[8] == 1))
    precondition(decoder.decode(bytes))
    let buffer = decoder.copyPixelBuffer()!.takeRetainedValue()
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.load(as: UInt8.self)
    CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
    print("frame \(seq), sync \(bytes[8]), \(bytes.count) bytes, luma \(y)")
    precondition(abs(Int(y) - 40 * seq) <= 5)
}
decoder.reset()

// Every refinement is also a reference picture. Decode the full sequence.
for path in ["quality", "rate"] {
    let stream = try Data(contentsOf: URL(fileURLWithPath: path))
    var offset = 0
    var seq = 0
    while offset < stream.count {
        let size = stream[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        offset += 4
        let bytes = stream.subdata(in: offset..<(offset + size))
        offset += size
        seq += 1
        precondition(bytes[3] == seq && (seq != 1 || bytes[8] == 1))
        precondition(decoder.decode(bytes))
        let image = decoder.copyPixelBuffer()!.takeRetainedValue()
        precondition(CVPixelBufferGetWidth(image) == 1920 && CVPixelBufferGetHeight(image) == 1080)
    }
    precondition(seq >= 12)
    print("Decoded all \(seq) frames (\(path))")
    decoder.reset()
}
