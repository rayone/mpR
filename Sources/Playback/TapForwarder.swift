import Foundation
@preconcurrency import AVFoundation

/// Converts tap-mixer float PCM to interleaved int24 or int16 and hands it to a sink.
/// Owns all state the tap callback touches (converter, preallocated output buffers), so the
/// callback never reads main-actor state and never allocates audio conversion buffers.
/// The tap callback is the only caller of `forward`, so access is single-threaded.
final class TapForwarder: @unchecked Sendable {
    let bits: Int
    private let converter: AVAudioConverter?
    private let outBuffer: AVAudioPCMBuffer?
    private var scratch: [UInt8]
    private let handler: (Data) -> Void

    init?(inFormat: AVAudioFormat, maxFrames: AVAudioFrameCount, bits: Int = 24, handler: @escaping (Data) -> Void) {
        guard (bits == 24 || bits == 16), inFormat.sampleRate > 0 else { return nil }
        self.bits = bits
        self.handler = handler
        self.scratch = [UInt8](repeating: 0, count: Int(maxFrames) * 2 * (bits / 8))
        let targetFormat: AVAudioFormat?
        if bits == 24 {
            targetFormat = (inFormat.commonFormat == .pcmFormatFloat32 && !inFormat.isInterleaved)
                ? nil
                : AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFormat.sampleRate, channels: 2, interleaved: false)
        } else {
            targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: inFormat.sampleRate, channels: 2, interleaved: true)
        }
        if let targetFormat {
            guard let conv = AVAudioConverter(from: inFormat, to: targetFormat),
                  let buf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: maxFrames) else { return nil }
            converter = conv
            outBuffer = buf
        } else {
            converter = nil
            outBuffer = nil
        }
    }

    func forward(_ input: AVAudioPCMBuffer) {
        let frames = Int(input.frameLength)
        let bytesPerSample = bits / 8
        guard frames > 0, frames * 2 * bytesPerSample <= scratch.count else { return }
        if bits == 24 {
            forward24(input, frames: frames)
        } else {
            forward16(input)
        }
    }

    private func forward24(_ input: AVAudioPCMBuffer, frames: Int) {
        let source: AVAudioPCMBuffer
        if let converter, let outBuffer {
            guard convert(input, with: converter, into: outBuffer) else { return }
            source = outBuffer
        } else {
            source = input
        }
        let n = Int(source.frameLength)
        guard n > 0, n * 6 <= scratch.count, let ch = source.floatChannelData else { return }
        let left = ch[0]
        let right = ch[source.format.channelCount > 1 ? 1 : 0]
        for i in 0..<n {
            pack24(left[i], at: i * 6)
            pack24(right[i], at: i * 6 + 3)
        }
        scratch.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            handler(Data(bytes: base, count: n * 6))
        }
    }

    @inline(__always)
    private func pack24(_ sample: Float, at offset: Int) {
        let clamped = max(-1.0 as Float, min(1.0 as Float, sample))
        let v = Int32((clamped * 8_388_607.0).rounded())
        scratch[offset] = UInt8(truncatingIfNeeded: v)
        scratch[offset + 1] = UInt8(truncatingIfNeeded: v >> 8)
        scratch[offset + 2] = UInt8(truncatingIfNeeded: v >> 16)
    }

    private func forward16(_ input: AVAudioPCMBuffer) {
        guard let converter, let outBuffer, convert(input, with: converter, into: outBuffer),
              outBuffer.frameLength > 0, let ch = outBuffer.int16ChannelData else { return }
        handler(Data(bytes: ch[0], count: Int(outBuffer.frameLength) * 4))
    }

    private func convert(_ input: AVAudioPCMBuffer, with converter: AVAudioConverter, into outBuffer: AVAudioPCMBuffer) -> Bool {
        guard input.frameLength <= outBuffer.frameCapacity else { return false }
        outBuffer.frameLength = 0
        var error: NSError?
        nonisolated(unsafe) var fed = false
        nonisolated(unsafe) let srcBuf = input
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if fed { outStatus.pointee = .noDataNow; return nil }
            fed = true
            outStatus.pointee = .haveData
            return srcBuf
        }
        return status != .error && outBuffer.frameLength > 0
    }
}
