import AVFoundation
import Foundation

/// Immutable mono PCM. Render snapshots and edits share the same storage.
final class SampleAudio: Codable, Equatable, @unchecked Sendable {
    let name: String
    let rate: Double
    let frames: [Float]
    let peaks: [Float]
    static let frameLimit = 5_760_000
    enum ImportError: Error { case length, format }

    init(name: String, rate: Double, frames: [Float]) throws {
        guard frames.count >= 2, frames.count <= Self.frameLimit else { throw ImportError.length }
        guard rate.isFinite, (1...384000).contains(rate), frames.allSatisfy({ (-1...1).contains($0) }) else { throw ImportError.format }
        _ = SampleInterpolation.filters // Prepare on import or state restoration.
        self.name = name
        self.rate = rate
        self.frames = frames
        let stride = max(1, (frames.count + 511) / 512)
        peaks = Swift.stride(from: 0, to: frames.count, by: stride).map { start in
            frames[start..<min(start + stride, frames.count)].reduce(Float.zero) { max($0, abs($1)) }
        }
    }

    static func == (lhs: SampleAudio, rhs: SampleAudio) -> Bool {
        lhs === rhs || (lhs.name == rhs.name && lhs.rate == rhs.rate && lhs.frames == rhs.frames)
    }

    private enum CodingKeys: String, CodingKey { case name, rate, pcm }
    required convenience init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let data = try c.decode(Data.self, forKey: .pcm)
        guard data.count <= Self.frameLimit * 4, data.count.isMultiple(of: 4) else { throw ImportError.length }
        var frames = [Float](repeating: 0, count: data.count / 4)
        _ = frames.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        try self.init(name: c.decode(String.self, forKey: .name), rate: c.decode(Double.self, forKey: .rate), frames: frames)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(rate, forKey: .rate)
        try c.encode(frames.withUnsafeBytes { Data($0) }, forKey: .pcm)
    }

    static func read(_ url: URL) throws -> SampleAudio {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let length = file.length
        guard (2...Int64(frameLimit)).contains(length) else { throw ImportError.length }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { throw ImportError.format }
        var mono: [Float] = []
        mono.reserveCapacity(Int(length))
        while mono.count < Int(length) {
            let remaining = Int(length) - mono.count
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(remaining, Int(buffer.frameCapacity))))
            let count = Int(buffer.frameLength)
            if count == 0 { break }
            guard mono.count + count <= frameLimit, let channels = buffer.floatChannelData else { throw ImportError.length }
            for i in 0..<count {
                var value: Float = 0
                for c in 0..<Int(format.channelCount) { value += channels[c][i] }
                mono.append(min(1, max(-1, value / Float(format.channelCount))))
            }
        }
        return try SampleAudio(name: url.deletingPathExtension().lastPathComponent, rate: format.sampleRate, frames: mono)
    }
}

struct SampleLoop: Codable, Equatable {
    let audio: SampleAudio
    var start = 0.0
    var end = 1.0
    var gain = 0.7
    var root = 60
    var looping = true
    var reversed = false
    var crossfade = true
}

extension SampleLoop {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(audio: try c.decode(SampleAudio.self, forKey: .audio))
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        gain = try c.decode(Double.self, forKey: .gain)
        root = try c.decode(Int.self, forKey: .root)
        looping = try c.decode(Bool.self, forKey: .looping)
        reversed = try c.decode(Bool.self, forKey: .reversed)
        crossfade = try c.decode(Bool.self, forKey: .crossfade)
        guard (0...1).contains(start), (0...1).contains(end), start < end,
              (0...2).contains(gain), (0...127).contains(root) else {
            throw DecodingError.dataCorruptedError(forKey: .audio, in: c, debugDescription: "Invalid sample playback settings")
        }
    }
}

/// Fractional-delay FIRs for the oversampled voice mixer. Each row has unity DC gain.
/// Interpolating adjacent cutoff rows keeps bends and portamento continuous.
private enum SampleInterpolation {
    static let phases = 128
    static let cutoffIntervals = 16
    static let filters: [SIMD16<Float>] = {
        var table: [SIMD16<Float>] = []
        table.reserveCapacity((phases + 1) * (cutoffIntervals + 1))
        for row in 0...cutoffIntervals {
            let bandwidth = Double(row) / Double(cutoffIntervals)
            for phase in 0...phases {
                var taps = SIMD16<Float>.zero
                for tap in 0..<16 {
                    let x = Double(tap - 7) - Double(phase) / Double(phases)
                    let angle = Double.pi * x * bandwidth
                    let sinc = angle == 0 ? 1 : sin(angle) / angle
                    let window = 0.42 + 0.5 * cos(.pi * x / 8) + 0.08 * cos(.pi * x / 4)
                    taps[tap] = Float(sinc * window)
                }
                table.append(taps / taps.sum())
            }
        }
        return table
    }()

