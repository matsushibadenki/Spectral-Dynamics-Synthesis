import AVFoundation
import AudioToolbox
import Foundation
import simd

final class SharedSynthParameters {
    private var raw = SynthParameters()
    private let lock = NSLock()

    func set(_ edit: (inout SynthParameters) -> Void) {
        lock.lock()
        edit(&raw)
        lock.unlock()
    }

    func snapshot() -> SynthParameters {
        lock.lock()
        defer { lock.unlock() }
        return raw
    }

    @discardableResult func trySet(_ edit: (inout SynthParameters) -> Void) -> Bool {
        guard lock.try() else { return false };defer { lock.unlock() }
        edit(&raw);return true
    }

    func trySnapshot() -> SynthParameters? {
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return raw
    }
}

private struct HeldMIDIKeys {
    private var lower: UInt64 = 0
    private var upper: UInt64 = 0
    func contains(_ note: Int) -> Bool {
        let bit = UInt64(1) << (note & 63)
        return (note < 64 ? lower : upper) & bit != 0
    }
    mutating func insert(_ note: Int) {
        if note < 64 { lower |= UInt64(1) << note }
        else { upper |= UInt64(1) << (note-64) }
    }
    mutating func remove(_ note: Int) {
        if note < 64 { lower &= ~(UInt64(1) << note) }
        else { upper &= ~(UInt64(1) << (note-64)) }
    }
    mutating func removeAll() { lower = 0; upper = 0 }
    func min() -> Int? {
        if lower != 0 { return lower.trailingZeroBitCount }
        if upper != 0 { return upper.trailingZeroBitCount+64 }
        return nil
    }
}

private struct PendingNoteEvent {
    var note = 0
    var on = false
    var velocity: Float = 1
}

// Component values below are restrained behavioral approximations, not measured
// tolerances of a particular instrument. No additional patch controls are introduced.
private struct AnalogWander {
    private var random: UInt32
    private var start: Float = 0
    private var end: Float = 0
    private var position: Double = 0
    private var duration: Double = 1
    let minimumDuration: Double
    let durationRange: Double
    private(set) var value: Float = 0

    init(seed: UInt32, minimum: Double, range: Double) {
        random = seed; minimumDuration = minimum; durationRange = range
        start = next(); end = next()
        duration = minimum + Double((next()+1)*0.5)*range
        value = start
    }
    private mutating func next() -> Float {
        random = 1664525 &* random &+ 1013904223
        return Float(random >> 8) / 8388607.5 - 1
    }
    mutating func advance(seconds: Double) -> Float {
        position += seconds
        while position >= duration {
            position -= duration; start = end; end = next()
            duration = minimumDuration + Double((next()+1)*0.5)*durationRange
        }
        let t = Float(position/duration)
        // Quintic interpolation has zero slope and curvature at segment boundaries.
        let blend = t*t*t*(t*(t*6-15)+10)
        value = start + (end-start)*blend
        return value
    }
}

private struct VoiceCard {
    let pitchBias: Float, scaleError: Float
    let filterOctaves: Float, resonanceGain: Float, amplifierGain: Float
    let pulseA: Float, pulseB: Float
    let filterTimes: SIMD3<Float>, amplifierTimes: SIMD3<Float>
    let filterSustain: Float, amplifierSustain: Float
    var fastA: AnalogWander, slowA: AnalogWander
    var fastB: AnalogWander, slowB: AnalogWander
    var thermal: AnalogWander
    private(set) var rawPitch: Float = 0
    private(set) var cents: Float = 0
    private(set) var filterDrift: Float = 0
    private(set) var thermalOffset: Float = 0
    private var tuneCorrection: Float = 0
    private var targetTune: Float = 0

    init(index: Int) {
        var seed = UInt32(index+1) &* 0x9E3779B9
        func next() -> Float {
            seed = 1664525 &* seed &+ 1013904223
            return Float(seed >> 8) / 8388607.5 - 1
        }
        // Consume the same random draws so filter/envelope/VCA identities stay fixed.
        pitchBias = (next()+next())*0.05
        scaleError = (next()+next())*0.0125
        filterOctaves = next()*0.035; resonanceGain = 1+next()*0.012
        amplifierGain = 1+next()*0.014
        pulseA = next()*AnalogOscillatorShape.pulseTrim; pulseB = next()*AnalogOscillatorShape.pulseTrim
        filterTimes = SIMD3(1+next()*0.045,1+next()*0.045,1+next()*0.045)
        amplifierTimes = SIMD3(1+next()*0.045,1+next()*0.045,1+next()*0.045)
        filterSustain = next()*0.008; amplifierSustain = next()*0.008
        fastA = AnalogWander(seed:seed &+ 11,minimum:3,range:4)
        slowA = AnalogWander(seed:seed &+ 29,minimum:7,range:12)
        fastB = AnalogWander(seed:seed &+ 67,minimum:3.5,range:4)
        slowB = AnalogWander(seed:seed &+ 101,minimum:8,range:13)
        thermal = AnalogWander(seed:seed &+ 151,minimum:11,range:19)
        advance(seconds:0,tuneCoefficient:0)
    }
    mutating func advance(seconds: Double, tuneCoefficient: Float) {
        let heat = thermal.advance(seconds:seconds)
        // Couple incidental A/B tuning within a card. Even a tiny independent
        // frequency error integrates into deep beating on long equal-level notes.
        // Preserve per-card motion and free-running phases; explicit Fine and
        // modulation still change the oscillator frequencies independently.
        let fast = (fastA.advance(seconds:seconds)+fastB.advance(seconds:seconds))*0.02
        let slow = (slowA.advance(seconds:seconds)+slowB.advance(seconds:seconds))*0.04
        rawPitch = pitchBias + fast + slow + heat*0.45
        tuneCorrection += (targetTune-tuneCorrection)*tuneCoefficient
        cents = rawPitch-tuneCorrection
        filterDrift = heat*0.006
        thermalOffset = heat
    }
    mutating func tune() {
        // Capture current temperature bias; do not restart the random trajectories
        // or oscillator phases. Slewing the correction avoids an instantaneous jump.
        targetTune = rawPitch
    }
}

// Behavioral attack curvature; normalize the RC rate so the knob still measures
// time to the comparator threshold, not the unreachable charging target.
private enum EnvelopeShape {
    static let attackTarget: Double = 1.26
    static let attackRate = Float(log(attackTarget / (attackTarget - 1)))
    static let rev2FilterAttackTarget: Double = 4
    static let rev2FilterAttackRate = Float(log(4.0 / 3.0))
}

private struct EnvelopeCoefficients {
    var attack: Float, decay: Float, release: Float, sustain: Float, sustainSlew: Float
    var attackTarget: Double
    init(attack: Float, decay: Float, sustain: Float, release: Float, sr: Float, rev2Filter: Bool = false) {
        attackTarget = rev2Filter ? EnvelopeShape.rev2FilterAttackTarget : EnvelopeShape.attackTarget
        let attackRate = rev2Filter ? EnvelopeShape.rev2FilterAttackRate : EnvelopeShape.attackRate
        self.attack = -expm1f(-attackRate / max(1,attack*sr))
        self.decay = -expm1f(-4.60517 / max(1,decay*sr))
        self.release = -expm1f(-9.21034 / max(1,release*sr))
        self.sustain = min(1,max(0,sustain))
        sustainSlew = -expm1f(-1/(0.005*sr))
    }
    // Control-voltage edits slew at host rate. Envelope integration itself
    // remains at the oversampled rate and retains its existing time mapping.
    mutating func approach(_ target: Self,coefficient: Float) {
        attack += (target.attack-attack)*coefficient
        decay += (target.decay-decay)*coefficient
        release += (target.release-release)*coefficient
        sustain += (target.sustain-sustain)*coefficient
        sustainSlew=target.sustainSlew
    }
}

private struct AnalogEnvelope {
    enum Stage { case attack, decay, sustain, release }
    var stage: Stage = .release
    // Long time constants at 352.8/384 kHz lose timing accuracy when the
    // capacitor is accumulated in Float. Only the DSP output is converted.
    private var voltage: Double = 0
    var level: Float { Float(voltage) }
    mutating func trigger() { stage = .attack } // Charge from the current capacitor level.
    mutating func advance(gate: Bool, attack: Float, decay: Float, sustain: Float, release: Float, sr: Float) {
        advance(gate:gate,coefficients:EnvelopeCoefficients(attack:attack,decay:decay,sustain:sustain,release:release,sr:sr))
    }
    mutating func advance(gate: Bool, coefficients c: EnvelopeCoefficients) {
        if !gate { stage = .release }
        switch stage {
        case .attack:
            voltage += (c.attackTarget-voltage)*Double(c.attack)
            if voltage >= 1 { voltage = 1; stage = .decay }
        case .decay:
            voltage += (Double(c.sustain)-voltage)*Double(c.decay)
            if abs(voltage-Double(c.sustain)) < 0.0001 { voltage = Double(c.sustain); stage = .sustain }
        case .sustain: voltage += (Double(c.sustain)-voltage)*Double(c.sustainSlew)
        case .release:
            voltage -= voltage*Double(c.release)
            if voltage < 0.00001 { voltage = 0 }
        }
    }
}

