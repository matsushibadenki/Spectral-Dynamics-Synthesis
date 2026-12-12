import AVFoundation
import AudioToolbox
import Foundation

private final class Probe {
    let unit: HostedSynthAudioUnit
    let buffer: AVAudioPCMBuffer
    let render: AUInternalRenderBlock
    var flags = AudioUnitRenderActionFlags()
    var time = AudioTimeStamp()

    init(_ patch: SynthParameters, rate: Double = 48_000) throws {
        let component = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice, componentSubType: 0x53445332,
            componentManufacturer: 0x53704479, componentFlags: 0, componentFlagsMask: 0
        )
        unit = try HostedSynthAudioUnit(componentDescription: component)
        unit.maximumFramesToRender = 256
        unit.parameterStorage.set { $0 = patch }
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        try unit.outputBusses[0].setFormat(format)
        try unit.allocateRenderResources()
        buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256)!
        render = unit.internalRenderBlock
        time.mFlags = .sampleTimeValid
    }

    deinit { unit.deallocateRenderResources() }

    func block(event: UnsafePointer<AURenderEvent>? = nil) -> [Float] {
        precondition(render(&flags, &time, 256, 0, buffer.mutableAudioBufferList, event, nil) == noErr)
        time.mSampleTime += 256
        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 256))
        precondition(samples.allSatisfy(\.isFinite))
        return samples
    }

    func note() -> [Float] {
        var on = AURenderEvent(MIDI: AUMIDIEvent(next: nil, eventSampleTime: Int64(time.mSampleTime) + 64, eventType: .MIDI,
            reserved: 0, length: 3, cable: 0, data: (0x90, 60, 127)))
        flags.insert(.unitRenderAction_OutputIsSilence)
        let first = withUnsafePointer(to: &on) { block(event: $0) }
        precondition(!flags.contains(.unitRenderAction_OutputIsSilence))
        precondition(first.prefix(64).allSatisfy { $0 == 0 })
        return (0..<40).flatMap { _ in block() }
    }
}

private func rms(_ signal: [Float]) -> Float {
    sqrtf(signal.reduce(0) { $0 + $1 * $1 } / Float(signal.count))
}

private func checkHostControls() throws {
    let probe = try Probe(SynthParameters())
    let tree = probe.unit.parameterTree!
    let expected = Array(0..<26) + Array(100..<122) + [200, 201] + Array(300..<313)
    precondition(tree.allParameters.map(\.address).sorted() == expected.map(UInt64.init))
    precondition(tree.parameter(withAddress: 200)?.identifier == "pitchWheel")
    precondition(tree.parameter(withAddress: 300)?.identifier == "sdsBlend")
    for parameter in tree.allParameters {
        // Go through the host's render-event path, including the pending-edit bitmask.
        let control = SynthAUControls.all[SynthAUControls.indexByAddress[parameter.address]!]
        parameter.value = parameter.minValue
        precondition(control.read(from: probe.unit.parameterStorage.snapshot()) == parameter.minValue)
        let target = parameter.maxValue
        var event = AURenderEvent(parameter: AUParameterEvent(next: nil, eventSampleTime: AUEventSampleTimeImmediate,
            eventType: .parameter, reserved: (0, 0, 0), rampDurationSampleFrames: 0,
            parameterAddress: parameter.address, value: target))
        _ = withUnsafePointer(to: &event) { probe.block(event: $0) }
        let rendered = control.read(from: probe.unit.parameterStorage.snapshot())
        precondition(rendered == target, "Scheduled \(parameter.identifier): expected \(target), got \(rendered)")
    }
}

private func checkEffectUpdates() throws {
    let effects = SharedEffects()
    let initial = effects.trySnapshot(after: nil)!
    precondition(effects.trySnapshot(after: initial.revision) == nil)
    var document = FXDocument.initial
    let pedal = EffectKind.pedal.rawValue
    document.nodes[pedal].settings.enabled = true
    document.nodes[pedal].settings.mode = 3
    effects.set(try document.configuration(), document: document)
    let edit = effects.trySnapshot(after: initial.revision)!
    precondition(edit.configuration.settings[pedal].mode == 3)
    effects.sendLoop(1)
    let command = effects.trySnapshot(after: edit.revision)!
    precondition(command.configuration.settings[pedal].loopAction == 1)
    effects.reportLoop(state: 1, seconds: 0.5)
    precondition(effects.trySnapshot(after: command.revision) == nil)
    effects.resetLoop()
    precondition(effects.trySnapshot(after: command.revision)?.configuration.settings[pedal].loopAction == 0)

    // A new render allocation must pick up the routing even if no UI edit follows.
    let probe = try Probe(SynthParameters())
    var muted = FXDocument.initial
    muted.edges = []
    probe.unit.effectStorage.set(try muted.configuration(), document: muted)
    _ = probe.note()
    probe.unit.deallocateRenderResources()
    try probe.unit.allocateRenderResources()
    let output = probe.note()
    precondition(output.allSatisfy { $0 == 0 })
}