    @inline(__always) static func kernel(fraction: Double, step: Double) -> SIMD16<Float> {
        let phase = fraction * Double(phases)
        let index = min(phases - 1, Int(phase))
        let mix = Float(phase - Double(index))
        func row(_ cutoff: Int) -> SIMD16<Float> {
            let base = cutoff * (phases + 1) + index
            let a = filters[base]
            if mix == 0 { return a }
            return a + (filters[base + 1] - a) * mix
        }
        if step <= 1 { return row(cutoffIntervals) }
        let cutoff = Double(cutoffIntervals) / step
        let lower = min(cutoffIntervals - 1, Int(cutoff))
        let a = row(lower)
        let blend = Float(cutoff - Double(lower))
        if blend == 0 { return a }
        return a + (row(lower + 1) - a) * blend
    }
}

/// Prepared once per render segment. Each voice owns its read position.
struct SampleRegion {
    let patch: SampleLoop
    let first, count, overlap: Int
    let stepPerHz: Double
    let gain: Float

    init(_ patch: SampleLoop, rate: Float) {
        self.patch = patch
        let n = patch.audio.frames.count
        first = min(n - 2, Int(min(1, max(0, patch.start)) * Double(n)))
        count = max(first + 2, Int(min(1, max(0, patch.end)) * Double(n))) - first
        overlap = patch.crossfade && patch.looping ? min(count / 4, Int(patch.audio.rate * 0.005)) : 0
        stepPerHz = patch.audio.rate / Double(rate) / (440 * pow(2, Double(min(127, max(0, patch.root)) - 69) / 12))
        gain = Float(min(2, max(0, patch.gain)))
    }

    @inline(__always) private func read(_ offset: Double, step: Double) -> Float {
        let coordinate = patch.reversed ? Double(count - 1) - offset : offset
        let index = Int(floor(coordinate))
        let fraction = coordinate - Double(index)
        if fraction == 0 && step <= 1 { return patch.audio.frames[first + index] }
        let kernel = SampleInterpolation.kernel(fraction: fraction, step: step)
        let start = index - 7
        let samples: SIMD16<Float>
        if start >= 0 && start + 16 <= count {
            samples = patch.audio.frames.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: (first + start) * MemoryLayout<Float>.stride,
                                 as: SIMD16<Float>.self)
            }
        } else {
            // Keep the filter inside the trim. Only a plain loop is periodic here:
            // the two legs of a crossfade each extend their own endpoint.
            var edge = SIMD16<Float>.zero
            if patch.looping && overlap == 0 {
                var i = start % count
                if i < 0 { i += count }
                for tap in 0..<16 {
                    edge[tap] = patch.audio.frames[first + i]
                    i += 1
                    if i == count { i = 0 }
                }
            } else {
                for tap in 0..<16 {
                    let i = min(count - 1, max(0, start + tap))
                    edge[tap] = patch.audio.frames[first + i]
                }
            }
            samples = edge
        }
        // Reduce in parallel across four SIMD lanes before the final horizontal sum.
        let products = samples * kernel
        let pairs = products.lowHalf + products.highHalf
        return (pairs.lowHalf + pairs.highHalf).sum()
    }

    @inline(__always) func sample(position: inout Double, hz: Float) -> Float {
        if position >= Double(count) {
            guard patch.looping else { return 0 }
            position = Double(overlap) + (position - Double(count)).truncatingRemainder(dividingBy: Double(count - overlap))
        }
        let step = Double(hz) * stepPerHz
        var value = read(position, step: step)
        if overlap > 0 && position >= Double(count - overlap) {
            let t = position - Double(count - overlap)
            value += (read(t, step: step) - value) * Float(t / Double(overlap))
        }
        position += step
        return value * gain
    }
}

enum SampleProgramStore {
    static func url(_ key: String) throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "SynthApp").appendingPathComponent("Programs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(key + ".json")
    }
    static func save(_ data: Data, key: String) throws { try data.write(to: url(key), options: .atomic) }
    static func load(_ key: String) throws -> Data? {
        let path = try url(key)
        if FileManager.default.fileExists(atPath: path.path) { return try Data(contentsOf: path) }
        return UserDefaults.standard.data(forKey: key)
    }
}