// Interpolate adjacent taps while keeping resonance feedback on the fourth pole.
@inline(__always) private func lowPassTap(_ taps: SIMD4<Float>, slope: Float) -> Float {
    if slope >= 1 { return taps.w }
    let position = ExpressionParameters.unit(slope) * 3
    let lower = min(2, Int(position))
    let fraction = position - Float(lower)
    return taps[lower] + (taps[lower + 1] - taps[lower]) * fraction
}

// Four trapezoidal one-pole stages with a bounded nonlinear feedback loop.
// An original ladder-inspired color; no measured hardware matching is implied.
struct LadderColorFilter {
    private var state = SIMD4<Float>.zero
    private var previous: Float = 0
    mutating func process(_ input: Float,cutoff: Float,resonance: Float,drive: Float,
                          feedback: Float,slope: Float,sampleRate: Float, sharedTangent: Float? = nil) -> Float {
        let g = sharedTangent ?? tanf(.pi*min(sampleRate*0.2,max(5,cutoff))/sampleRate)
        let G=g/(1+g), G2=G*G, G3=G2*G, G4=G2*G2
        let memory=(G3*state.x+G2*state.y+G*state.z+state.w)/(1+g)
        let k=ExpressionParameters.unit(resonance)*3.8
        let gain=1+ExpressionParameters.unit(drive)*5
        let source=tanhf((input+previous*ExpressionParameters.unit(feedback)*0.7)*gain)*0.65
        var u=(source-k*memory)/(1+k*G4)
        for _ in 0..<3 {
            let t=tanhf(source-k*(G4*u+memory))
            let next=u-(u-t)/(1+k*G4*(1-t*t))
            if next == u { break }
            u=next
        }
        var taps=SIMD4<Float>.zero
        for i in 0..<4 {
            let delta=(u-state[i])*G
            u=state[i]+delta
            state[i]=u+delta
            taps[i]=u
        }
        previous=tanhf(taps.w)
        return tanhf(lowPassTap(taps, slope: slope) * (1 + ExpressionParameters.unit(drive) * 2))
    }
}

// Behavioral gain staging, kept separate so input overload and VCA envelope
// level do not share one generic waveshaper. Constants await hardware calibration.
enum AnalogSignalPath {
    // A small differential-pair bias gives unequal positive/negative headroom.
    // Remove its idle current and normalize its incremental gain at zero input.
    private static let mixerBias: Float = -0.03
    private static let mixerIdle = tanhf(mixerBias)
    private static let mixerGain = 0.65/(0.48*(1-mixerIdle*mixerIdle))
    @inline(__always) static func mixer(_ input: Float) -> Float {
        (tanhf(input*0.48+mixerBias)-mixerIdle)*mixerGain
    }
    @inline(__always) static func amplifier(_ input: Float,envelope: Float,gain: Float) -> Float {
        // The envelope controls current before output-stage saturation. Quiet
        // attacks/releases therefore retain more headroom than a full-level tone.
        if envelope == 0 { return 0 }
        let current=input*envelope*gain
        return tanhf(current*0.35)/0.35
    }
}

struct VoiceLowPassFilter {
    private var state = SIMD4<Float>.zero
    private let currentCurvature: SIMD4<Float>
    private let resonanceCompensation: Float

    init(rev2: Bool = false) {
        // Behavioral SSM-style voicing. Stronger limiting in the summing
        // stage, with more headroom in the downstream integrators.
        currentCurvature = rev2 ? SIMD4(3.24, 0.81, 0.81, 0.81) : SIMD4(repeating: 1.96)
        resonanceCompensation = rev2 ? 0.16 : 0
    }

    mutating func process(_ input: Float, cutoff: Float, resonance: Float, sampleRate: Float, slope: Float = 1, sharedTangent: Float? = nil) -> Float {
        let g = sharedTangent ?? tanf(.pi*min(sampleRate*0.4,max(5,cutoff))/sampleRate)
        let k = min(4.5,max(0,resonance)*4.4)
        let drive = AnalogSignalPath.mixer(input) * (1 + resonanceCompensation * k)
        // Trapezoidal integration of four OTA/capacitor stages:
        // y[i] = state[i] + g * current(input[i] - y[i]).
        // Differential-pair saturation is modeled independently for each stage.
        // This is a behavioral approximation of the Rev.2 filter.
        // Solve all poles and resonance together; no frozen per-pole gain or
        // generic clipper around a linear cascade is required.
        let G = g/(1+g), G2=G*G
        let memory=state*(1-G)
        let feedback=((memory.x*G+memory.y)*G+memory.z)*G+memory.w
        let u=(drive-k*feedback)/(1+k*G2*G2)
        var y=SIMD4<Float>.zero
        y.x=u*G+memory.x
        y.y=y.x*G+memory.y
        y.z=y.y*G+memory.z
        y.w=y.z*G+memory.w
        let iterations = g > 0.5 ? 4 : 3
        for _ in 0..<iterations {
            let delta = correction(at: y, drive: drive, feedback: k, coefficient: g)
            y += delta
            if Self.maximumMagnitude(delta) < 0.00002 {
                state = 2 * y - state
                return lowPassTap(y, slope: slope)
            }
        }

        // Large signal steps at high cutoff can overshoot Newton's local
        // region. Continue only with steps that reduce the circuit residual.
        var error = residualMagnitude(at: y, drive: drive, feedback: k, coefficient: g)
        for _ in 0..<8 where error > 0.00002 {
            var delta = correction(at: y, drive: drive, feedback: k, coefficient: g)
            var next = y + delta
            var nextError = residualMagnitude(at: next, drive: drive, feedback: k, coefficient: g)
            for _ in 0..<8 where nextError >= error {
                delta *= 0.5
                next = y + delta
                nextError = residualMagnitude(at: next, drive: drive, feedback: k, coefficient: g)
            }
            guard nextError < error else { break }
            y = next
            error = nextError
        }
        state = 2 * y - state
        return lowPassTap(y, slope: slope)
    }

    @inline(__always) private func correction(at y: SIMD4<Float>, drive: Float,
                                               feedback k: Float, coefficient g: Float) -> SIMD4<Float> {
        let voltage = SIMD4(drive - k * y.w, y.x, y.y, y.z) - y
        let inverse = 1 / (1 + currentCurvature * voltage * voltage).squareRoot()
        let residual = y - state - g * voltage * inverse
        let slope = g * inverse * inverse * inverse
        let inverseDenominator = 1 / (1 + slope)
        let B = slope * inverseDenominator
        let C = -residual * inverseDenominator
        // Eliminate the lower-bidiagonal Jacobian plus its feedback corner.
        let tail = (C.y * B.z + C.z) * B.w + C.w
        let first = (C.x - k * B.x * tail) / (1 + k * B.x * B.y * B.z * B.w)
        let second = B.y * first + C.y
        let third = B.z * second + C.z
        return SIMD4(first, second, third, B.w * third + C.w)
    }

    private func residualMagnitude(at y: SIMD4<Float>, drive: Float,
                                   feedback k: Float, coefficient g: Float) -> Float {
        let voltage = SIMD4(drive - k * y.w, y.x, y.y, y.z) - y
        let inverse = 1 / (1 + currentCurvature * voltage * voltage).squareRoot()
        return Self.maximumMagnitude(y - state - g * voltage * inverse)
    }

    @inline(__always) private static func maximumMagnitude(_ value: SIMD4<Float>) -> Float {
        max(max(abs(value.x), abs(value.y)), max(abs(value.z), abs(value.w)))
    }
}

// Entire oscillator/modulation/filter/VCA path runs oversampled. A windowed-sinc
// FIR removes ultrasonic energy BEFORE returning to the host's sample rate.
private struct VoiceDecimator {
    let factor: Int
    private let coefficients: [Float]
    private var history: [Float]
    private var cursor = 0
    init(factor: Int) {
        self.factor = factor
        let count = factor == 1 ? 1 : factor*64+1
        let center = (count-1)/2
        let cutoff = 0.45/Double(factor)
        var taps = [Float](repeating:0,count:count)
        for i in 0..<count {
            let x = Double(i-center)
            let sinc = x == 0 ? 2*cutoff : sin(2*Double.pi*cutoff*x)/(Double.pi*x)
            let angle = 2*Double.pi*Double(i)/Double(max(1,count-1))
            let window = 0.42-0.5*cos(angle)+0.08*cos(2*angle)
            taps[i] = Float(sinc*window)
        }
        if factor == 1 { taps[0] = 1 }
        let sum = taps.reduce(0,+)
        coefficients = taps.map { $0/sum }
        history = [Float](repeating:0,count:count*2)
    }
    mutating func reset() {
        for i in history.indices { history[i]=0 };cursor=0
    }
    mutating func push(_ input: Float) {
        history[cursor] = input; history[cursor+coefficients.count] = input
        cursor += 1
        if cursor == coefficients.count { cursor = 0 }
    }
    func output() -> Float {
        let count = coefficients.count, half = count/2
        var result = coefficients[half]*history[cursor+half]
        for i in 0..<half {
            result += coefficients[i]*(history[cursor+i]+history[cursor+count-1-i])
        }
        return result
    }
}