private func checkViolinMorph(recordings: URL? = nil) throws {
    var violin = InstrumentPreset.violin.applying(to: SynthParameters())
    violin.spectral.blend = 1
    violin.oscBLevel = 0
    violin.expression.sub = 0
    let sweeps = [(200, "pitch-bend", false), (301, "timbre", false),
                  (305, "diffusion", false), (200, "band-edge", true)]
    let edgeNote = 112
    let edgeFundamental = 880 * pow(2.0, Double(edgeNote - 69) / 12)
    let internalLimit = 0.46 * 48_000 * 8
    let bendRatio = pow(2.0, 7.0 / 12)
    // Partial 15 and its upper sideband are below the internal limit at
    // center pitch and above it at full upward bend.
    precondition(edgeFundamental * (15 + sqrt(2.0)) < internalLimit)
    precondition(edgeFundamental * 15 * bendRatio > internalLimit)
    for (address, name, bandEdge) in sweeps {
        var patch = violin
        if bandEdge {
            patch.oscAFrequency = 36
            patch.spectral.timbre = 0.5
            patch.spectral.modulation = 0.85
            patch.cutoffNorm = 0.95
        }
        let probe = try Probe(patch)
        probe.unit.isRenderingOffline = true
        probe.unit.hostNoteOn(bandEdge ? edgeNote : 101, velocity: 0.9, parameters: patch)
        for _ in 0..<96 { _ = probe.block() }

        let parameter = probe.unit.parameterTree!.parameter(withAddress: UInt64(address))!
        let original = parameter.value
        var recording: [Float] = []
        var quietBlocks = 0
        var minimumRMS: Float = .infinity
        for block in 0..<384 {
            let phase = Double(block) / 384
            let target = phase < 0.5 ? parameter.minValue : parameter.maxValue
            let excursion = Float(pow(sin(2 * .pi * phase), 2))
            parameter.value = original + (target - original) * excursion
            let samples = probe.block()
            let level = rms(samples)
            minimumRMS = min(level, minimumRMS)
            if level <= 0.0001 { quietBlocks += 1 }
            if recordings != nil { recording.append(contentsOf: samples) }
        }
        if let recordings {
            print("\(name): minimum RMS \(minimumRMS), \(quietBlocks) quiet blocks")
            try writeRecording(recording, to: recordings.appendingPathComponent(name + ".wav"))
        } else {
            precondition(quietBlocks == 0, "Held violin fell silent while sweeping " + parameter.identifier)
        }
    }
}

private func writeRecording(_ samples: [Float], to url: URL, sharedGain: Float? = nil) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
    buffer.frameLength = buffer.frameCapacity
    // Use a conservative common RMS for the listening comparison.
    let gain = sharedGain ?? (0.04 / rms(samples))
    let output = buffer.floatChannelData![0]
    for index in samples.indices {
        let edge = min(index, samples.count - 1 - index)
        output[index] = samples[index] * gain * min(1, Float(edge) / 480)
    }
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
}

