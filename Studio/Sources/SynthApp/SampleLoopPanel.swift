import SwiftUI
import UniformTypeIdentifiers

struct SampleLoopPanel: View {
    @Binding var patch: SampleLoop?
    let changed: () -> Void
    @State private var choosing = false
    @State private var targeted = false
    @State private var loading = false
    @State private var failure: String?
    @State private var request = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "waveform")
                Text(patch?.audio.name ?? instrumentText("Sample oscillator", "サンプルオシレーター", "采样振荡器"))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if loading { ProgressView().controlSize(.small) }
                Button { choosing = true } label: { Image(systemName: "folder") }
                    .accessibilityLabel(instrumentText("Import audio", "音声を読み込む", "导入音频"))
                    .help(instrumentText("Open or drop an audio file", "音声ファイルを選択またはドロップ", "选择或拖入音频文件"))
                if patch != nil {
                    Button { request = UUID(); loading = false; patch = nil; changed() } label: { Image(systemName: "xmark.circle") }
                        .help(instrumentText("Remove the loaded sample", "読み込んだサンプルを外す", "移除已加载的采样"))
                        .accessibilityLabel(instrumentText("Remove sample", "サンプルを外す", "移除采样"))
                }
            }
            if let clip = patch {
                waveform(clip).frame(height: 54)
                    .background(InstrumentFinish.recess, in: RoundedRectangle(cornerRadius: 3))
                let gap = min(1, 2 / Double(clip.audio.frames.count))
                slider(instrumentText("Start", "開始", "起点"), value: Binding(get: { patch?.start ?? 0 }, set: { update(\.start, min($0, max(0, (patch?.end ?? 1) - gap))) }), display: seconds(clip.start, clip))
                slider(instrumentText("End", "終了", "终点"), value: Binding(get: { patch?.end ?? 1 }, set: { update(\.end, max($0, min(1, (patch?.start ?? 0) + gap))) }), display: seconds(clip.end, clip))
                slider(instrumentText("Level", "音量", "音量"), value: Binding(get: { (patch?.gain ?? 0) / 2 }, set: { update(\.gain, $0 * 2) }), display: clip.gain.formatted(.percent.precision(.fractionLength(0))))
                Stepper(value: Binding(get: { patch?.root ?? 60 }, set: { update(\.root, $0) }), in: 0...127) {
                    Text(instrumentText("Root (MIDI)", "原音キー (MIDI)", "原音键 (MIDI)") + "  " + String(clip.root))
                }
                .help(instrumentText("Set the MIDI note that plays the sample at its original pitch", "サンプルを原音の高さで鳴らすMIDIノートを指定", "指定以原始音高播放采样的 MIDI 音符"))
                HStack(spacing: 16) {
                    mode("repeat", instrumentText("Loop", "ループ", "循环"), \.looping, clip)
                    mode("backward.end", instrumentText("Reverse", "逆再生", "倒放"), \.reversed, clip)
                    mode("waveform.path", instrumentText("Loop crossfade", "ループのクロスフェード", "循环交叉淡化"), \.crossfade, clip)
                        .disabled(!clip.looping)
                }
            }
        }
        .font(.callout)
        .foregroundStyle(InstrumentFinish.ink)
        .tint(InstrumentFinish.amber)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(InstrumentFinish.metal, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(targeted ? InstrumentFinish.amber : InstrumentFinish.metalEdge, lineWidth: targeted ? 2 : 1).allowsHitTesting(false) }
        .padding(.horizontal, 16)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url): importURL(url)
            case .failure(let error): if (error as NSError).code != NSUserCancelledError { failure = error.localizedDescription }
            }
        }
        .onDrop(of: [UTType.fileURL.identifier, UTType.audio.identifier], isTargeted: $targeted) { providers in
            guard let provider = providers.first else { return false }
            let id = UUID()
            request = id
            loading = true
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    DispatchQueue.main.async {
                        guard request == id else { return }
                        if let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL { importURL(url) }
                        else { finish(.failure(error ?? SampleAudio.ImportError.format), id) }
                    }
                }
            } else {
                let audioType = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .audio) == true }
                provider.loadFileRepresentation(forTypeIdentifier: audioType ?? UTType.audio.identifier) { url, error in
                    let result = Result {
                        guard let url else { throw error ?? SampleAudio.ImportError.format }
                        return try SampleAudio.read(url)
                    }
                    DispatchQueue.main.async { finish(result, id) }
                }
            }
            return true
        }
        .alert(instrumentText("Audio import", "音声の読み込み", "音频导入"), isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func waveform(_ clip: SampleLoop) -> some View {
        Canvas { context, size in
            let peaks = clip.audio.peaks
            let dx = size.width / CGFloat(peaks.count)
            var path = Path()
            for (i, peak) in peaks.enumerated() {
                let x = (CGFloat(i) + 0.5) * dx
                let h = CGFloat(min(1, peak)) * size.height * 0.48
                path.move(to: CGPoint(x: x, y: size.height / 2 - h))
                path.addLine(to: CGPoint(x: x, y: size.height / 2 + h))
            }
            context.stroke(path, with: .color(.secondary), lineWidth: max(1, dx))
            let selected = CGRect(x: size.width * clip.start, y: 0, width: size.width * (clip.end - clip.start), height: size.height)
            context.fill(Path(selected), with: .color(InstrumentFinish.amber.opacity(0.17)))
            context.stroke(Path(selected), with: .color(InstrumentFinish.amber), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
    private func seconds(_ fraction: Double, _ clip: SampleLoop) -> String {
        (fraction * Double(clip.audio.frames.count) / clip.audio.rate).formatted(.number.precision(.fractionLength(3))) + " s"
    }
    private func slider(_ title: String, value: Binding<Double>, display: String) -> some View {
        HStack {
            Text(title).frame(minWidth: 42, alignment: .leading)
            Slider(value: value).accessibilityLabel(title).accessibilityValue(display)
                .help(title + " · " + display)
            Text(display).font(.caption.monospacedDigit()).frame(minWidth: 55, alignment: .trailing)
        }
    }
    private func mode(_ icon: String, _ title: String, _ key: WritableKeyPath<SampleLoop, Bool>, _ clip: SampleLoop) -> some View {
        Button { update(key, !clip[keyPath: key]) } label: { Image(systemName: icon).frame(minWidth: 32, minHeight: 28) }
            .foregroundStyle(clip[keyPath: key] ? InstrumentFinish.amber : InstrumentFinish.muted)
            .accessibilityLabel(title).accessibilityAddTraits(clip[keyPath: key] ? .isSelected : []).help(title)
    }
    private func update<T>(_ key: WritableKeyPath<SampleLoop, T>, _ value: T) {
        patch?[keyPath: key] = value
        changed()
    }
    private func importURL(_ url: URL) {
        let id = UUID()
        request = id
        loading = true
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try SampleAudio.read(url) } }.value
            finish(result, id)
        }
    }
    private func finish(_ result: Result<SampleAudio, Error>, _ id: UUID) {
        guard request == id else { return }
        loading = false
        switch result {
        case .success(let audio): patch = SampleLoop(audio: audio); changed()
        case .failure(SampleAudio.ImportError.length):
            failure = instrumentText("Use 2–5,760,000 audio frames (120 s at 48 kHz).", "2〜576万フレームの音声を選んでください（48 kHzで最大120秒）。", "请选择 2 至 576 万帧的音频（48 kHz 下最长 120 秒）。")
        case .failure(let error): failure = error.localizedDescription
        }
    }
}
