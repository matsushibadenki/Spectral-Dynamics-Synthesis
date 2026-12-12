import JavaScriptCore
import SwiftUI

private final class StudioMotionBundleToken {}

enum StudioMotion: String {
    case reveal, press, release, settle, keyPress, preset

    private static let curves: [String: [Double]] = {
        let bundle = Bundle(for: StudioMotionBundleToken.self)
        guard let context = JSContext() else { return [:] }
        // JavaScriptCore supplies no browser clock or timer globals.
        context.evaluateScript("""
            globalThis.performance = { now: () => 0 };
            globalThis.setTimeout = () => { throw new Error('Unexpected animation timer'); };
            globalThis.clearTimeout = () => {};
            """)
        for file in ["anime-5.0.0.umd.min", "studio-motion"] {
            guard let url = bundle.url(forResource: file, withExtension: "js", subdirectory: "AnimeJS"),
                  let source = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
            context.evaluateScript(source, withSourceURL: url)
            guard context.exception == nil else { return [:] }
        }
        return context.objectForKeyedSubscript("studioMotion")?.toDictionary() as? [String: [Double]] ?? [:]
    }()

    private static let validCurves = curves.filter { _, samples in
        samples.count > 1 && samples.first == 0 && samples.last == 1 && samples.allSatisfy(\.isFinite)
    }

    func animation(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        let duration: Double
        switch self {
        case .reveal: duration = 0.24
        case .press: duration = 0.09
        case .release: duration = 0.22
        case .settle: duration = 0.16
        case .keyPress: duration = 0.045
        case .preset: duration = 0.36
        }
        if let curve = Self.validCurves[rawValue] {
            return Animation(SampledMotion(duration: duration, curve: curve))
        }
        return .easeOut(duration: duration)
    }

    static let panelTransition = AnyTransition.asymmetric(
        insertion: .offset(y: 8).combined(with: .opacity),
        removal: .opacity
    )
}

private struct SampledMotion: CustomAnimation {
    let duration: Double
    let curve: [Double]

    func animate<V: VectorArithmetic>(value: V, time: Double, context: inout AnimationContext<V>) -> V? {
        guard time < duration else { return nil }
        let position = max(0, time) / duration * Double(curve.count - 1)
        let index = min(curve.count - 2, Int(position))
        let fraction = position - Double(index)
        return value.scaled(by: curve[index] + (curve[index + 1] - curve[index]) * fraction)
    }
}

extension View {
    func studioMotion<Value: Equatable>(_ motion: StudioMotion, value: Value) -> some View {
        modifier(StudioMotionModifier(motion: motion, value: value))
    }
}

private struct StudioMotionModifier<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let motion: StudioMotion
    let value: Value

    func body(content: Content) -> some View {
        content.animation(motion.animation(reduced: reduceMotion), value: value)
    }
}