private func checkAttackNoise(recordings: URL? = nil) throws {
    var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SpectralOscillatorSettings())) as! [String: Any]
    legacy.removeValue(forKey: "attackNoise")
    let restored = try JSONDecoder().decode(SpectralOscillatorSettings.self,
        from: JSONSerialization.data(withJSONObject: legacy))
    precondition(restored.attackNoise == 0)

    var left = AttackNoise(voiceIndex: 0)
    var right = AttackNoise(voiceIndex: 1)
    let middle = AttackNoise.Coefficients(noteHz: 440, sampleRate: 48_000)
    let low = AttackNoise.Coefficients(noteHz: 110, sampleRate: 48_000)
    let high = AttackNoise.Coefficients(noteHz: 880, sampleRate: 48_000)
    precondition(low.poles.x < middle.poles.x * 0.2 && high.poles == middle.poles)
    left.trigger(middle)
    right.trigger(middle)
    var products = SIMD3<Double>.zero
    for _ in 0..<4_800 {
        let a = Double(left.sample(noiseGain: 1, amount: 1, velocity: 1))
        let b = Double(right.sample(noiseGain: 1, amount: 1, velocity: 1))
        products += SIMD3(a * b, a * a, b * b)
    }
    precondition(abs(products.x / sqrt(products.y * products.z)) < 0.15,
                 "Simultaneous voice transients must use independent noise")

    let instruments: [(InstrumentPreset, Int)] = [
        (.violin, 69), (.viola, 60), (.cello, 55), (.doubleBass, 45),
        (.piccolo, 72), (.flute, 69), (.oboe, 65), (.clarinet, 60), (.bassoon, 53)
    ]
    for (preset, note) in instruments {
        let enabled = preset.applying(to: SynthParameters())
        precondition(enabled.spectral.attackNoise > 0)
        var dryPatch = enabled
        dryPatch.spectral.attackNoise = 0
        func render(_ patch: SynthParameters, velocity: Float) throws -> [Float] {
            let probe = try Probe(patch)
            probe.unit.isRenderingOffline = true
            probe.unit.hostNoteOn(note, velocity: velocity, parameters: patch)
            return (0..<96).flatMap { _ in probe.block() }
        }
        var attackLevels: [Float] = []
        for (dynamic, velocity) in [("soft", Float(0.3)), ("loud", Float(0.9))] {
            let dry = try render(dryPatch, velocity: velocity)
            let wet = try render(enabled, velocity: velocity)
            let difference = zip(dry, wet).map { $1 - $0 }
            let attack = rms(Array(difference.prefix(4_800)))
            let sustain = rms(Array(difference.suffix(4_800)))
            if recordings != nil {
                print("\(preset.rawValue) \(dynamic): onset difference \(attack), sustain difference \(sustain)")
                fflush(stdout)
            }
            precondition(attack > (dynamic == "soft" ? 0.0000001 : 0.000001) && sustain < attack * 0.02,
                         "Unexpected onset or sustain for \(preset.rawValue), \(dynamic)")
            attackLevels.append(attack)
            if let recordings {
                let gain = 0.04 / rms(dry)
                for (suffix, signal) in [("off", dry), ("factory", wet)] {
                    let filename = "\(preset.rawValue)-\(dynamic)-\(suffix).wav"
                    try writeRecording(signal, to: recordings.appendingPathComponent(filename), sharedGain: gain)
                }
            }
        }
        precondition(attackLevels[1] > attackLevels[0])
    }
}

private func checkLowPassStages() {
    let rate: Float = 384_000
    func gain(_ hz: Float, slope: Float) -> Float {
        var filter = VoiceLowPassFilter(rev2: true)
        var fundamental = SIMD2<Double>.zero
        for frame in 0..<4_800 {
            let phase = 2 * Double.pi * Double(hz) * Double(frame) / Double(rate)
            let basis = SIMD2(sin(phase), cos(phase))
            let output = filter.process(Float(0.01 * basis.x), cutoff: 1_000,
                                        resonance: 0, sampleRate: rate, slope: slope)
            if frame >= 2_400 { fundamental += basis * Double(output) }
        }
        // Measure the driven frequency, excluding DC from the biased mixer.
        return Float(hypot(fundamental.x, fundamental.y) / 1_200)
    }
    for poles in 1...4 {
        let slope = Float(poles - 1) / 3
        let octaveDB = 20 * log10f(gain(16_000, slope: slope) / gain(8_000, slope: slope))
        precondition(abs(octaveDB + 6 * Float(poles)) < 0.7, "Unexpected slope for \(poles) poles: \(octaveDB) dB")
    }

    // Deliberately exercise much higher normalized cutoffs than the voice path.
    var filter = VoiceLowPassFilter(rev2: true)
    for frame in 0..<16_384 {
        let input: Float = frame.isMultiple(of: 11) ? 8 : -8
        let cutoff: Float = frame.isMultiple(of: 2) ? 40 : 19_200
        let output = filter.process(input, cutoff: cutoff, resonance: 1, sampleRate: 48_000)
        precondition(output.isFinite && abs(output) < 8, "Unstable resonant cutoff sweep")
    }
}

