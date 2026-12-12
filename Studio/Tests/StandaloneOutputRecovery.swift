// Build with the application sources and -D SYNTH_AUDIO_UNIT.
// Uses the actual output device and a mixer tap, without changing device settings.
import AVFoundation

private final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: Float = 0
    private var framesReceived = 0

    func observe(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0] else { return }
        var maximum: Float = 0
        for i in 0..<Int(buffer.frameLength) { maximum = max(maximum, abs(samples[i])) }
        lock.lock()
        framesReceived += Int(buffer.frameLength)
        peak = max(peak, maximum)
        lock.unlock()
    }

    var frames: Int {
        lock.lock()
        defer { lock.unlock() }
        return framesReceived
    }

    func takePeak() -> Float {
        lock.lock()
        defer { lock.unlock() }
        let result = peak
        peak = 0
        return result
    }
}

@main struct StandaloneOutputRecoveryTest {
    @MainActor static func main() throws {
        let engine = SynthEngine()
        var patch = SynthParameters()
        patch.masterVolume = 0.12
        patch.releaseEnabled = false
        engine.applyParameters(patch)
        engine.start()
        defer { engine.stop() }
        guard let graph = Mirror(reflecting: engine).children.first(where: { $0.label == "engine" })?.value as? AVAudioEngine else {
            fatalError("Missing standalone graph")
        }
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        wait(0.5)
        precondition(engine.isRunning && graph.isRunning, engine.startupError ?? "Engine failed to start")
        let meter = Meter()
        graph.mainMixerNode.installTap(onBus: 0, bufferSize: 256, format: nil) { buffer, _ in meter.observe(buffer) }
        defer { graph.mainMixerNode.removeTap(onBus: 0) }

        func checkHeldNoteAcrossRestart() -> Float {
            _ = meter.takePeak()
            engine.playNote(60)
            wait(0.5)
            precondition(engine.gateOn && meter.takePeak() > 0.0001)
            let source = graph.attachedNodes.first { $0 is AVAudioSourceNode }
            graph.stop()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: graph)
            wait(0.6)
            precondition(engine.gateOn && graph.isRunning, "Output recovery must retain a held key")
            precondition(graph.attachedNodes.contains { $0 === source }, "Recovery replaced the source playing the held note")
            var peak: Float = 0
            let windowFrames = Int(graph.mainMixerNode.outputFormat(forBus: 0).sampleRate * 0.25)
            for _ in 0..<24 {
                _ = meter.takePeak()
                let firstFrame = meter.frames
                let deadline = Date().addingTimeInterval(2)
                // The OS can suspend hardware callbacks during a physical route switch.
                while meter.frames - firstFrame < windowFrames && Date() < deadline { wait(0.025) }
                precondition(meter.frames - firstFrame >= windowFrames, "The output device did not resume callbacks")
                peak = meter.takePeak()
                if peak <= 0.0001 {
                    fputs("Silent rendered audio; gate=\(engine.gateOn) running=\(graph.isRunning) received=\(meter.frames - firstFrame)\n", stderr)
                }
                precondition(peak > 0.0001 && peak.isFinite, "The held note stopped without a note-off")
            }
            // A real key-up while the device is stopped must still reach the DSP.
            graph.stop()
            engine.releaseNote(60)
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: graph)
            wait(0.6)
            _ = meter.takePeak()
            wait(0.25)
            precondition(!engine.gateOn && meter.takePeak() < 0.0001, "Released key sounded after recovery")
            return peak
        }
        let before = checkHeldNoteAcrossRestart()
        patch.oscALevel = 0
        patch.oscBLevel = 0
        patch.expression.sub = 0
        let frames = (0..<480).map { sinf(Float($0) * 2 * .pi / 120) }
        patch.sampleLoop = SampleLoop(audio: try SampleAudio(name: "Recovery test", rate: 48_000, frames: frames))
        engine.applyParameters(patch)
        let after = checkHeldNoteAcrossRestart()
        precondition(engine.sharedParams.snapshot().sampleLoop == patch.sampleLoop)
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: graph)
        engine.stop()
        wait(0.4)
        precondition(!engine.isRunning && !graph.isRunning, "Power-off must cancel pending device recovery")
        print("Device rate", graph.outputNode.inputFormat(forBus: 0).sampleRate, "oscillator peak", before, "sample-only peak after device restart", after)
    }
}
