// Fit to the H2/fundamental ratios in the Monologue hardware examples from
// Simionato & Fasciani, NeuralOSC (DAFx25), not a measured Prophet-5 profile.
// Four captures per shape: autoregressive_long{17,29,41,53}_tar.wav.
// Median H2/H1 across 100 ms Hann windows per capture, omitting both ends:
// saw    0.4882, 0.4873, 0.4948, 0.4730
// tri    0.0025, 0.0011, 0.0032, 0.0039
// square 0.0011, 0.0001, 0.0029, 0.0050
// Ratios specify magnitudes. Peak orientation and the signed card offsets are model choices.
// https://riccardovib.github.io/NeuralOSC_pages/  https://doi.org/10.5281/zenodo.15196138
enum AnalogOscillatorShape {
    // A square with duty 0.5 + d has |H2/H1| = |sin(pi*d)|.
    // The measured upper ratio was 0.005. Each card keeps its own signed trim.
    static let pulseTrim: Float = 0.0016

    @inline(__always) static func saw(ramp: Float) -> Float {
        // Slight curvature gives H2/H1 ~0.488 while retaining both edge levels
        // and the existing wrap correction. The ideal linear ramp gives 0.5.
        ramp + 0.055 * ramp * (1 - ramp * ramp)
    }

    @inline(__always) static func triangle(phase: Float) -> Float {
        // Model the triangle symmetry trim described in the Prophet-5 service
        // manual (SD411). For peak phase p, |H2/H1| = |cos(pi*p)| / 2.
        let peak: Float = 0.4982
        return phase < peak ? phase * (2 / peak) - 1 : (1 - phase) * (2 / (1 - peak)) - 1
    }
}