private func checkRev2AndPolyphony() {
    func bassRMS(rev2: Bool) -> Float {
        let rate: Float = 48_000
        var filter = VoiceLowPassFilter(rev2: rev2)
        var power: Float = 0
        for frame in 0..<9_600 {
            let input = sinf(2 * .pi * 20 * Float(frame) / rate) * 0.001
            let output = filter.process(input, cutoff: 1_000, resonance: 0.7, sampleRate: rate)
            if frame >= 4_800 { power += output * output }
        }
        return sqrtf(power / 4_800)
    }
    precondition((1.45...1.55).contains(bassRMS(rev2: true) / bassRMS(rev2: false)))

    var budget = PolyphonyBudget()
    precondition(budget.limit == 5)
    for _ in 0..<200 { budget.observe(elapsed: 0.002, cpu: 0.002, duration: 0.01, demanding: false) }
    precondition(budget.limit == 5)
    for _ in 0..<200 { budget.observe(elapsed: 0.002, cpu: 0.002, duration: 0.01, demanding: true) }
    precondition(budget.limit == 16)

    for _ in 0..<100 { budget.observe(elapsed: 0.018, cpu: 0.004, duration: 0.01, demanding: true) }
    precondition(budget.limit == 16, "Wall-only stalls with ample headroom must not steal voices")
    budget.observe(elapsed: 0.018, cpu: 0.010, duration: 0.01, demanding: true)
    precondition(budget.limit == 16, "An isolated overload must not steal a voice")
    for _ in 0..<3 { budget.observe(elapsed: 0.012, cpu: 0.007, duration: 0.01, demanding: true) }
    precondition(budget.limit == 15, "Repeated deadline pressure with limited headroom must still shed voices")
    for _ in 0..<100 { budget.observe(elapsed: 0.010, cpu: 0.010, duration: 0.01, demanding: true) }
    precondition(budget.limit == 5)
    for _ in 0..<400 { budget.observe(elapsed: 0.012, cpu: 0.002, duration: 0.01, demanding: true) }
    precondition(budget.limit == 5, "Late buffers must not grow polyphony")
    for _ in 0..<200 { budget.observe(elapsed: 0.002, cpu: 0.002, duration: 0.01, demanding: true) }
    precondition(budget.limit == 16)
}

private func checkOutputGainTransitions() throws {
    var patch = SynthParameters()
    patch.masterVolume = 1
    patch.referenceA440 = true
    let control = try Probe(patch)
    let automated = try Probe(patch)
    let reference = control.block()
    let address = Rev3.knobs.firstIndex { $0.id == "masterVolume" }!
    var mute = AURenderEvent(parameter: AUParameterEvent(next: nil, eventSampleTime: 128,
        eventType: .parameter, reserved: (0, 0, 0), rampDurationSampleFrames: 0,
        parameterAddress: UInt64(address), value: 0))
    let rendered = withUnsafePointer(to: &mute) { automated.block(event: $0) }
    precondition(reference.prefix(128).elementsEqual(rendered.prefix(128)))
    let firstGain = rendered[128] / reference[128]
    precondition(firstGain > 0.99 && firstGain < 1, "Master mute must start at the event without a gain step")
    let controlNext = control.block()
    let automatedNext = automated.block()
    precondition(abs(automatedNext[0] / controlNext[0] - expf(-129 / 192.0)) < 0.001,
                 "Master gain must continue smoothing across host buffers")
    for _ in 0..<12 { _ = automated.block() }
    precondition(automated.block().allSatisfy { $0 == 0 })

    var referenceOff = patch
    referenceOff.referenceA440 = false
    let tuner = try Probe(referenceOff)
    precondition(tuner.block().allSatisfy { $0 == 0 })
    tuner.unit.applyUIParameters(patch)
    let enabled = tuner.block()
    precondition(abs(enabled[0]) < abs(controlNext[0]) * 0.01)
    precondition(rms(enabled) > 0.001)
    tuner.unit.applyUIParameters(referenceOff)
    precondition(rms(tuner.block()) > 0.001)
    for _ in 0..<12 { _ = tuner.block() }
    precondition(tuner.block().allSatisfy { $0 == 0 })
}

