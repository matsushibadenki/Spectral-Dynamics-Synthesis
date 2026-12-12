# Synth と SDS Studio の共同開発 / Shared development with Synth / 与 Synth 共同开发

- `Studio/Sources/SynthApp` の `StandaloneAudioRecovery.swift`、`SampleLoop.swift`、`SampleLoopPanel.swift`、`AnalogOscillatorShape.swift`、`MIDIInputState.swift` と `MasterVolumeControl.swift` は Synth の原本から取り込む。共通の修正は Synth 側で行い、Synth の `scripts/sync-shared-sources.sh --sync` と `--check` を使う。各リポジトリは単独でビルドできる。
- SDS Studio の Rust DSP、TIMBRE モーフ、出力波形表示、AUv3 の SDS2 識別子と保存状態の互換性を維持する。Synth 側の変更を移すときは、差分を確認し、両製品で共有できる処理と SDS 固有の接続部分を見極める。

- Import `StandaloneAudioRecovery.swift`, `SampleLoop.swift`, `SampleLoopPanel.swift`, `AnalogOscillatorShape.swift`, `MIDIInputState.swift` and `MasterVolumeControl.swift` from Synth. Make shared fixes in Synth and use its `scripts/sync-shared-sources.sh` with `--sync` and `--check`. Both repositories build independently.
- Preserve SDS Studio’s Rust DSP, TIMBRE morphing, output scope, SDS2 AUv3 identity, and saved-state compatibility. Review Synth changes for SDS-specific dependencies before porting them.

- 从 Synth 导入 `StandaloneAudioRecovery.swift`、`SampleLoop.swift`、`SampleLoopPanel.swift`、`AnalogOscillatorShape.swift`、`MIDIInputState.swift` 和 `MasterVolumeControl.swift`。共享修复在 Synth 中完成，再使用其 `scripts/sync-shared-sources.sh` 执行 `--sync` 和 `--check`。两个仓库均可独立构建。
- 保留 SDS Studio 的 Rust DSP、TIMBRE 渐变、输出波形显示、SDS2 AUv3 标识和状态兼容性。移植 Synth 的改动前，检查 SDS 专属依赖。