private struct PitchGlide {
    // A Double capacitor voltage prevents slow glides from stalling at Float
    // precision when evaluated at 192 kHz (especially in the upper octaves).
    private var voltage: Double = log2(261.63)
    private var lastTarget: Float = 0
    private var destination: Double = 0
    mutating func reset(_ hz: Float) { voltage = log2(Double(hz)) }
    mutating func advance(target: Float, coefficient: Double, enabled: Bool) -> Float {
        if target != lastTarget { lastTarget = target; destination = log2(Double(target)) }
        guard enabled else { voltage = destination; return target }
        voltage += (destination-voltage)*coefficient
        return Float(exp2(voltage))
    }
}

/// A moving pulse edge traverses phase at oscillatorStep - widthStep.
/// Using oscillator frequency alone under-corrects fast/reversing PWM edges.
enum PWMPulse {
    @inline(__always) static func blep(_ phase: Float,_ step: Float) -> Float {
        guard step>0 else { return 0 }
        if phase<step { let t=phase/step; return 2*t-t*t-1 }
        if phase>1-step { let t=(phase-1)/step; return t*t+2*t+1 }
        return 0
    }
    @inline(__always) static func heldCorrection(phase: Double,step: Float,baselineStep: Float,width: Float,widthStep: Float,
                               mix: Float,history: inout SyncEdgeOscillator,originalPulse: Float? = nil) -> Float {
        let end=phase/(2 * Double.pi)
        var start=end-Double(step); start -= floor(start)
        let held=history.sample(start:start,step:Double(step),resetFraction:nil,width:width,
                                saw:false,pulse:true,widthStep:widthStep,widthJump:true)
        let original=originalPulse ?? sample(phase:Float(phase)/(2 * .pi),width:width,step:baselineStep,widthStep:widthStep)
        return (held-original)*mix
    }
    @inline(__always) static func sample(phase: Float,width: Float,step: Float,widthStep: Float) -> Float {
        let pw=min(0.99,max(0.01,width))
        let shifted=(phase-pw+1).truncatingRemainder(dividingBy:1)
        let relativeStep=min(0.5,abs(step-widthStep))
        return (phase<pw ? 1:-1)+blep(phase,step)-blep(shifted,relativeStep)
    }
}

/// Two-sample polynomial BLEP at the actual fractional wrap/reset time.
/// Both ordinary waveform edges and partial-cycle hard-sync edges are corrected.
struct SyncEdgeOscillator {
    private var previous: Float=0
    // Specialized held-pulse path, optionally summed with saw, without a reset.
    // Edge order/arithmetic match the general solver without unused reset logic.
    @inline(__always) private mutating func heldWaveform(start: Double,step: Double,width: Float,widthStep: Float,saw: Bool) -> Float {
        let pw=Double(min(0.99,max(0.01,width))),prior=pw-Double(widthStep)
        let t=start-floor(start)
        let startSaw: Float=saw ? AnalogOscillatorShape.saw(ramp: Float(2*t-1)):0
        let jump: Float=(startSaw+(t<prior+Double(widthStep) ? 1:-1))-(startSaw+(t<prior ? 1:-1))
        var before: Float=jump*0.5,after: Float=0
        func edge(_ jump: Float,_ time: Double) {
            let t=Float(min(1,max(0,time)))
            before += jump*0.5*(1-t)*(1-t)
            after -= jump*0.5*t*t
        }
        let end=start+step
        if step>0 {
            if end>=1 { edge((saw ? -2:0)+2,(1-start)/step) }
            let q=start-pw,finish=q+step
            if q<0 && finish>=0 { edge(-2,(0-q)/step) }
            if q<1 && finish>=1 { edge(-2,(1-q)/step) }
        }
        let result=previous+before
        let endPhase=end-floor(end)
        previous=(saw ? AnalogOscillatorShape.saw(ramp: Float(2*endPhase-1)):0)+(endPhase<pw ? 1:-1)+after
        return result
    }
    mutating func sample(start: Double,step: Double,resetFraction: Double?,width: Float,saw: Bool,pulse: Bool,widthStep: Float = 0,widthJump: Bool = false) -> Float {
        if widthJump && pulse && resetFraction == nil {
            return heldWaveform(start:start,step:step,width:width,widthStep:widthStep,saw:saw)
        }
        let pw=Double(min(0.99,max(0.01,width)))
        var before: Float=0, after: Float=0
        var priorWidth=pw-Double(widthStep)
        var widthMotion=Double(widthStep)
        func value(_ phase: Double,_ time: Double = 1) -> Float {
            let t=phase-floor(phase),boundary=priorWidth+widthMotion*time
            return (saw ? AnalogOscillatorShape.saw(ramp: Float(2*t-1)):0)+(pulse ? (t<boundary ? 1:-1):0)
        }
        func edge(_ jump: Float,_ time: Double) {
            let t=Float(min(1,max(0,time)))
            before += jump*0.5*(1-t)*(1-t)
            after -= jump*0.5*t*t
        }
        func segment(_ phase: Double,_ duration: Double,_ offset: Double) {
            guard step>0 && duration>0 else { return }
            let end=phase+step*duration
            if end>=1 {
                edge((saw ? -2:0)+(pulse ? 2:0),offset+(1-phase)/step)
            }
            if pulse {
                let relative=step-widthMotion
                let q=phase-(priorWidth+widthMotion*offset)
                let finish=q+relative*duration
                for boundary in 0...1 {
                    let crossing=Double(boundary)
                    if relative>0 && q<crossing && finish>=crossing {
                        edge(-2,offset+(crossing-q)/relative)
                    } else if relative<0 && q>=crossing && finish<crossing {
                        edge(2,offset+(crossing-q)/relative)
                    }
                }
            }
        }
        if widthJump && pulse {
            let jump=value(start,1)-value(start,0)
            priorWidth=pw; widthMotion=0
            edge(jump,0)
        }
        let end: Double
        if let fraction=resetFraction {
            let time=1-fraction
            segment(start,time,0)
            let resetPhase=start+step*time
            edge(value(0,time)-value(resetPhase,time),time)
            segment(0,fraction,time)
            end=step*fraction
        } else {
            segment(start,1,0)
            end=start+step
        }
        let result=previous+before
        previous=value(end)+after
        return result
    }
}

// Noise passes through cascaded high-pass and low-pass stages before the voice VCF.
struct AttackNoise {
    private var randomState: UInt32

    init(voiceIndex: Int) {
        randomState = UInt32(voiceIndex + 1) &* 0x9E3779B9
    }

    struct Coefficients {
        let step: Float
        let poles: SIMD2<Float>

        init(noteHz: Float, sampleRate: Float) {
            // Keep low-register bow and breath energy inside dark voice filters.
            // Retain the original band from A4 upward.
            let pitchRatio = min(1, noteHz / 440)
            let highPass = max(100, 700 * pitchRatio * sqrtf(pitchRatio))
            step = 1 / (0.1 * sampleRate)
            poles = SIMD2(-expm1f(-2 * .pi * highPass / sampleRate),
                          -expm1f(-2 * .pi * 5_000 / sampleRate))
        }
    }

    private var coefficients: Coefficients?
    private var progress: Float = 1
    private var low: Float = 0
    private var band: Float = 0

    mutating func trigger(_ coefficients: Coefficients) {
        self.coefficients = coefficients
        progress = 0
        low = 0
        band = 0
    }

    @inline(__always) mutating func sample(noiseGain: Float,
                                          amount: Float, velocity: Float) -> Float {
        guard progress < 1, let coefficients else { return 0 }
        let time = progress
        progress += coefficients.step
        guard amount > 0 else { return 0 }
        // Give simultaneous notes independent noise instead of summing one waveform.
        randomState ^= randomState << 13
        randomState ^= randomState >> 17
        randomState ^= randomState << 5
        let white = (Float(randomState >> 8) / 8_388_607.5 - 1) * noiseGain
        low += (white - low) * coefficients.poles.x
        band += ((white - low) - band) * coefficients.poles.y
        let tail = 1 - time
        return band * min(1, time * 25) * tail * tail * amount * velocity * 0.4
    }
}