private func checkMasterGainRamp() throws {
    var patch = SynthParameters()
    patch.masterVolume = 1
    patch.referenceA440 = true
    let control = try Probe(patch)
    let automated = try Probe(patch)
    let address = SynthAUControls.masterVolumeAddress
    precondition(automated.unit.parameterTree!.parameter(withAddress: address)!.flags.contains(.flag_CanRamp))

    // A relative offset must work even when the host sample clock is unavailable.
    automated.time.mFlags = []
    var ramp = AURenderEvent(parameter: AUParameterEvent(next: nil,
        eventSampleTime: AUEventSampleTimeImmediate + 128, eventType: .parameterRamp,
        reserved: (0, 0, 0), rampDurationSampleFrames: 300, parameterAddress: address, value: 0))
    let first = withUnsafePointer(to: &ramp) { automated.block(event: $0) }
    let second = automated.block()
    let reference = control.block() + control.block()
    for (frame, rendered) in (first + second).enumerated() {
        let progress = min(1, Float(max(0, frame - 128)) / 300)
        precondition(abs(rendered - reference[frame] * (1 - progress)) < 0.000001)
    }
    precondition(automated.unit.parameterStorage.snapshot().masterVolume == 0)

    let interrupted = try Probe(patch)
    _ = withUnsafePointer(to: &ramp) { interrupted.block(event: $0) }
    ramp.parameter.eventSampleTime = 256 + 32
    ramp.parameter.rampDurationSampleFrames = 64
    ramp.parameter.value = 1
    let output = withUnsafePointer(to: &ramp) { interrupted.block(event: $0) }
    let startGain: Float = 1 - 160.0 / 300
    for (frame, sample) in output.enumerated() {
        let gain = frame < 32 ? 1 - Float(128 + frame) / 300
            : startGain + (1 - startGain) * min(1, Float(frame - 32) / 64)
        precondition(abs(sample - reference[256 + frame] * gain) < 0.000001,
                     "Replacement ramp must continue from the current gain")
    }
}

private func checkUnavailableHostSampleTime() throws {
    let probe = try Probe(SynthParameters())
    var on = AURenderEvent(MIDI: AUMIDIEvent(next: nil, eventSampleTime: 500, eventType: .MIDI,
        reserved: 0, length: 3, cable: 0, data: (0x90, 69, 127)))
    for flags: AudioTimeStampFlags in [[], .sampleTimeValid] {
        probe.unit.reset()
        probe.time.mFlags = flags
        probe.time.mSampleTime = .nan
        let output = withUnsafePointer(to: &on) { probe.block(event: $0) }
        precondition(rms(output) > 0.000001, "A note with no valid sample clock should start in the current block")
    }
}

private func measureSustainedMorph() throws {
    let presets: [InstrumentPreset] = [.violin, .viola, .cello]
    let initial = presets[0].applying(to: SynthParameters())
    let probe = try Probe(initial)
    for note in [48, 55, 60, 64, 67] {
        var on = AURenderEvent(MIDI: AUMIDIEvent(next: nil, eventSampleTime: AUEventSampleTimeImmediate,
            eventType: .MIDI, reserved: 0, length: 3, cable: 0, data: (0x90, UInt8(note), 100)))
        _ = withUnsafePointer(to: &on) { probe.block(event: $0) }
    }
    for _ in 0..<128 { _ = probe.block() }

    let frames = 256
    let duration = Double(frames) / probe.buffer.format.sampleRate
    let blockCount = Int(ceil(30 / duration))
    var minimumRMS: Float = .infinity
    var quietBlocks = 0
    var wallMisses = 0
    var cpuMisses = 0
    var longestQuietRun = 0
    var quietRun = 0
    var activePreset = initial
    var maxVoiceLimit = probe.unit.voiceLimit
    var reductions = 0
    var previousLimit = probe.unit.voiceLimit

    for block in 0..<blockCount {
        let seconds = Double(block) * duration
        if block == 0 || Int(seconds / 10) != Int((seconds - duration) / 10) {
            var next = presets[min(2, Int(seconds / 10))].applying(to: activePreset)
            // The analog violin remains playable, but the stress test routes
            // its oscillator through SDS so every XY sweep exercises the DSP.
            next.spectral.blend = 1
            probe.unit.applyUIParameters(next)
            activePreset = next
        }
        // The UI updates the two axes together, roughly 47 times a second.
        if block.isMultiple(of: 4) {
            var moved = activePreset
            moved.spectral.timbre = Float(0.5 + 0.5 * sin(2 * .pi * seconds * 0.63))
            moved.spectral.diffusion = Float(0.5 + 0.5 * sin(2 * .pi * seconds * 0.91))
            probe.unit.applyUIParameters(moved)
        }
        let start = ProcessInfo.processInfo.systemUptime
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let status = probe.render(&probe.flags, &probe.time, UInt32(frames), 0,
                                  probe.buffer.mutableAudioBufferList, nil, nil)
        let cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) * 1e-9
        let wall = ProcessInfo.processInfo.systemUptime - start
        precondition(status == noErr)
        probe.time.mSampleTime += Double(frames)
        if wall > duration { wallMisses += 1 }
        if cpu > duration { cpuMisses += 1 }
        let limit = probe.unit.voiceLimit
        maxVoiceLimit = max(maxVoiceLimit, limit)
        if limit < previousLimit { reductions += 1 }
        previousLimit = limit

        let output = probe.buffer.floatChannelData!
        var power: Float = 0
        for frame in 0..<frames {
            let left = output[0][frame], right = output[1][frame]
            precondition(left.isFinite && right.isFinite)
            power += left * left + right * right
        }
        let level = sqrtf(power / Float(frames * 2))
        minimumRMS = min(minimumRMS, level)
        if level <= 0.0001 {
            quietBlocks += 1
            quietRun += 1
            longestQuietRun = max(longestQuietRun, quietRun)
        } else {
            quietRun = 0
        }
    }
    print("Held chord: \(blockCount) blocks, minimum RMS \(minimumRMS), quiet \(quietBlocks), longest quiet run \(longestQuietRun), wall misses \(wallMisses), thread CPU misses \(cpuMisses), maximum voice limit \(maxVoiceLimit), reductions \(reductions)")
    precondition(quietBlocks == 0)
}

