use crate::spectrum::{
    bessel_weights, Complex, UnitCircle, MAX_PARTIALS, MOD_RATIO, SIDEBAND_ORDER,
};
use crate::PARAMETER_COUNT;

const MAX_MOD_RATIO: f64 = std::f64::consts::SQRT_2;

#[derive(Clone, Copy)]
struct Timbre {
    spectrum: fn(usize, f32) -> Complex,
    modulation: f32,
    ratio: f64,
    articulation: f32,
    interaction: f32,
    attack_seconds: f32,
}

// Each profile supplies its own spectrum and articulation. Intermediate
// automation values interpolate the complex drive and modulation settings.
const TIMBRES: [Timbre; 5] = [
    Timbre {
        spectrum: |n, _| Complex::new(if n == 1 { 1.2 } else { 0.0 }, 0.0),
        modulation: 0.16,
        ratio: MOD_RATIO,
        articulation: 0.0,
        interaction: 0.08,
        attack_seconds: 0.012,
    },
    Timbre {
        spectrum: |n, tilt| {
            Complex::new(
                0.0,
                if n % 2 == 1 {
                    -0.95 / (n as f32).powf(1.75 - tilt)
                } else {
                    0.0
                },
            )
        },
        modulation: 0.24,
        ratio: 0.5,
        articulation: 0.0,
        interaction: 0.14,
        attack_seconds: 0.008,
    },
    Timbre {
        spectrum: |n, tilt| Complex::new(0.0, -0.72 / (n as f32).powf(1.65 - tilt)),
        modulation: 0.65,
        ratio: MOD_RATIO,
        articulation: 0.0,
        interaction: 0.55,
        attack_seconds: 0.005,
    },
    Timbre {
        spectrum: |n, tilt| {
            let amplitude = match n {
                1 => 0.62,
                2 => 0.18,
                3 => 0.9,
                5 => 0.67,
                8 => 0.43,
                13 => 0.24,
                _ => 0.0,
            };
            let (sin, cos) = (n as f32 * 1.37).sin_cos();
            Complex::new(cos, sin) * (amplitude * (0.65 + tilt * 0.8))
        },
        modulation: 1.0,
        ratio: MAX_MOD_RATIO,
        articulation: 1.0,
        interaction: 0.25,
        attack_seconds: 0.002,
    },
    Timbre {
        spectrum: |n, tilt| {
            let harmonic = n as f32;
            let center = 3.0 + 12.0 * tilt;
            let cluster = (-((harmonic - center) / 3.2).powi(2)).exp() * 0.48;
            let floor = if n == 1 { 0.44 } else { 0.02 };
            let (sin, cos) = (0.22 * harmonic * harmonic).sin_cos();
            Complex::new(cos, sin) * (floor + cluster)
        },
        modulation: 0.8,
        ratio: 0.618_034,
        articulation: -1.0,
        interaction: 1.35,
        attack_seconds: 0.24,
    },
];

pub struct SpectralField {
    pub source: [Complex; MAX_PARTIALS],
    pub phase_gradient: [f32; MAX_PARTIALS],
    pub spread: f32,
    pub upward: f32,
    pub downward: f32,
    pub coupling: f32,
    pub motion: f32,
    pub mod_ratio: f64,
    pub articulation: f32,
    pub attack: f32,
    pub sidebands: [[f32; SIDEBAND_ORDER + 1]; 2],
}

impl SpectralField {
    pub fn shape(&mut self, formant: f32, center: f32, contour: f32) {
        if formant > 0.0 {
            // Center tracks note pitch. Leave the fundamental at its original level.
            let harmonic = 2.0 * 10.0_f32.powf(center);
            for (bin, drive) in self.source.iter_mut().enumerate().skip(1) {
                let distance = ((bin + 1) as f32 / harmonic).log2() * 2.0;
                let peak = 1.0 / (1.0 + distance * distance);
                *drive = *drive * (1.0 + 2.0 * formant * peak);
            }
        }
        if contour != 0.5 {
            // Interpolate from the selected timbre's contour toward decay or bloom.
            let amount = contour * 2.0 - 1.0;
            self.articulation += (-amount.signum() - self.articulation) * amount.abs();
        }
    }

