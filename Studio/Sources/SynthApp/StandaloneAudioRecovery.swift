import AVFoundation

/// Device changes stop AVAudioEngine asynchronously. Only standalone instruments own recovery.
@MainActor
final class StandaloneAudioRecovery {
    private var observers: [NSObjectProtocol] = []
    private var pending: Task<Void, Never>?
    private var interrupted = false
    var wantsPlayback = false {
        didSet { if !wantsPlayback { pending?.cancel() } }
    }

    init(engine: AVAudioEngine, suspend: @escaping @MainActor () -> Void,
         recover: @escaping @MainActor () -> Void) {
        let center = NotificationCenter.default
        // Never synchronously enter the main thread from an audio notification.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.resumeIfRequested(recover) }
        })
        #if os(iOS)
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            Task { @MainActor in
                guard let self else { return }
                if type == .began {
                    self.interrupted = true
                    self.pending?.cancel()
                    if self.wantsPlayback { suspend() }
                } else if type == .ended {
                    self.interrupted = false
                    if options.contains(.shouldResume) { self.resumeIfRequested(recover) }
                    else { self.wantsPlayback = false }
                }
            }
        })
        #endif
    }

    private func resumeIfRequested(_ recover: @MainActor () -> Void) {
        guard wantsPlayback, !interrupted else { return }
        pending?.cancel()
        recover()
    }

    func retry(_ recover: @escaping @MainActor () -> Void) {
        guard wantsPlayback, !interrupted else { return }
        pending?.cancel()
        pending = Task { @MainActor [weak self] in
            // Only wait if the new device was not ready on the first restart.
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self, self.wantsPlayback, !self.interrupted else { return }
            recover()
        }
    }

    deinit {
        pending?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
}