// Timing is diagnostic: host scheduling varies. Signal validity is a regression check.
private func measureSampleChord() throws {
    func threadTime() -> Double {
        var now = timespec()
        precondition(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now) == 0)
        return Double(now.tv_sec) + Double(now.tv_nsec) * 1e-9
    }
    let pcm = (0..<8192).map { Float(sin(Double($0) * 2 * .pi / 13)) }
    let audio = try SampleAudio(name: "Loop", rate: 48_000, frames: pcm)
    for withSpectral in [false, true] {
        var patch = SynthParameters()
        patch.sampleLoop = SampleLoop(audio: audio, root: 60)
        patch.spectral.blend = withSpectral ? 1 : 0
        patch.oscALevel = withSpectral ? 0.7 : 0
        patch.oscBLevel = 0
        patch.noiseLevel = 0
        patch.expression.sub = 0
        patch.masterVolume = 0.5
        patch.oscSync = true
        patch.oscAPulse = true
        patch.oscAPulseWidth = 0.05
        let probe = try Probe(patch)
        for note in [60, 67, 72, 79, 84] {
            probe.unit.hostNoteOn(note, velocity: 0.8, parameters: patch)
        }

        let frames: AUAudioFrameCount = 64
        let budget = Double(frames) / probe.buffer.format.sampleRate
        var times: [Double] = []
        var cpuTimes: [Double] = []
        var wallOnlyMisses = 0
        for block in 0..<850 {
            let start = ProcessInfo.processInfo.systemUptime
            let cpuStart = threadTime()
            let status = probe.render(&probe.flags, &probe.time, frames, 0, probe.buffer.mutableAudioBufferList, nil, nil)
            let cpu = threadTime() - cpuStart
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            precondition(status == noErr)
            probe.time.mSampleTime += Double(frames)
            if block < 100 { continue }
            let samples = UnsafeBufferPointer(start: probe.buffer.floatChannelData![0], count: Int(frames))
            precondition(samples.allSatisfy(\.isFinite) && samples.contains { abs($0) > 1e-7 })
            times.append(elapsed)
            cpuTimes.append(cpu)
            if elapsed > budget && cpu <= budget { wallOnlyMisses += 1 }
        }
        let median = times.sorted()[times.count / 2]
        let misses = times.filter { $0 > budget }.count
        let cpuMedian = cpuTimes.sorted()[cpuTimes.count / 2]
        let cpuMisses = cpuTimes.filter { $0 > budget }.count
        let label = withSpectral ? "SDS + sample" : "Sample"
        print("\(label), 48 kHz / 64 frames: median \(Int(median * 1e6)) µs, \(misses)/\(times.count) wall misses; CPU median \(Int(cpuMedian * 1e6)) µs, \(cpuMisses) CPU misses, \(wallOnlyMisses) wall-only misses")
    }
}