    pub fn new(controls: &[f32; PARAMETER_COUNT], sample_rate: f32) -> Self {
        let [_, diffusion, index, tilt, _, motion, flow, coupling, _, timbre] = *controls;
        let transport = (flow * 2.0 - 1.0) * 16.0;
        let position = timbre * (TIMBRES.len() - 1) as f32;
        let left = TIMBRES[position as usize];
        let right = TIMBRES[((position as usize) + 1).min(TIMBRES.len() - 1)];
        let blend = position.fract();
        let mix = |a: f32, b: f32| a + (b - a) * blend;
        let interaction = mix(left.interaction, right.interaction);
        let depth = index * mix(left.modulation, right.modulation);
        let attack_seconds = mix(left.attack_seconds, right.attack_seconds);
        Self {
            source: std::array::from_fn(|bin| {
                let a = (left.spectrum)(bin + 1, tilt);
                let drive = if blend == 0.0 {
                    a
                } else {
                    a + ((right.spectrum)(bin + 1, tilt) - a) * blend
                };
                drive * 18.0
            }),
            phase_gradient: std::array::from_fn(|bin| ((bin + 1) as f32 * 2.17).sin()),
            spread: diffusion * 18.0 * interaction,
            upward: transport.max(0.0) * interaction,
            downward: (-transport).max(0.0) * interaction,
            coupling: coupling * 24.0 * interaction,
            motion: motion * (0.4 + interaction),
            mod_ratio: left.ratio + (right.ratio - left.ratio) * blend as f64,
            articulation: mix(left.articulation, right.articulation),
            attack: 1.0 - (-1.0 / (sample_rate * attack_seconds)).exp(),
            sidebands: [bessel_weights(depth * 2.5), bessel_weights(depth * 0.7)],
        }
    }
}

#[derive(Clone, Copy, Default)]
struct Partial {
    state: Complex,
    output: Complex,
    step: Complex,
}

#[derive(Clone, Copy, Default)]
pub struct Voice {
    pub held: bool,
    pub partial_count: usize,
    velocity: f32,
    reduced_modulation: bool,
    envelope: f32,
    phase: f64,
    mod_phase: f64,
    motion_phase: f32,
    age: f32,
    mod_ratio: f64,
    attack: f32,
    increment: f64,
    modulation_order: usize,
    partials: [Partial; MAX_PARTIALS],
    sidebands: [f32; SIDEBAND_ORDER + 1],
    sideband_steps: [f32; SIDEBAND_ORDER + 1],
}

impl Voice {
    pub fn new(increment: f64) -> Self {
        let bandwidth = 0.46 / increment;
        let modulation_order =
            SIDEBAND_ORDER.min(((bandwidth - 1.0).max(0.0) / MAX_MOD_RATIO) as usize);
        // Reserve Nyquist headroom for all sidebands used by this voice.
        let partial_count =
            MAX_PARTIALS.min((bandwidth - modulation_order as f64 * MAX_MOD_RATIO) as usize);
        Self {
            increment,
            modulation_order,
            partial_count,
            ..Self::default()
        }
    }

    pub fn restart_articulation(&mut self) {
        self.age = 0.0;
    }

    pub fn gate_on(&mut self, velocity: f32, reduced_modulation: bool) {
        self.held = true;
        self.age = 0.0;
        self.velocity = velocity.clamp(0.0, 1.0);
        self.reduced_modulation = reduced_modulation;
    }

    pub fn oscillator() -> Self {
        Self {
            partial_count: MAX_PARTIALS,
            modulation_order: SIDEBAND_ORDER,
            ..Self::default()
        }
    }

    pub fn update(&mut self, field: &SpectralField, dt: f32, frames: usize) {
        self.age = (self.age + dt).min(60.0);
        self.attack = field.attack;
        self.mod_ratio = field.mod_ratio;
        let metallic_decay = (-self.age * 3.8).exp();
        let bloom = 1.0 - (-self.age * 1.8).exp();
        let rate = 1.0 / frames as f32;
        let old = self.partials.map(|partial| partial.state);
        let weights = field.sidebands[usize::from(self.reduced_modulation)];
        self.motion_phase = (self.motion_phase + dt * (0.15 + field.motion * 2.3)).fract();
        let motion = field.motion * 25.0 * (std::f32::consts::TAU * self.motion_phase).sin();
        for (order, weight) in weights.into_iter().enumerate() {
            let target = if order <= self.modulation_order {
                weight
            } else {
                0.0
            };
            self.sideband_steps[order] = (target - self.sidebands[order]) * rate;
        }

        for (bin, partial) in self.partials[..self.partial_count].iter_mut().enumerate() {
            let current = old[bin];
            let lower = bin.checked_sub(1).map(|index| old[index]);
            let upper = (bin + 1 < self.partial_count).then(|| old[bin + 1]);
            let lower = lower.unwrap_or(current);
            let upper = upper.unwrap_or(current);
            let laplacian = lower + upper - current * 2.0;
            let spread = laplacian * field.spread;
            let drift = (lower - current) * field.upward + (upper - current) * field.downward;
            let phase_drift = current.perpendicular() * (motion * field.phase_gradient[bin]);
            let interaction = laplacian.perpendicular() * field.coupling;
            let damping = current * (10.0 + 35.0 * current.energy());
            let upper_weight = bin as f32 / (bin as f32 + 2.0);
            let articulation = 1.0
                - field.articulation.max(0.0) * upper_weight * (1.0 - metallic_decay) * 0.92
                - (-field.articulation).max(0.0) * upper_weight * (1.0 - bloom) * 0.95;
            let drive = field.source[bin] * articulation;
            let next =
                current + (drive + spread + drift + phase_drift + interaction - damping) * dt;
            partial.state = next * (1.2 / next.energy().sqrt().max(1.2));
            partial.step = (partial.state - partial.output) * rate;
        }
    }

