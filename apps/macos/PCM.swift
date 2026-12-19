import AVFoundation

// The tap copies one channel into a fixed 30 s allocation. Conversion happens
// after the input tap is removed; no file I/O, inference or UI work on the tap.
final class Capture {
    private let lock = NSLock()
    private let samples: AVAudioPCMBuffer
    init?(rate: Double) {
        guard rate >= 8000, rate <= 192000,
              let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 30)) else {
            return nil
        }
        samples = b
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let input = buffer.floatChannelData?[0] else { return }
        lock.lock()
        defer { lock.unlock() }
        let n = min(buffer.frameLength, samples.frameCapacity - samples.frameLength)
        if n == 0 { return }
        let dest = samples.floatChannelData![0] + Int(samples.frameLength)
        if buffer.stride == 1 { dest.update(from: input, count: Int(n)) }
        else { for i in 0..<Int(n) { dest[i] = input[i * buffer.stride] } }
        samples.frameLength += n
    }
    func input() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard samples.frameLength > 0,
              let f = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: samples.format, to: f),
              let output = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 480000) else { throw VoiceError.invalid }
        var sent = false
        var error: NSError?
        let result = converter.convert(to: output, error: &error) { [samples] _, status in
            if sent { status.pointee = .endOfStream; return nil }
            status.pointee = .haveData
            sent = true
            return samples
        }
        let n = Int(output.frameLength)
        guard result != .error, n > 1600, let values = output.floatChannelData?[0],
              UnsafeBufferPointer(start: values, count: n).contains(where: { abs($0) > 0.002 })
        else { throw VoiceError.silence }
        return Data(bytes: values, count: n * 4)
    }
}

enum NativeAudio {
    static let ids: [String:UInt32] = [
        "af_heart":3, "af_bella":2, "af_nicole":6, "af_sky":10,
        "am_adam":11, "am_michael":16, "am_onyx":17, "am_fenrir":14
    ]
    static func buffer(_ data: Data) throws -> AVAudioPCMBuffer {
        guard !data.isEmpty, data.count % 4 == 0,
              let f = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1),
              let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(data.count / 4))
        else { throw VoiceError.invalid }
        b.frameLength = b.frameCapacity
        let dst = b.floatChannelData![0]
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: dst, count: data.count))
        let samples = UnsafeBufferPointer(start: dst, count: Int(b.frameLength))
        guard samples.allSatisfy({ $0.isFinite && abs($0) < 4 }),
              samples.contains(where: { abs($0) > 0.002 }) else { throw VoiceError.silence }
        return b
    }
}