@main struct SpectralIntegration {
    static func main() throws {
        if CommandLine.arguments.contains("--sustained-morph") {
            try measureSustainedMorph()
            return
        }
        if CommandLine.arguments.contains("--sample-cost") {
            try measureSampleChord()
            return
        }
        if let option = CommandLine.arguments.firstIndex(of: "--violin-sweeps"),
           CommandLine.arguments.indices.contains(option + 1) {
            let directory = URL(fileURLWithPath: CommandLine.arguments[option + 1], isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try checkViolinMorph(recordings: directory)
            return
        }
        if let option = CommandLine.arguments.firstIndex(of: "--orchestra-attacks"),
           CommandLine.arguments.indices.contains(option + 1) {
            let directory = URL(fileURLWithPath: CommandLine.arguments[option + 1], isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try checkAttackNoise(recordings: directory)
            return
        }
        checkLowPassStages()
        checkRev2AndPolyphony()
        try checkHostControls()
        try checkOutputGainTransitions()
        try checkMasterGainRamp()
        try checkUnavailableHostSampleTime()
        try checkViolinMorph()
        try checkAttackNoise()
        try checkEffectUpdates()
        let legacyExpression = Data(#"{"enabled":false,"sub":0.65,"motion":0.1,"pan":0.42,"ladder":0.3}"#.utf8)
        let expression = try JSONDecoder().decode(ExpressionParameters.self, from: legacyExpression)
        precondition(expression.amounts == SIMD3<Float>(0.65, 0.1, 0.42))
        precondition(expression.colorAmounts.x == 0.3)
        precondition(SynthParameters().expression.amounts == SIMD3<Float>(0.25, 0.2, 0.3))
        var expressionPatch = SynthParameters()
        expressionPatch.oscALevel = 0
        expressionPatch.oscBLevel = 0
        expressionPatch.noiseLevel = 0
        let subOutput = try Probe(expressionPatch).note()
        precondition(rms(subOutput) > 0.0001, "The standard sub must render without switching modes")
        expressionPatch.expression.sub = 0
        let quietOutput = try Probe(expressionPatch).note()
        precondition(rms(quietOutput) < rms(subOutput) * 0.05)

        let frames = (0..<960).map { sinf(Float($0) * 0.04) * 0.5 }
        let audio = try SampleAudio(name: "Test tone", rate: 48_000, frames: frames)
        expressionPatch.sampleLoop = SampleLoop(audio: audio, start: 0.125, end: 0.875, reversed: true)
        let sampleProbe = try Probe(expressionPatch)
        let recalled = try Probe(SynthParameters())
        recalled.unit.fullStateForDocument = sampleProbe.unit.fullStateForDocument
        precondition(recalled.unit.parameterStorage.snapshot().sampleLoop == expressionPatch.sampleLoop)
        precondition(rms(recalled.note()) > max(0.001, rms(quietOutput) * 4))
        print("Sample-only playback and AUv3 document recall passed")

        print("AU: all 63 automation addresses, FX updates, and routing after reallocation passed")

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var programs = Set<Data>()
        for preset in InstrumentPreset.allCases {
            let patch = preset.applying(to: SynthParameters())
            programs.insert(try encoder.encode(patch))
            let output = try Probe(patch).note()
            precondition(rms(output) > 0.0001, "\(preset.rawValue) produced no measurable signal")
        }
        precondition(programs.count == InstrumentPreset.allCases.count)
        print("Presets: all \(programs.count) instrument programs produced distinct settings and audible-level output")

        let livePreset = try Probe(SynthParameters())
        _ = livePreset.note()
        for preset in [InstrumentPreset.violin, .cello, .viola] {
            let next = preset.applying(to: livePreset.unit.parameterStorage.snapshot())
            livePreset.unit.applyUIParameters(next)
            let held = (0..<64).flatMap { _ in livePreset.block() }
            precondition(rms(Array(held.suffix(4096))) > 0.0001, "\(preset) silenced an already held note")
        }

        var patch = SynthParameters()
        // Isolate OSC A for these tests. The standard sub otherwise feeds the VCA.
        patch.expression.sub = 0
        patch.expression.motion = 0
        patch.expression.pan = 0
        patch.oscBLevel = 0
        patch.oscALevel = 0.8
        patch.envBAttack = 0.001
        patch.envBSustain = 1
        patch.filterEnvAmount = 0
        patch.resonance = 0
        patch.cutoffNorm = 0.85
        patch.oscASaw = false
        patch.oscAPulse = false
        let spectral = try Probe(patch)
        let dry = spectral.note()
        let monitored = spectral.unit.outputScope.snapshot()
        precondition(monitored?.sampleRate == 48_000)
        precondition(monitored?.samples.last?.x == dry.last)
        precondition(monitored?.samples.contains { abs($0.x) > 0.002 } == true)
        precondition(rms(dry) > 0.002, "Pure SDS must reach the AU output with analog waves off")

        patch.cutoffNorm = 0.13
        let lowpass = try Probe(patch).note()
        precondition(rms(lowpass) < rms(dry) * 0.8, "SDS must feed the shared filter")

        patch.cutoffNorm = 0.85
        patch.envBAttack = 3
        let slow = try Probe(patch).note()
        precondition(rms(Array(slow.prefix(2048))) < rms(Array(dry.prefix(2048))) * 0.65,
                     "The shared VCA envelope must control SDS")

        // Programs saved before the new controls retain their neutral values.
        let defaults = SpectralOscillatorSettings()
        var legacy = try JSONSerialization.jsonObject(with: encoder.encode(defaults)) as! [String: Any]
        for key in ["formant", "center", "contour"] { legacy.removeValue(forKey: key) }
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let decoded = try JSONDecoder().decode(SpectralOscillatorSettings.self, from: legacyData)
        precondition(decoded == defaults)

        patch.envBAttack = 0.001
        patch.spectral.formant = 1
        patch.spectral.center = 0.35
        let formant = try Probe(patch).note()
        precondition(rms(zip(formant, dry).map { $0.0 - $0.1 }) > 0.001)
        patch.spectral.center = 0.75
        let shifted = try Probe(patch).note()
        precondition(rms(zip(shifted, formant).map { $0.0 - $0.1 }) > 0.001)
        patch.spectral.contour = 1
        let bloom = try Probe(patch).note()
        precondition(rms(zip(bloom, shifted).map { $0.0 - $0.1 }) > 0.001)

        let parameter = spectral.unit.parameterTree!.parameter(withAddress: 301)!
        parameter.value = 0.75
        spectral.unit.parameterTree!.parameter(withAddress: 309)!.value = 0.8
        spectral.unit.parameterTree!.parameter(withAddress: 310)!.value = 0.4
        spectral.unit.parameterTree!.parameter(withAddress: 311)!.value = 0.9
        let restored = try Probe(patch)
        restored.unit.fullState = spectral.unit.fullState
        let state = restored.unit.parameterStorage.snapshot().spectral
        precondition(state.timbre == 0.75 && state.formant == 0.8 && state.center == 0.4 && state.contour == 0.9)
        precondition(Rev3Program(spectral.unit.parameterStorage.snapshot())
            .applying(to: patch)?.spectral.timbre == 0.75)

        patch.spectral.blend = 0
        let bypassed = try Probe(patch).note()
        precondition(rms(bypassed) < rms(dry) * 0.05, "Zero SDS blend must bypass the oscillator")
        patch.spectral.blend = 1
        patch.spectral.timbre = 1
        patch.envBAttack = 0.001
        patch.oscSync = true
        patch.polyModOscB = 0.24
        patch.polyModToFreqA = true
        let polyphonic = try Probe(patch)
        polyphonic.unit.isRenderingOffline = true
        for note in 48..<64 {
            polyphonic.unit.hostNoteOn(note, velocity: 0.9, parameters: patch)
        }
        precondition(polyphonic.unit.voiceLimit == 16)
        let start = ProcessInfo.processInfo.systemUptime
        var peak: Float = 0
        for _ in 0..<96 {
            peak = max(peak, polyphonic.block().map(abs).max() ?? 0)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        precondition(peak > 0.001 && peak <= 1)
        print("SDS AU: scheduled MIDI, oscillator blend, shared filter and VCA, automation and state passed")
        print("SDS AU: 16 offline voices with sync and Poly-Mod rendered 512 ms of audio in \(Int(elapsed * 1000)) ms")
    }
}