    pub fn sample(
        &mut self,
        circle: &UnitCircle,
        release: f32,
        sustain: f32,
        balance: f32,
    ) -> Option<f32> {
        let target = if self.held { self.velocity } else { 0.0 };
        if self.held {
            self.envelope += (target - self.envelope) * self.attack;
        } else if sustain < 0.98 {
            self.envelope -= self.envelope * release;
        }
        if !self.held && self.envelope < 0.00005 {
            return None;
        }

        let sample = self.spectrum(circle, self.phase, self.increment, balance, 1.0, false);
        self.phase = (self.phase + self.increment).fract();
        Some(sample * self.envelope)
    }

    // Evaluate the 32-term carrier polynomial in four independent Horner chains.
    // The final rotations restore harmonics 1...32 to their original phases.
    fn full_band_carrier(&mut self, z: Complex) -> Complex {
        const { assert!(MAX_PARTIALS.is_multiple_of(4)) };
        let z2 = z.rotated(z);
        let z4 = z2.rotated(z2);
        let mut sums = [Complex::default(); 4];
        for group in self.partials.chunks_exact_mut(4).rev() {
            for (sum, partial) in sums.iter_mut().zip(group) {
                partial.output += partial.step;
                *sum = sum.rotated(z4) + partial.output;
            }
        }
        let even = sums[1] + sums[3].rotated(z2);
        let odd = sums[0] + sums[2].rotated(z2);
        (odd + even.rotated(z)).rotated(z)
    }