private struct VoiceState {
    var attackNoise: AttackNoise
    var note: Int = 60
    var active = false
    var held = false
    var samplePosition: Double = 0
    var age: UInt64 = 0
    var velocity: Float = 1
    var velocityGain: Float = 1
    var onsetProgress: Float = 1
    var cachedHzA: Float = 261.63
    var cachedHzB: Float = 261.63
    var cachedKeyboardTrack: Float = 0
    var targetHz: Float = 261.63
    var glideHz: Float = 261.63
    var glide = PitchGlide()
    var subPhase: Double = 0
    var noisePulseA = SyncEdgeOscillator()
    var noiseSyncA = SyncEdgeOscillator()
    var noiseSourceB = SyncEdgeOscillator()
    var noisePulseB = SyncEdgeOscillator()
    var previousAdvanceB: Float?
    var previousWidthA: Float?
    var previousWidthB: Float?
    var phaseA: Double
    var phaseB: Double
    var card: VoiceCard
    var filterEnvelope = AnalogEnvelope()
    var ampEnvelope = AnalogEnvelope()
    var filterCoefficients = EnvelopeCoefficients(attack:0.01,decay:0.1,sustain:0.8,release:0.1,sr:192000)
    var ampCoefficients = EnvelopeCoefficients(attack:0.01,decay:0.1,sustain:0.8,release:0.1,sr:192000)
    var syncOscillator = SyncEdgeOscillator()
    var filterCoefficientTarget = EnvelopeCoefficients(attack:0.01,decay:0.1,sustain:0.8,release:0.1,sr:192000)
    var ampCoefficientTarget = EnvelopeCoefficients(attack:0.01,decay:0.1,sustain:0.8,release:0.1,sr:192000)
    var filter = VoiceLowPassFilter(rev2: true)
    var ladderFilter = LadderColorFilter()
    var dcInput: Float = 0, dcOutput: Float = 0
    init(index: Int) {
        card = VoiceCard(index:index)
        attackNoise = AttackNoise(voiceIndex: index)
        // Independent power-on phases; note gates never reset them.
        phaseA = Double(index+1)*0.75487766*2 * .pi
        phaseA.formTruncatingRemainder(dividingBy:2 * .pi)
        phaseB = Double(index+1)*0.56984029*2 * .pi
        phaseB.formTruncatingRemainder(dividingBy:2 * .pi)
    }
}

/// Render-thread state. Ignore isolated deadline spikes, then recover more
/// slowly than we shed voices so a busy device does not cycle through limits.
struct PolyphonyBudget {
    static let minimum = 5
    static let maximum = Int(SDS_OSCILLATOR_SLOTS)
    private(set) var limit = minimum
    private var overloaded = 0.0
    private var overloadedBuffers = 0
    private var spare = 0.0
    private var cooldown = 0.0

    mutating func observe(elapsed: Double, cpu: Double, duration: Double, demanding: Bool) {
        cooldown = max(0, cooldown - duration)
        let wallLoad = elapsed / duration
        let cpuLoad = cpu / duration
        // A late callback with ample CPU headroom is unlikely to benefit from
        // stealing voices. Still leave headroom before growing the limit.
        if cpuLoad >= 0.9 || (wallLoad >= 0.9 && cpuLoad >= 0.65) {
            spare = 0
            overloaded += duration
            overloadedBuffers += 1
            if overloaded >= 0.012, overloadedBuffers >= 3, limit > Self.minimum {
                limit -= 1
                overloaded = 0
                overloadedBuffers = 0
                cooldown = 3
            }
        } else {
            overloaded = 0
            overloadedBuffers = 0
            spare = demanding && wallLoad < 0.65 && cpuLoad < 0.65 && cooldown == 0 ? spare + duration : 0
            if spare >= 0.12, limit < Self.maximum {
                limit += 1
                spare = 0
            }
        }
    }
}

class ProphetLikeAudioUnit: AUAudioUnit {
    private let effects: SharedEffects
    let outputScope = OutputScope()
    private var effectsDSP: EffectsRackDSP?
    private var effectsRevision: UInt64?

    private let outputBus: AUAudioUnitBus
    private var outputBusArray: AUAudioUnitBusArray!
    private var inputBusArray: AUAudioUnitBusArray!
    private let params: SharedSynthParameters
    private var renderParameters = SynthParameters()

    private var sampleRateF: Float = 48_000
    private var voices = (0..<PolyphonyBudget.maximum).map { VoiceState(index: $0) }
    private(set) var voiceLimit = PolyphonyBudget.minimum
    private var polyphony = PolyphonyBudget()
    private var mixGain: Float = 0.18
    private struct MasterGainRamp {
        let start: Float
        let target: Float
        let duration: UInt32
        var position: UInt32 = 0

        var value: Float {
            start + (target - start) * Float(Double(position) / Double(duration))
        }
    }

    private var masterGainRamp: MasterGainRamp?
    private var smoothedMasterGain: Float = 0
    private var smoothedReferenceGain: Float = 0

    struct RenderTiming {
        private let wall = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        private let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)

        func measure() -> (elapsed: Double, cpu: Double) {
            let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let elapsed = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - wall) * 1e-9
            let cpuSeconds = cpu != 0 && cpuEnd >= cpu ? Double(cpuEnd - cpu) * 1e-9 : elapsed
            return (elapsed, cpuSeconds)
        }
    }

    func beginRenderTiming(frames: UInt32) -> RenderTiming? {
        guard !isRenderingOffline, frames > 0 else { return nil }
        return RenderTiming()
    }

    func recordRenderTime(since start: RenderTiming, frames: UInt32) {
        let measured = start.measure()
        let demanding = voices.prefix(voiceLimit).allSatisfy(\.held)
        polyphony.observe(elapsed: measured.elapsed, cpu: measured.cpu,
                          duration: Double(frames) / Double(sampleRateF), demanding: demanding)
    }

    func scheduleMasterGainRamp(from previous: Float, to target: Float, frames: UInt32) {
        let start = masterGainRamp?.value ?? (controlsInitialized ? smoothedMasterGain : previous)
        masterGainRamp = MasterGainRamp(start: start, target: target, duration: frames)
    }

    func cancelMasterGainRamp() {
        if let ramp = masterGainRamp { smoothedMasterGain = ramp.value }
        masterGainRamp = nil
    }

    private var processingVoiceCount: Int {
        max(voiceLimit, (voices.lastIndex(where: \.active) ?? 0) + 1)
    }
    private var oversampling = 4
    private var decimator = VoiceDecimator(factor:4)
    private var smoothedControls = SIMD8<Float>.zero
    private var smoothedPolyMod = SIMD2<Float>.zero
    private var smoothedWheelMix: Float = 0
    private var controlsInitialized = false
    private let spectralOscillator = SpectralOscillator()
    private var spectralBlend: Float = 0
    private var ageCounter: UInt64 = 0
    private var rrCursor: Int = 0

    private var lastAutoTuneTrigger: UInt32 = 0
    private var expressionPhase: Float = 0
    private var expressionAmounts = SIMD3<Float>.zero
    private var oscillatorAmounts = SIMD2<Float>.zero
    private var colorAmounts = SIMD4<Float>(0,0,0,1)
    private var lfoPhase: Double = 0
    private var pink = SIMD3<Float>(repeating: 0)
    private var referencePhase: Float = 0
    private var heldKeys = HeldMIDIKeys()
    // Fixed MIDI range: remember held-key dynamics for unison priority fallback.
    private var heldVelocities = [Float](repeating:1,count:128)
    private var lastUnison = false
    private let eventLock = NSLock()
    // UI writes under the mutex. Audio only attempts the lock and otherwise
    // continues with the previous state; event storage never grows in render.
    private var pendingEvents = [PendingNoteEvent](repeating:PendingNoteEvent(),count:256)
    private var renderEvents = [PendingNoteEvent](repeating:PendingNoteEvent(),count:256)
    private var pendingEventCount = 0
    private var pendingEventOverflow = false
    private var rngState: UInt32 = 0x1234ABCD

    override convenience init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try self.init(componentDescription: componentDescription, options: options,
                      parameters: SharedSynthParameters(), effects: SharedEffects())
    }

    init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions,
         parameters: SharedSynthParameters, effects: SharedEffects) throws {
        self.params=parameters;self.effects=effects
        outputBus=try AUAudioUnitBus(format:AVAudioFormat(standardFormatWithSampleRate:48000,channels:2)!)
        try super.init(componentDescription:componentDescription,options:options)
        outputBusArray=AUAudioUnitBusArray(audioUnit:self,busType:.output,busses:[outputBus])
        inputBusArray=AUAudioUnitBusArray(audioUnit:self,busType:.input,busses:[])
    }
    var parameterStorage: SharedSynthParameters { params }
    var effectStorage: SharedEffects { effects }
    // Only the AUv3 render thread uses these entry points/override; no queue lock.
    var renderParameterOverride: SynthParameters?
    // AUv3 allocation/reset: the host serializes these calls with rendering.
    // Reset clears preallocated history without building new DSP/storage.
    func resetHostPerformance(clearQueue:Bool = true) {
        if clearQueue { eventLock.lock();pendingEventCount=0;pendingEventOverflow=false;eventLock.unlock() }
        heldKeys.removeAll();lastUnison=false;rrCursor=0;ageCounter=0
        voiceLimit = PolyphonyBudget.minimum
        polyphony = PolyphonyBudget()
        mixGain = 0.18
        oscillatorAmounts = .zero
        expressionAmounts = .zero
        colorAmounts = SIMD4(0, 0, 0, 1)
        lastAutoTuneTrigger = renderParameters.autoTuneTrigger
        for i in heldVelocities.indices { heldVelocities[i]=1 }
        for i in voices.indices { voices[i]=VoiceState(index:i) }
        decimator.reset();effectsDSP?.reset();controlsInitialized=false
        masterGainRamp = nil
        spectralOscillator.reset()
        lfoPhase=0;pink = .zero;referencePhase=0;expressionPhase=0
        rngState=0x1234ABCD;renderParameterOverride=nil
    }
    func hostNoteOn(_ note: Int, velocity: Float, parameters: SynthParameters) {
        updateVoiceMode(parameters)
        handleNoteOn(note, velocity: velocity, parameters: parameters)
    }

    func hostNoteOff(_ note: Int, parameters: SynthParameters) {
        updateVoiceMode(parameters)
        handleNoteOff(note, parameters: parameters)
    }

    private func updateVoiceMode(_ parameters: SynthParameters) {
        let limit = isRenderingOffline ? PolyphonyBudget.maximum : polyphony.limit
        let previousLimit = voiceLimit
        let changedLimit = limit != voiceLimit
        let changedUnison = parameters.unisonMode != lastUnison
        guard changedLimit || changedUnison else { return }

        voiceLimit = limit
        rrCursor %= limit
        lastUnison = parameters.unisonMode
        // Retire the extra slots on a short release so a mode change cannot cut
        // off an audible waveform at a block boundary.
        for index in limit..<voices.count { voices[index].held = false }

        if changedUnison || parameters.unisonMode {
            for index in 0..<limit { voices[index].held = false }
            let notes = heldKeys
            heldKeys.removeAll()
            for note in 0..<128 where notes.contains(note) {
                handleNoteOn(note, velocity: heldVelocities[note], parameters: parameters)
            }
        } else if limit > previousLimit {
            var remaining = min(limit - previousLimit, voices.prefix(limit).reduce(0) { $0 + ($1.active ? 0 : 1) })
            guard remaining > 0 else { return }
            for note in 0..<128 where heldKeys.contains(note) {
                if voices.prefix(limit).contains(where: { $0.held && $0.note == note }) { continue }
                handleNoteOn(note, velocity: heldVelocities[note], parameters: parameters)
                remaining -= 1
                if remaining == 0 { break }
            }
        }
    }

    override var outputBusses: AUAudioUnitBusArray { outputBusArray }
    override var inputBusses: AUAudioUnitBusArray { inputBusArray }
    override var latency: TimeInterval { oversampling > 1 ? 32/Double(sampleRateF) : 0 }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        sampleRateF = Float(outputBus.format.sampleRate)
        renderParameters = params.snapshot()
        effectsDSP = EffectsRackDSP(sampleRate:sampleRateF)
        effectsRevision = nil
        polyphony = PolyphonyBudget()
        oversampling = sampleRateF <= 48000 ? 8 : (sampleRateF <= 96000 ? 4 : 2)
        decimator = VoiceDecimator(factor:oversampling)
        spectralOscillator.reset()
        controlsInitialized = false
        masterGainRamp = nil
        oscillatorAmounts = .zero
        // A new device rate starts a new sample timeline; do not interpret the
        // previous resource lifetime's pulse width as an audio-rate movement.
        for i in voices.indices {
            voices[i].previousWidthA=nil; voices[i].previousWidthB=nil; voices[i].previousAdvanceB=nil
            voices[i].noisePulseA=SyncEdgeOscillator(); voices[i].noiseSyncA=SyncEdgeOscillator()
            voices[i].noiseSourceB=SyncEdgeOscillator(); voices[i].noisePulseB=SyncEdgeOscillator()
        }
    }

    override func deallocateRenderResources() {
        super.deallocateRenderResources()
        effectsDSP = nil
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        return { [weak self] flags, _, frameCount, _, outputData, _, _ in
            guard let self, let effectsDSP = self.effectsDSP else { return kAudioUnitErr_Uninitialized }
            // AUv3 measures the entire callback, including event segmentation.
            let start = self.renderParameterOverride == nil ? self.beginRenderTiming(frames: frameCount) : nil
            defer {
                if let start { self.recordRenderTime(since: start, frames: frameCount) }
            }
            if let override=self.renderParameterOverride { self.renderParameters=override }
            else if let latest = self.params.trySnapshot() { self.renderParameters = latest }
            let p = self.renderParameters
            if let update = self.effects.trySnapshot(after: self.effectsRevision) {
                effectsDSP.prepare(update.configuration)
                self.effectsRevision = update.revision
            }
            var eventCount = 0
            var eventOverflow = false
            if self.eventLock.try() {
                eventOverflow = self.pendingEventOverflow
                if !eventOverflow {
                    eventCount = self.pendingEventCount
                    for index in 0..<eventCount { self.renderEvents[index] = self.pendingEvents[index] }
                }
                self.pendingEventCount = 0
                self.pendingEventOverflow = false
                self.eventLock.unlock()
            }
            if eventOverflow {
                // Never strand a held note if a producer floods the bounded queue.
                self.heldKeys.removeAll()
                for index in self.voices.indices { self.voices[index].held = false }
            }
            self.updateVoiceMode(p)
            for index in 0..<eventCount {
                let event = self.renderEvents[index]
                if event.on { self.handleNoteOn(event.note, velocity: event.velocity, parameters:p) }
                else { self.handleNoteOff(event.note, parameters:p) }
            }

            if p.autoTuneTrigger != self.lastAutoTuneTrigger {
                self.lastAutoTuneTrigger = p.autoTuneTrigger
                for i in self.voices.indices {
                    self.voices[i].card.tune()
                }
            }

            let hostRate = self.sampleRateF
            let sr = hostRate*Float(self.oversampling)
            let sampleRegion = p.sampleLoop.map { SampleRegion($0, rate: sr) }
            let cutoffNormRange: Float = log2f(1000)
            let controlTarget = SIMD8(p.cutoffNorm,p.resonance,p.oscALevel,p.oscBLevel,p.noiseLevel,p.oscAPulseWidth,p.oscBPulseWidth,p.filterEnvAmount)
            let masterTarget = ExpressionParameters.unit(p.masterVolume)
            // A direct parameter write from the UI/host supersedes a ramp.
            if let ramp = self.masterGainRamp, ramp.target != masterTarget { self.cancelMasterGainRamp() }
            let referenceTarget: Float = p.referenceA440 ? 1 : 0
            let initializeControls = !self.controlsInitialized
            let noiseAttackAmount = ExpressionParameters.unit(p.spectral.attackNoise)
            let spectralTarget = ExpressionParameters.unit(p.spectral.blend)
            if initializeControls { self.spectralBlend = spectralTarget }
            if spectralTarget > 0 || self.spectralBlend > 0 {
                self.spectralOscillator.prepare(rate: sr, oversampling: self.oversampling, settings: p.spectral)
            }
            let polyTarget=SIMD2(p.polyModFilterEnv,p.polyModOscB)
            if initializeControls {
                self.smoothedControls=controlTarget; self.smoothedPolyMod=polyTarget
                self.smoothedWheelMix=p.wheelSourceMix
                self.controlsInitialized=true
            }
            let oscillatorTarget = SIMD2(ExpressionParameters.unit(p.expression.oscillatorColor),
                                         ExpressionParameters.unit(p.expression.mixerDrive))
            let controlSlew = -expm1f(-1/(hostRate*0.004))
            let tuneSlew = -expm1f(-1/(hostRate*0.06))
            let dcPole = expf(-2 * .pi*5/sr)
            let onsetStep: Float = 1/(sr*0.001)
            let velocitySlew = -expm1f(-1/(sr*0.001))
            let noiseGain = sqrtf(sr/48000)
            let pinkPoles = SIMD3(powf(0.99765,48000/sr),powf(0.963,48000/sr),powf(0.57,48000/sr))
            let pinkGains = SIMD3<Float>(0.099046,0.2965164,1.0526913)*(1-pinkPoles)/(1-SIMD3<Float>(0.99765,0.963,0.57))
            let ratioA = powf(2,(p.oscAFrequency.rounded()-24)/12)
            let ratioB = powf(2,(p.oscBFrequency.rounded()-24)/12)
            let globalTune = p.masterTuneSemitones+p.pitchWheel*7
            let tuningRatio = powf(2,globalTune/12)
            let needsGlide=p.unisonMode && p.glideTime>0
            let glideCoefficient = -expm1(-1/(Double(sr)*Double(max(0.001,p.glideTime))))
            let processingCount = self.processingVoiceCount
            let activeCount = self.voices.prefix(processingCount).reduce(0) { $0 + ($1.active ? 1 : 0) }
            let targetMixGain = 0.18 * sqrtf(5 / Float(max(5, activeCount)))
            if initializeControls {
                self.mixGain = targetMixGain
                self.smoothedMasterGain = masterTarget
                self.smoothedReferenceGain = referenceTarget
            }
            let retirementRelease = -expm1f(-9.21034 / max(1, 0.005 * sr))
            for vi in 0..<processingCount {
                // A fixed pitch remains constant throughout this render segment.
                // Keep the glide capacitor at that pitch for the next enabled glide.
                if !needsGlide {
                    self.voices[vi].glideHz = self.voices[vi].glide.advance(
                        target: self.voices[vi].targetHz * tuningRatio, coefficient: glideCoefficient, enabled: false)
                }
                let card = self.voices[vi].card
                self.voices[vi].filterCoefficientTarget = EnvelopeCoefficients(
                    attack:p.envAAttack*card.filterTimes.x,decay:p.envADecay*card.filterTimes.y,
                    sustain:p.envASustain+card.filterSustain*p.envASustain*(1-p.envASustain),
                    release:p.releaseEnabled ? p.envARelease*card.filterTimes.z : 0.005,sr:sr,rev2Filter:true)
                self.voices[vi].ampCoefficientTarget = EnvelopeCoefficients(
                    attack:p.envBAttack*card.amplifierTimes.x,decay:p.envBDecay*card.amplifierTimes.y,
                    sustain:p.envBSustain+card.amplifierSustain*p.envBSustain*(1-p.envBSustain),
                    release:p.releaseEnabled ? p.envBRelease*card.amplifierTimes.z : 0.005,sr:sr)
                if initializeControls {
                    self.voices[vi].filterCoefficients=self.voices[vi].filterCoefficientTarget
                    self.voices[vi].ampCoefficients=self.voices[vi].ampCoefficientTarget
                }
                // RELEASE off remains an immediate fast-release command.
                if vi >= self.voiceLimit {
                    self.voices[vi].filterCoefficientTarget.release = retirementRelease
                    self.voices[vi].ampCoefficientTarget.release = retirementRelease
                }
                if !p.releaseEnabled || vi >= self.voiceLimit {
                    self.voices[vi].filterCoefficients.release=self.voices[vi].filterCoefficientTarget.release
                    self.voices[vi].ampCoefficients.release=self.voices[vi].ampCoefficientTarget.release
                }
            }
            let lfoStep = (2.0 * Double.pi * Double(max(0.04, min(20, p.lfoRateHz)))) / Double(sr)

            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            guard buffers.count >= 2 else { return noErr }
            guard let left = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            guard let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            // A host may reuse the flags from a previous silent render.
            flags.pointee.remove(.unitRenderAction_OutputIsSilence)

            self.voices.withUnsafeMutableBufferPointer { voiceBuffer in
                for i in 0..<Int(frameCount) {
                    self.mixGain += (targetMixGain - self.mixGain) * controlSlew
                    self.spectralBlend += (spectralTarget - self.spectralBlend) * controlSlew
                    if abs(spectralTarget - self.spectralBlend) < 0.00001 {
                        self.spectralBlend = spectralTarget
                    }
                    self.smoothedControls += (controlTarget-self.smoothedControls)*controlSlew
                    self.smoothedPolyMod += (polyTarget-self.smoothedPolyMod)*controlSlew
                    self.smoothedWheelMix += (p.wheelSourceMix-self.smoothedWheelMix)*controlSlew
                    let controls = self.smoothedControls
                    let noiseAmount=min(1,max(0,self.smoothedWheelMix*p.modWheel))
                    let noisePWMMix: Float = noiseAmount>0.000001 ? noiseAmount:0
                    self.expressionAmounts += (p.expression.amounts-self.expressionAmounts)*controlSlew
                    self.expressionPhase += 2 * .pi * p.expression.rateHz / hostRate
                    self.expressionPhase.formTruncatingRemainder(dividingBy:2 * .pi)
                    if self.oscillatorAmounts != oscillatorTarget {
                        self.oscillatorAmounts += (oscillatorTarget-self.oscillatorAmounts)*controlSlew
                        if oscillatorTarget == .zero && max(self.oscillatorAmounts.x,self.oscillatorAmounts.y)<0.000001 {
                            self.oscillatorAmounts = .zero
                        }
                    }
                    let oscillatorColor = self.oscillatorAmounts.x
                    let mixerDrive = self.oscillatorAmounts.y
                    self.colorAmounts += (p.expression.colorAmounts-self.colorAmounts)*controlSlew
                    let expressionWave=(self.expressionAmounts.y == 0 && self.expressionAmounts.z == 0) ? 0:sinf(self.expressionPhase)
                    let motion = expressionWave*self.expressionAmounts.y*0.16
                    for vi in 0..<processingCount {
                        if vi >= PolyphonyBudget.minimum && !voiceBuffer[vi].active { continue }
                        voiceBuffer[vi].filterCoefficients.approach(voiceBuffer[vi].filterCoefficientTarget,coefficient:controlSlew)
                        voiceBuffer[vi].ampCoefficients.approach(voiceBuffer[vi].ampCoefficientTarget,coefficient:controlSlew)
                        voiceBuffer[vi].card.advance(seconds:1/Double(hostRate),tuneCoefficient:tuneSlew)
                        if !needsGlide {
                            let hz=voiceBuffer[vi].targetHz*tuningRatio
                            let card=voiceBuffer[vi].card
                            let a=hz*ratioA
                            let track=p.oscBKeyboardTrack ? hz:261.6256*tuningRatio
                            let b=p.oscBLowFreqMode ? 0.4*powf(75,p.oscBFrequency/48)*(track/261.6256):track*ratioB
                            voiceBuffer[vi].cachedHzA=a*powf(2,(card.cents+card.scaleError*log2f(max(0.01,a)/261.6256))/1200)
                            voiceBuffer[vi].cachedHzB=b*powf(2,(p.oscBFineCents+card.cents+card.scaleError*log2f(max(0.01,b)/261.6256))/1200)
                            voiceBuffer[vi].cachedKeyboardTrack=p.filterKeyboardTrack ? log2f(max(0.001,hz/261.6256))/log2f(1000):0
                        }
                    }
                    for _ in 0..<self.oversampling {
                        self.lfoPhase += lfoStep
                        if self.lfoPhase > 2.0 * .pi {
                            self.lfoPhase -= 2.0 * .pi
                        }
                        let lfo = (p.lfoSaw ? self.evalLFO(phase: Float(self.lfoPhase), waveform: 1) : 0)
                            + (p.lfoTriangle ? self.evalLFO(phase: Float(self.lfoPhase), waveform: 0) : 0)
                            + (p.lfoSquare ? self.evalLFO(phase: Float(self.lfoPhase), waveform: 2) : 0)
                        let white = self.randBipolar()*noiseGain
                        // Three-pole pinking filter. The mixer retains the white source.
                        self.pink = self.pink*pinkPoles + SIMD3(repeating:white)*pinkGains
                        let pinkNoise = (self.pink.x + self.pink.y + self.pink.z + white * 0.1848) * 0.2
                        let wheel = (lfo * (1-self.smoothedWheelMix) + pinkNoise * self.smoothedWheelMix) * p.modWheel

                        var outL: Float = 0

                        for vi in 0..<processingCount {
                            if vi >= PolyphonyBudget.minimum && !voiceBuffer[vi].active { continue }
                            voiceBuffer[vi].filterEnvelope.advance(gate:voiceBuffer[vi].held,coefficients:voiceBuffer[vi].filterCoefficients)
                            voiceBuffer[vi].ampEnvelope.advance(gate:voiceBuffer[vi].held,coefficients:voiceBuffer[vi].ampCoefficients)
                            if !voiceBuffer[vi].held && voiceBuffer[vi].ampEnvelope.level == 0 { voiceBuffer[vi].active = false }
                            let card = voiceBuffer[vi].card
                            var hzB=voiceBuffer[vi].cachedHzB
                            if needsGlide {
                                voiceBuffer[vi].glideHz = voiceBuffer[vi].glide.advance(
                                    target: voiceBuffer[vi].targetHz * tuningRatio, coefficient: glideCoefficient, enabled: true)
                                let trackB=p.oscBKeyboardTrack ? voiceBuffer[vi].glideHz:261.6256*tuningRatio
                                let baseB=p.oscBLowFreqMode ? 0.4*powf(75,p.oscBFrequency/48)*(trackB/261.6256):trackB*ratioB
                                hzB=baseB*powf(2,(p.oscBFineCents+card.cents+card.scaleError*log2f(max(0.01,baseB)/261.6256))/1200)
                            }
                            if p.lfoToOscB && wheel != 0 { hzB *= powf(2, wheel*2) }
                            let pwB = min(0.99,max(0.01,controls[6]+card.pulseB + (p.lfoToPWB ? wheel*0.49 : 0)))
                            let widthStepB=pwB-(voiceBuffer[vi].previousWidthB ?? pwB)
                            voiceBuffer[vi].previousWidthB=pwB
                            var poly = self.smoothedPolyMod.x * voiceBuffer[vi].filterEnvelope.level
                            if self.smoothedPolyMod.y != 0 {
                                var sourcePulseB: Float=0
                                var sourceB = self.oscillator(phase:voiceBuffer[vi].phaseB, saw:p.oscBSaw, triangle:p.oscBTriangle, pulse:p.oscBPulse, width:pwB, step:min(0.45,hzB/sr),widthStep:widthStepB,pulseSample:&sourcePulseB)
                                if noisePWMMix>0 && p.lfoToPWB && p.oscBPulse && self.smoothedPolyMod.y>0.000001 {
                                    let currentStep=min(0.45,hzB/sr)
                                    sourceB += PWMPulse.heldCorrection(phase:voiceBuffer[vi].phaseB,
                                        step:voiceBuffer[vi].previousAdvanceB ?? currentStep,baselineStep:currentStep,
                                        width:pwB,widthStep:widthStepB,mix:noisePWMMix,history:&voiceBuffer[vi].noiseSourceB,originalPulse:sourcePulseB)
                                }
                                poly += self.smoothedPolyMod.y * sourceB
                            }
                            var hzA=voiceBuffer[vi].cachedHzA
                            if needsGlide {
                                let baseA=voiceBuffer[vi].glideHz*ratioA
                                hzA=baseA*powf(2,(card.cents+card.scaleError*log2f(max(0.01,baseA)/261.6256))/1200)
                            }
                            if p.polyModToFreqA { hzA *= powf(2,poly*4) }
                            if p.lfoToOscA && wheel != 0 { hzA *= powf(2,wheel*2) }

                            hzA = min(sr * 0.45, max(0.01, hzA))
                            hzB = min(sr * 0.45, max(0.01, hzB))
                            voiceBuffer[vi].previousAdvanceB=hzB/sr
                            let startPhaseA=voiceBuffer[vi].phaseA/(2 * .pi)
                            var syncFraction: Double?
                            voiceBuffer[vi].phaseA += (2.0 * .pi * Double(hzA)) / Double(sr)
                            voiceBuffer[vi].phaseB += (2.0 * .pi * Double(hzB)) / Double(sr)
                            // B is the master; preserve the fractional time since its wrap.
                            if p.oscSync && voiceBuffer[vi].phaseB >= 2.0 * .pi {
                                let fraction = (voiceBuffer[vi].phaseB - 2.0 * .pi) / (2.0 * .pi * Double(hzB) / Double(sr))
                                syncFraction=fraction
                                voiceBuffer[vi].phaseA = fraction * (2.0 * .pi * Double(hzA) / Double(sr))
                            }
                            if voiceBuffer[vi].phaseA >= 2.0 * .pi {
                                voiceBuffer[vi].phaseA -= 2.0 * .pi
                            }
                            if voiceBuffer[vi].phaseB >= 2.0 * .pi {
                                voiceBuffer[vi].phaseB -= 2.0 * .pi
                            }

                            let pwA = min(0.99,max(0.01,controls[5]+card.pulseA + (p.lfoToPWA ? wheel*0.49 : 0) + (p.polyModToPWA ? poly*0.49 : 0)))
                            let widthStepA=pwA-(voiceBuffer[vi].previousWidthA ?? pwA)
                            voiceBuffer[vi].previousWidthA=pwA
                            let correctedA=p.oscSync ? voiceBuffer[vi].syncOscillator.sample(start:startPhaseA,step:Double(hzA/sr),
                                resetFraction:syncFraction,width:pwA,saw:p.oscASaw,pulse:p.oscAPulse,widthStep:widthStepA) : 0
                            var pulseA: Float=0,pulseB: Float=0
                            var oscA = p.oscSync ? correctedA : self.oscillator(phase:voiceBuffer[vi].phaseA, saw:p.oscASaw, triangle:false, pulse:p.oscAPulse, width:pwA, step:hzA/sr,widthStep:widthStepA,pulseSample:&pulseA)
                            var oscB = self.oscillator(phase:voiceBuffer[vi].phaseB, saw:p.oscBSaw, triangle:p.oscBTriangle, pulse:p.oscBPulse, width:pwB, step:hzB/sr,widthStep:widthStepB,pulseSample:&pulseB)
                            if noisePWMMix>0 && p.lfoToPWA && p.oscAPulse {
                                if p.oscSync {
                                    let held=voiceBuffer[vi].noiseSyncA.sample(start:startPhaseA,step:Double(hzA/sr),
                                        resetFraction:syncFraction,width:pwA,saw:p.oscASaw,pulse:true,
                                        widthStep:widthStepA,widthJump:true)
                                    oscA += (held-correctedA)*noisePWMMix
                                } else {
                                    oscA += PWMPulse.heldCorrection(phase:voiceBuffer[vi].phaseA,step:hzA/sr,baselineStep:hzA/sr,
                                        width:pwA,widthStep:widthStepA,mix:noisePWMMix,history:&voiceBuffer[vi].noisePulseA,originalPulse:pulseA)
                                }
                            }
                            if noisePWMMix>0 && p.lfoToPWB && p.oscBPulse {
                                oscB += PWMPulse.heldCorrection(phase:voiceBuffer[vi].phaseB,step:hzB/sr,baselineStep:hzB/sr,
                                    width:pwB,widthStep:widthStepB,mix:noisePWMMix,history:&voiceBuffer[vi].noisePulseB,originalPulse:pulseB)
                            }
                            if self.spectralBlend > 0 && voiceBuffer[vi].active {
                                // Preserve the oscillator's pitch/sync timeline. PWM routes
                                // modulate sideband depth on the spectral branch.
                                let spectralDepth = min(1.0, max(0.0, 0.8
                                    + (p.lfoToPWA ? wheel * 0.5 : 0)
                                    + (p.polyModToPWA ? poly * 0.5 : 0)))
                                let spectral = self.spectralOscillator.sample(slot: vi, trigger: voiceBuffer[vi].age,
                                    phase: voiceBuffer[vi].phaseA / (2 * .pi), increment: hzA / sr,
                                    depth: spectralDepth, synced: syncFraction != nil)
                                let signal = spectral / sqrtf(1 + 0.65 * spectral * spectral)
                                oscA += (signal - oscA) * self.spectralBlend
                            }
                            voiceBuffer[vi].subPhase += Double.pi * Double(min(sr*0.45,voiceBuffer[vi].glideHz)) / Double(sr)
                            if voiceBuffer[vi].subPhase >= 2.0 * .pi {
                                voiceBuffer[vi].subPhase -= 2.0 * .pi
                            }
                            let sub: Float = self.expressionAmounts.x == 0 ? 0:sinf(Float(voiceBuffer[vi].subPhase))*self.expressionAmounts.x*0.6
                            if oscillatorColor > 0 {
                                let color = oscillatorColor
                                let commonGain = 1 + color*card.thermalOffset*0.012
                                // Apply asymmetry to the corrected audio waves. Poly-Mod
                                // and the hard-sync and PWM edge solvers keep their inputs.
                                oscA = (oscA + color*(0.075 + card.pulseA*8)*oscA*oscA)*commonGain
                                oscB = (oscB + color*(0.060 + card.pulseB*8)*oscB*oscB)*commonGain
                            }
                            var mix = oscA*controls[2] + oscB*controls[3] + white*controls[4] + sub
                            if voiceBuffer[vi].active {
                                let velocity = voiceBuffer[vi].velocity
                                let attack = voiceBuffer[vi].attackNoise.sample(noiseGain: noiseGain,
                                    amount: noiseAttackAmount, velocity: velocity)
                                mix += attack * controls[2]
                            }
                            if let sampleRegion, voiceBuffer[vi].active {
                                let pitch = voiceBuffer[vi].glideHz
                                mix += sampleRegion.sample(position: &voiceBuffer[vi].samplePosition, hz: pitch)
                            }
                            if mixerDrive > 0 {
                                // Smooth compression with unity slope at zero.
                                mix /= sqrtf(1 + mixerDrive*0.18*mix*mix)
                            }
                            let kbTrack = needsGlide ? (p.filterKeyboardTrack ? log2f(max(0.001,voiceBuffer[vi].glideHz/261.6256))/log2f(1000):0) : voiceBuffer[vi].cachedKeyboardTrack
                            let wheelFilter = p.lfoToFilter ? wheel*0.5 : 0
                            let envFilter = controls[7]*voiceBuffer[vi].filterEnvelope.level + (p.polyModToFilter ? poly*0.5 : 0)
                            var cutoffNorm = controls[0] + kbTrack + wheelFilter + envFilter + motion + (card.filterOctaves+card.filterDrift)/cutoffNormRange
                            cutoffNorm = min(0.99, max(0.001, cutoffNorm))
                            let cutoffHz = 20.0 * powf(1000.0, cutoffNorm)
                            // Below the ladder's cutoff cap both filters use the same
                            // trapezoidal coefficient, with identical Float arithmetic.
                            let ladderEnabled = self.colorAmounts.x > 0.000001
                            let sharedTangent = ladderEnabled && cutoffHz <= sr*0.2
                                ? tanf(.pi*max(5,cutoffHz)/sr) : nil
                            var filtered = voiceBuffer[vi].filter.process(mix+white*0.0000001,cutoff:cutoffHz,
                                resonance:controls[1]*card.resonanceGain,sampleRate:sr,
                                slope:self.colorAmounts.w,sharedTangent:sharedTangent)
                            if ladderEnabled {
                                let color=voiceBuffer[vi].ladderFilter.process(mix+white*0.0000001,
                                    cutoff:cutoffHz,resonance:controls[1]*card.resonanceGain,
                                    drive:self.colorAmounts.y,feedback:self.colorAmounts.z,
                                    slope:self.colorAmounts.w,sampleRate:sr,sharedTangent:sharedTangent)
                                filtered += (color-filtered)*self.colorAmounts.x
                            }
                            // AC coupling removes pulse-width DC before the final VCA.
                            let coupled = filtered-voiceBuffer[vi].dcInput+dcPole*voiceBuffer[vi].dcOutput
                            voiceBuffer[vi].dcInput = filtered; voiceBuffer[vi].dcOutput = coupled
                            let voiceOut = AnalogSignalPath.amplifier(coupled,envelope:voiceBuffer[vi].ampEnvelope.level,gain:card.amplifierGain)
                            // Slew changes on a reused voice; first attacks keep their exact gain.
                            if voiceBuffer[vi].velocityGain != voiceBuffer[vi].velocity {
                                let delta=voiceBuffer[vi].velocity-voiceBuffer[vi].velocityGain
                                voiceBuffer[vi].velocityGain = abs(delta)<0.000001 ? voiceBuffer[vi].velocity:
                                    voiceBuffer[vi].velocityGain+delta*velocitySlew
                            }
                            var gain = voiceBuffer[vi].velocityGain
                            let onset = voiceBuffer[vi].onsetProgress
                            if onset < 1 {
                                // Start continuously at zero even with a very fast VCA attack.
                                gain *= onset*onset*(3-2*onset)
                                voiceBuffer[vi].onsetProgress = min(1,onset+onsetStep)
                            }
                            outL += voiceOut*gain
                        }
                        self.decimator.push(outL*self.mixGain)
                    }
                    var mono = self.decimator.output()
                    self.referencePhase += 2 * .pi * 440 / hostRate
                    self.referencePhase.formTruncatingRemainder(dividingBy: 2 * .pi)
                    if self.smoothedReferenceGain != referenceTarget {
                        let delta = referenceTarget - self.smoothedReferenceGain
                        self.smoothedReferenceGain = abs(delta) < 0.00001
                            ? referenceTarget : self.smoothedReferenceGain + delta * controlSlew
                    }
                    if self.smoothedReferenceGain > 0 {
                        let reference = sinf(self.referencePhase)*0.35
                        mono += reference*0.18*self.smoothedReferenceGain
                    }

                    // Linear pan preserves the mono sum and avoids a loudness jump.
                    let pan = expressionWave*self.expressionAmounts.z
                    let processed=effectsDSP.process(SIMD2(mono*(1-pan),mono*(1+pan)))
                    if let ramp = self.masterGainRamp {
                        self.smoothedMasterGain = ramp.value
                        if ramp.position == ramp.duration {
                            self.masterGainRamp = nil
                        } else {
                            self.masterGainRamp?.position += 1
                        }
                    } else if self.smoothedMasterGain != masterTarget {
                        let delta = masterTarget - self.smoothedMasterGain
                        self.smoothedMasterGain = abs(delta) < 0.00001
                            ? masterTarget : self.smoothedMasterGain + delta * controlSlew
                    }
                    left[i]=processed.x*self.smoothedMasterGain
                    right[i]=processed.y*self.smoothedMasterGain
                }
            }
            self.outputScope.capture(left: left, right: right, frames: Int(frameCount), sampleRate: hostRate)
            self.effects.reportLoop(state:effectsDSP.loopState,seconds:effectsDSP.loopSeconds)
            return noErr
        }
    }

    // UI events are consumed on the render thread; the UI never mutates voices.
    func noteOn(_ midi: Int, velocity: Float) {
        guard velocity.isFinite else { return }
        if velocity<=0 { noteOff(midi);return }
        enqueue(midi,on:true,velocity:min(1,velocity))
    }
    func noteOff(_ midi: Int) { enqueue(midi, on: false) }
    private func enqueue(_ midi: Int, on: Bool, velocity: Float = 1) {
        guard (0...127).contains(midi) else { return }
        eventLock.lock()
        if pendingEventCount < pendingEvents.count && !pendingEventOverflow {
            pendingEvents[pendingEventCount] = PendingNoteEvent(note:midi,on:on,velocity:velocity)
            pendingEventCount += 1
        } else { pendingEventOverflow = true }
        eventLock.unlock()
    }

    private func handleNoteOn(_ midi: Int, velocity: Float, parameters p: SynthParameters) {
        let previousLowest = heldKeys.min()
        heldKeys.insert(midi)
        heldVelocities[midi]=velocity
        let hz = 440.0 * powf(2.0, Float(midi - 69) / 12.0)
        if p.unisonMode {
            guard let lowest = heldKeys.min(), lowest != previousLowest || midi==lowest else { return }
            noteOnUnison(midi: lowest, hz: 440*powf(2,Float(lowest-69)/12), velocity: heldVelocities[lowest])
            return
        }

        ageCounter &+= 1

        var slot: Int? = nil
        for offset in 0..<voiceLimit {
            let idx = (rrCursor + offset) % voiceLimit
            if !voices[idx].active {
                slot = idx
                rrCursor = (idx + 1) % voiceLimit
                break
            }
        }
        if slot == nil { slot = (0..<voiceLimit).min { voices[$0].age < voices[$1].age } }
        guard let idx = slot else { return }
        let wasActive = voices[idx].active

        voices[idx].note = midi
        voices[idx].active = true
        voices[idx].held = true
        voices[idx].filterEnvelope.trigger()
        voices[idx].ampEnvelope.trigger()
        voices[idx].attackNoise.trigger(.init(noteHz: hz, sampleRate: sampleRateF * Float(oversampling)))
        voices[idx].samplePosition = 0
        voices[idx].age = ageCounter
        voices[idx].velocity = min(1.0, max(0.0, velocity))
        voices[idx].targetHz = hz
        if !wasActive {
            voices[idx].onsetProgress = 0
            voices[idx].velocityGain=voices[idx].velocity
            voices[idx].glideHz = hz; voices[idx].glide.reset(hz)
        }
    }

    private func handleNoteOff(_ midi: Int, parameters p: SynthParameters) {
        let previousLowest = heldKeys.min()
        heldKeys.remove(midi)
        heldVelocities[midi]=1
        if p.unisonMode {
            if let lowest = heldKeys.min() {
                if lowest != previousLowest { noteOnUnison(midi: lowest, hz: 440*powf(2,Float(lowest-69)/12), velocity: heldVelocities[lowest]) }
            } else {
                for i in voices.indices where voices[i].active { voices[i].held = false }
            }
            return
        }
        for i in voices.indices where voices[i].active && voices[i].note == midi {
            voices[i].held = false
        }
    }

    private func oscillator(phase: Double, saw: Bool, triangle: Bool, pulse: Bool, width: Float, step: Float,
                            widthStep: Float = 0,pulseSample: inout Float) -> Float {
        let phase = Float(phase)
        let a=saw ? evalOsc(phase:phase,waveform:0,pulseWidth:width,step:step):0
        let b=triangle ? evalOsc(phase:phase,waveform:1,pulseWidth:width,step:step):0
        pulseSample=pulse ? evalOsc(phase:phase,waveform:2,pulseWidth:width,step:step,widthStep:widthStep):0
        return a+b+pulseSample
    }

    private func evalOsc(phase: Float, waveform: Int, pulseWidth: Float, step: Float, widthStep: Float = 0) -> Float {
        switch waveform {
        case 1:
            let n = phase / (2.0 * .pi)
            return AnalogOscillatorShape.triangle(phase: n)
        case 2:
            return PWMPulse.sample(phase:phase/(2 * .pi),width:pulseWidth,step:step,widthStep:widthStep)
        default:
            return AnalogOscillatorShape.saw(ramp: phase / .pi - 1) - polyBLEP(phase / (2 * .pi), step)
        }
    }

    private func evalLFO(phase: Float, waveform: Int) -> Float {
        switch waveform {
        case 1: return ((phase / (2.0 * .pi)) * 2.0) - 1.0
        case 2: return phase < .pi ? 1.0 : -1.0
        default:
            let n = phase / (2.0 * .pi)
            return n < 0.5 ? ((n * 4.0) - 1.0) : (3.0 - (n * 4.0))
        }
    }

    private func polyBLEP(_ phase: Float, _ step: Float) -> Float {
        guard step > 0 else { return 0 }
        if phase < step {
            let t = phase / step
            return 2 * t - t * t - 1
        }
        if phase > 1 - step {
            let t = (phase - 1) / step
            return t * t + 2 * t + 1
        }
        return 0
    }

    private func randBipolar() -> Float {
        rngState = 1664525 &* rngState &+ 1013904223
        let u = Float(rngState & 0x00FFFFFF) / Float(0x00FFFFFF)
        return (u * 2.0) - 1.0
    }

    private func noteOnUnison(midi: Int, hz: Float, velocity: Float) {
        let attack = AttackNoise.Coefficients(noteHz: hz, sampleRate: sampleRateF * Float(oversampling))
        for i in 0..<voiceLimit {
            ageCounter &+= 1
            let wasActive = voices[i].active
            voices[i].note = midi
            voices[i].active = true
            voices[i].held = true
            voices[i].filterEnvelope.trigger()
            voices[i].ampEnvelope.trigger()
            voices[i].attackNoise.trigger(attack)
            voices[i].samplePosition = 0
            voices[i].age = ageCounter
            voices[i].velocity = min(1.0, max(0.0, velocity))
            voices[i].targetHz = hz
            if !wasActive {
                voices[i].onsetProgress = 0
                voices[i].velocityGain=voices[i].velocity
                voices[i].glideHz = voices[i].targetHz; voices[i].glide.reset(hz)
            }
        }
    }
}