    pub fn spectrum(
        &mut self,
        circle: &UnitCircle,
        phase: f64,
        increment: f64,
        balance: f32,
        depth: f32,
        synced: bool,
    ) -> f32 {
        self.mod_phase = if synced {
            (phase * self.mod_ratio).fract()
        } else {
            (self.mod_phase + increment * self.mod_ratio).fract()
        };
        let fundamental = circle.at(phase);
        let limit = 0.46 / increment;
        let side_width = self.modulation_order as f64 * self.mod_ratio;
        // All components below the half-harmonic taper share one modulation kernel.
        let full_count = ((limit - side_width - 0.5).max(0.0) as usize).min(self.partial_count);
        let edge_count = ((limit + side_width).ceil() as usize).min(self.partial_count);
        let mut rotor = fundamental;
        let carrier = if full_count == MAX_PARTIALS {
            self.full_band_carrier(fundamental)
        } else {
            let mut sum = Complex::default();
            for partial in &mut self.partials[..full_count] {
                partial.output += partial.step;
                sum += partial.output.rotated(rotor);
                rotor = rotor.rotated(fundamental);
            }
            sum
        };

        let mut modulation = Complex::default();
        let mut sides = [(Complex::default(), Complex::default()); SIDEBAND_ORDER + 1];
        for (order, (upper_rotor, lower_rotor)) in
            sides[..=self.modulation_order].iter_mut().enumerate()
        {
            self.sidebands[order] += self.sideband_steps[order];
            let weight = self.sidebands[order];
            if order == 0 {
                modulation.re = weight;
                continue;
            }
            let side = circle.at((self.mod_phase * order as f64).fract());
            let upper = weight * (1.0 + balance);
            let lower = weight * (1.0 - balance) * if order.is_multiple_of(2) { 1.0 } else { -1.0 };
            modulation += Complex::new(side.re * (upper + lower), side.im * (upper - lower));
            if full_count < edge_count {
                *upper_rotor = side * upper;
                *lower_rotor = Complex::new(side.re, -side.im) * lower;
            }
        }
        let mut output = (carrier + (carrier.rotated(modulation) - carrier) * depth).re;
        let taper = |harmonic: f64| ((limit - harmonic.abs()) * 2.0).clamp(0.0, 1.0) as f32;
        for (edge, partial) in self.partials[full_count..edge_count].iter_mut().enumerate() {
            partial.output += partial.step;
            let component = partial.output.rotated(rotor);
            let harmonic = (full_count + edge + 1) as f64;
            output += component.re * taper(harmonic) * (1.0 + (self.sidebands[0] - 1.0) * depth);
            for (order, &(upper, lower)) in sides[1..=self.modulation_order].iter().enumerate() {
                let shift = (order + 1) as f64 * self.mod_ratio;
                output += depth
                    * (component.rotated(upper).re * taper(harmonic + shift)
                        + component.rotated(lower).re * taper(harmonic - shift));
            }
            rotor = rotor.rotated(fundamental);
        }
        // Keep inaudible partials in time so they re-enter smoothly on a downward bend.
        for partial in &mut self.partials[edge_count..self.partial_count] {
            partial.output += partial.step;
        }
        output
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formant_moves_harmonic_emphasis_and_preserves_the_fundamental() {
        let mut controls = crate::DEFAULTS;
        controls[9] = 0.5; // Saw has both even and odd harmonics.
        let original = SpectralField::new(&controls, 48_000.0);
        let mut shaped = SpectralField::new(&controls, 48_000.0);
        shaped.shape(1.0, 1.0, 1.0);

        assert_eq!(shaped.source[0].energy(), original.source[0].energy());
        let boost_at = |bin: usize| shaped.source[bin].energy() / original.source[bin].energy();
        assert!(boost_at(19) > boost_at(1));
        assert!((boost_at(19) - 9.0).abs() < 1e-5);
        assert_eq!(shaped.articulation, -1.0);
        shaped.shape(0.0, 0.5, 0.0);
        assert_eq!(shaped.articulation, 1.0);
    }

    #[test]
    fn full_band_sum_tracks_direct_complex_rotation() {
        let circle = UnitCircle::new();
        let mut voice = Voice::oscillator();
        for (bin, p) in voice.partials.iter_mut().enumerate() {
            let n = (bin + 1) as f32;
            p.output = Complex::new(n.sin() / n, n.cos() / n);
            p.step = Complex::new(0.0002 / n, -0.0001 / n);
        }
        let mut direct = voice;
        for sample in 0..1024 {
            let z = circle.at((sample as f64 * 0.137).fract());
            let mut rotor = z;
            let mut expected = Complex::default();
            for p in &mut direct.partials {
                p.output += p.step;
                expected += p.output.rotated(rotor);
                rotor = rotor.rotated(z);
            }
            let actual = voice.full_band_carrier(z);
            assert!((actual - expected).energy() < 1e-10);
        }
    }

    #[test]
    fn oscillator_tapers_each_sideband_at_its_own_frequency() {
        let circle = UnitCircle::new();
        let mut voice = Voice::oscillator();
        voice.mod_ratio = 1.0;
        voice.partials[6].output = Complex::new(1.0, 0.0);
        voice.sidebands = [1.0, 0.5, 0.0, 0.0];
        // At phase zero, isolate the seventh harmonic and its sixth/eighth sidebands.
        for limit in [7.0, 7.25, 7.5, 8.0, 8.25, 8.5, 12.0] {
            let sample = |voice: &mut Voice, balance, depth| {
                voice.spectrum(&circle, 0.0, 0.46 / limit, balance, depth, true)
            };
            let carrier = ((limit - 7.0) * 2.0_f64).clamp(0.0, 1.0) as f32;
            let upper = ((limit - 8.0) * 2.0_f64).clamp(0.0, 1.0) as f32;
            assert!((sample(&mut voice, 0.0, 0.0) - carrier).abs() < 1e-5);
            assert!((sample(&mut voice, 1.0, 1.0) - carrier - upper).abs() < 1e-5);
            assert!((sample(&mut voice, -1.0, 1.0) - carrier + 1.0).abs() < 1e-5);
        }
    }

    #[test]
    fn carriers_and_sidebands_fit_within_the_frequency_budget() {
        for sample_rate in [8_000.0, 44_100.0, 48_000.0, 192_000.0] {
            for note in 0..128 {
                let frequency = 440.0 * 2.0_f64.powf((note as f64 - 69.0) / 12.0);
                let voice = Voice::new(frequency / sample_rate);
                if voice.partial_count > 0 {
                    let top =
                        voice.partial_count as f64 + voice.modulation_order as f64 * MAX_MOD_RATIO;
                    assert!(top * voice.increment <= 0.46);
                }
            }
        }
    }
}
