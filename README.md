# SDS Studio

![SDS Studio on macOS](docs/images/sds-studio-macos.png)

SDSのスペクトル合成をOSC Aに組み込んだ、macOS・iPhone・iPad向けのシンセサイザーです。Synthのボイス構造、演奏パネル、音色メモリー、エフェクトパッチ、MIDI、AUv3をベースにしています。UIの主要な操作は英語、日本語、简体中文で表示します。

## サンプルオシレーター / Sample oscillator / 采样振荡器

- SYNTH画面のフォルダーボタンで音声を選ぶか、サンプルオシレーターにファイルをドロップします。波形を見ながら開始・終了と音量を調整し、原音を鳴らすMIDIキーを合わせてください。ループ、逆再生、ループ境界のクロスフェードを切り替えられます。音声と編集設定はプログラムとAUv3の状態に保存されます。
- Open audio with the folder button on the SYNTH tab or drop a file onto the sample oscillator. Set the trim points, level and root MIDI key. Switch between one-shot and loop playback, reverse the region, or crossfade the loop boundary. Program memory and AUv3 state include the audio and edits.
- 在 SYNTH 页点击文件夹按钮或将音频拖入采样振荡器。对照波形设置起点、终点、音量及原音 MIDI 键，可切换单次播放、循环、倒放及循环交叉淡化。音色存储和 AUv3 状态均保存音频及编辑设置。


## 音質改善ロードマップ / Sound quality roadmap / 音质改进路线图（2026-12-01）

- 🟢 [Done] **高音域の倍音と側帯波**。OSC AのRust音源で、帯域の上限に近い倍音と上下の側帯波に、それぞれの周波数に応じた減衰を適用。上側帯波が上限を越えても、その下にある倍音や下側帯波が一緒に消える問題を修正した。第7倍音とその上下の側帯波を分離した回帰テストで、上限を横切るときの振幅を検証。
  **Upper-register partials and sidebands.** The Rust OSC A now tapers each near-limit carrier and sideband at its own frequency. Its upper sideband can cross the limit while the carrier and lower sideband remain audible. A regression checks their individual gains across the boundary.
  **高音区分音与边带。** Rust OSC A 按各分量的实际频率分别衰减接近上限的载波与上下边带。上边带越过上限时，带内的载波和下边带可继续发声。回归测试逐项验证第七谐波及其上下边带跨越边界时的增益。
- 🟢 [Done] **高音域の比較用録音**。統合テストに `--violin-sweeps <出力先>` を渡すと、SDS OSC AだけでMIDIノート101を保持し、ピッチベンド、TIMBRE、DIFFUSIONを個別に往復させた音量合わせ済みのWAVを出力する。各スイープで同じ初期状態から開始し、256フレームごとのRMSも確認する。
  **High-note comparison renders.** Pass `--violin-sweeps <output-directory>` to the integration test to export level-matched WAVs for separate pitch-bend, TIMBRE and DIFFUSION sweeps on held MIDI note 101 with SDS OSC A isolated. Each sweep starts from the same patch and reports RMS statistics for 256-frame blocks.
  **高音对比录音。** 向集成测试传入 `--violin-sweeps <输出目录>`，保持 MIDI 音符 101，仅使用 SDS OSC A，分别导出弯音、TIMBRE 和 DIFFUSION 扫动的等电平 WAV。每次从同一音色开始，并报告每 256 帧的 RMS 统计。
  MIDIノート101の3スイープでは、新旧ともに1,152ブロック中、RMSが0.0001以下の区間はゼロ。約−28 dBFSに音量を揃えたWAVの最大サンプル差は2.1×10⁻⁷以下だった。旧版の比較には側帯波を個別に減衰させる前の処理だけを戻し、ほかの設定を揃えた。
  Neither renderer produced a block at or below 0.0001 RMS across 1,152 blocks. The maximum difference between WAV samples matched to about −28 dBFS was 2.1×10⁻⁷. The reference restored only the previous sideband limiting algorithm.
  新旧版本在 1,152 个缓冲块中均无 RMS 不超过 0.0001 的区段。约 −28 dBFS 的等电平 WAV 最大采样差为 2.1×10⁻⁷。对照版本只还原旧边带限幅算法。
- 🟢 [Done] **内部帯域上限を横切る比較**。`--violin-sweeps` は `band-edge.wav` も出力する。MIDIノート112を1オクターブ上げ、第15倍音と上側帯波が上向きベンドで上限を越える。新旧ともに384ブロック中、RMSが0.0001以下の区間はゼロ。約−28 dBFSに揃えた新旧の録音の差分は−71.76 dBFS RMSだった。
  **Internal band-edge render.** The export includes `band-edge.wav`, with MIDI note 112 transposed up an octave and bent until partial 15 and its upper sideband cross the limit. Neither renderer produced a quiet block out of 384. At about −28 dBFS RMS per clip, the difference was −71.76 dBFS RMS.
  **内部带宽边界对比。** 导出包括 `band-edge.wav`。将 MIDI 音符112升一个八度并上弯，让第15谐波及其上边带越过上限。新旧各384块均未出现静音区段。两段约−28 dBFS RMS，差分为−71.76 dBFS RMS。
- 🟢 [Done] **BALANCEの操作時の段差を軽減**。上下側帯波の重みをボイスごとに補間し、変更から約12 msで目標差の95%に達する。48 kHzと384 kHzで応答時間を検証した。
  **Smoothed BALANCE automation.** Each voice interpolates its sideband weights, reaching about 95% of the change in 12 ms. Tests cover 48 kHz and 384 kHz.
  **平滑 BALANCE 自动化。** 各声部对边带权重做平滑处理，约12毫秒达到变化量的95%。测试覆盖48和384 kHz。
- 🟠 [Next] **帯域上限付近の聴感確認**。出力した等音量の録音を聴き比べ、音色変化の滑らかさを評価する。
  **Band-edge listening check.** Compare the matched recordings by ear for timbral continuity.
  **带宽边界听感检查。** 试听等电平录音，评估音色变化的连续性。
- 🟢 [Done] **サンプルの移調**。両製品のサンプル再生に16タップの窓付きsinc補間を導入。再生速度に合わせて帯域を調整し、トリム外の音を読み込まずに正再生・逆再生・ループの継ぎ目を補間する。3・9・15 kHzを混ぜた同一素材を原音・+12・+24半音で比較。内部384 kHzで生成して同じフィルターで48 kHzに戻した参照音に対するRMS誤差は、線形補間の −23.0／−32.2／−52.9 dBFS から −82.9／−85.3／−90.2 dBFS に低下（正逆とも、丸め値）。
  **Sample transposition.** Both readers use a 16-tap windowed sinc with a speed-dependent cutoff and trim-aware edges. For the same 3/9/15 kHz mixture at root/+12/+24 semitones, RMS error against an analytic 384 kHz reference through the same 48 kHz decimator fell from −23.0/−32.2/−52.9 to about −82.9/−85.3/−90.2 dBFS in both directions.
  **采样移调。** 两款产品均使用 16 抽头加窗 sinc 插值，按播放速度调整带宽，边界仅使用裁剪范围内的采样。用同一段 3、9、15 kHz 混合音，以原调、升 12 和 24 半音播放，与经相同滤波降至 48 kHz 的 384 kHz 解析参考信号比较。正反向均方根误差均从 −23.0／−32.2／−52.9 降至约 −82.9／−85.3／−90.2 dBFS。
- 🟢 [Done] **サンプル＋SDSの64フレーム負荷**。共通サンプル補間とボイスの重複計算を削減。32倍音すべてが帯域内に収まる場合、Rust音源は4組に分けて同じ倍音和を評価する。Macの48 kHz実出力で、5音和音をDSP通過後にミュートして各5秒測定。順序を反転した新旧2比較で、サンプル単独のCPU時間の95パーセンタイルは 674→569 µs、600→570 µs。SDS併用では 963→935 µs、963→934 µs。各条件・各版7,460ブロックで処理期限超過・サンプル時刻欠落とも0。下記の統合テストに `--sample-cost` を渡すと、オフラインAUでも2条件の処理時間と発音を検査できる。
  **64-frame sample + SDS cost.** Optimized the shared sample reader and voice processing. When all 32 partials fit in band, the Rust oscillator evaluates the same harmonic sum in four groups. On Mac hardware output at 48 kHz, held five-note chords were muted after DSP. Two five-second comparisons with reversed run order gave sample-only p95 CPU times of 674→569 and 600→570 µs. With SDS, they were 963→935 and 963→934 µs. No deadline misses or timestamp gaps in 7,460 blocks per configuration and version. Pass `--sample-cost` to the integration test below to measure both conditions and check signal output in an offline AU.
  **64 帧采样叠加 SDS 的负载。** 优化共享采样插值与声部运算。32 个分音均在带内时，Rust 振荡器将同一谐波和分为四组求值。Mac 以 48 kHz 实际输出持续五音和弦，在 DSP 后静音。两轮各 5 秒并交换新旧顺序，纯采样每块 CPU 耗时的第 95 百分位分别从 674 降至 569 µs、从 600 降至 570 µs；叠加 SDS 时分别从 963 降至 935 µs、从 963 降至 934 µs。每种配置和版本各测 7,460 块，均无超时或时间戳缺口。运行下方集成测试时传入 `--sample-cost`，可在离线 AU 下测量两种配置并验证发声。
  新旧のサンプル読み出しを、2〜800フレームの5種類のトリム長、正逆、単発／ループ、クロスフェード設定、変化するピッチで比較。163,840サンプルすべてで読み出し位置が一致し、振幅差は最大 2.99×10⁻⁷ 未満。
  Compared 163,840 reader outputs across five trim lengths (2–800 frames), both directions, one-shot/loop, crossfade settings and changing pitch. Every read position matched and the maximum absolute sample difference was below 2.99×10⁻⁷.
  用 5 种裁剪长度（2–800 帧）、正反向、单次／循环、交叉淡化开关和变化的音高对比新旧读取器。163,840 次采样的读取位置全部一致，最大绝对振幅差低于 2.99×10⁻⁷。
- 🟢 [Done] **オフラインAUの期限超過を切り分け**。`--sample-cost` でレンダースレッドのCPU時間と経過時間を併測。48 kHz・64フレームで各750ブロック×2試行のうち、サンプル単独では経過時間が期限を109回超え、CPU時間の超過は0。SDS併用では経過時間が363回超え、そのうちCPU時間も期限を超えたのは1回。どちらも無音ブロックは0。
  **Offline AU timing.** `--sample-cost` measures elapsed and render-thread CPU time together. Across two 750-block trials at 48 kHz/64 frames, samples alone exceeded the elapsed budget 109 times, with zero CPU overruns. With SDS, 363 blocks exceeded the elapsed budget and one of those also exceeded the CPU budget. Neither configuration produced a silent block.
  **离线 AU 超时分析。** `--sample-cost` 同时测量实际经过时间与渲染线程 CPU 时间。48 kHz、64 帧下各测两轮 750 块：纯采样实际超时 109 次，CPU 超时 0 次；叠加 SDS 实际超时 363 次，其中 1 次 CPU 也超时。两种配置均无静音块。
- 🟢 [Done] **弦楽器・管楽器の立ち上がり**。SDSの `ATTACK NOISE` で、ベロシティに反応する約100 msの帯域ノイズをOSC Aの経路に加える。初期パッチと旧保存データの読み込み時はゼロ。バイオリンとフルートの弱奏・強奏で、起音への寄与と持続部での減衰を検証する。
  **Bowed and blown attacks.** `ATTACK NOISE` adds about 100 ms of velocity-sensitive, band-limited noise through OSC A. It defaults to zero for the initial patch and legacy saved patches. Tests check the onset contribution and decay into the sustain for soft and loud violin and flute notes.
  **弦乐与管乐的起音。** `ATTACK NOISE` 通过 OSC A 加入约 100 毫秒、随力度变化的带限噪声。初始音色和旧保存音色的默认值为零。测试覆盖小提琴和长笛的轻奏、强奏及持续段的衰减。
- 🟢 [Done] **弓弦・木管プリセットの起音**。弓弦4音色と木管5音色に個別の `ATTACK NOISE` 初期値を設定。和音ではボイスごとに独立したノイズを使う。旧保存データにこの項目がない場合はゼロを適用する。`--orchestra-attacks <出力先>` で、弱奏・強奏それぞれのノイズなし／初期設定の比較用WAVを同じゲインで出力する。
  **Bowed-string and woodwind preset attacks.** Four bowed-string and five woodwind presets use individual attack-noise amounts. Each voice has an independent noise stream for chords. Legacy saved patches without the setting load at zero. Use `--orchestra-attacks <output-directory>` to export paired WAVs at the same gain for each soft and loud attack.
  **弓弦与木管预设起音。** 四种弓弦和五种木管预设分别设定起音噪声量。和弦中的各声部使用独立噪声。旧保存音色缺少该设置时按零加载。使用 `--orchestra-attacks <输出目录>`，以相同增益导出轻奏和强奏的对比 WAV。
  9音色の弱奏・強奏を測定し、最後の100 msの差分RMSは全条件でゼロ。初めの100 msでは、強奏時の差分はノイズなしに対し−61〜−32 dB。コントラバスで最も小さく、ピッコロで最も大きかった。
  Measured all nine presets at two velocities. The final 100 ms had zero RMS difference in all cases. For loud attacks, the first 100 ms differed by −61 to −32 dB relative to the noise-off render, from double bass to piccolo.
  测量了九种预设的两种力度。所有条件下最后100毫秒的差分RMS均为零。强奏的前100毫秒相对关闭噪声的录音，差分为−61至−32 dB，低音提琴最小，短笛最大。
- 🟢 [Done] **低音域の起音を補正**。アタックノイズのハイパス周波数を発音時の鍵盤音高に合わせて100〜700 Hzに設定。コントラバスのMIDIノート45では、ノイズなしに対する最初の100 msの差分RMSが弱奏・強奏とも約13.3 dB増え、最後の100 msの差分はゼロだった。
  **Low-register attack correction.** The attack-noise high-pass follows note-on pitch between 100 and 700 Hz. On double bass MIDI note 45, the first 100 ms gained about 13.3 dB of noise-on versus noise-off difference at both velocities. The final 100 ms remained identical.
  **低音区起音修正。** 起音噪声的高通频率根据按键音高设定在100至700 Hz。低音提琴 MIDI 音符45在轻奏和强奏下，前100毫秒的噪声开关差分均增加约13.3 dB，最后100毫秒的差分仍为零。
- 🟠 [Next] **起音の聴感確認**。同じゲインの比較用WAVを使い、弓の擦れや息の量を音域ごとに聴き比べる。
  **Attack listening check.** Compare the paired renders in context across playing registers.
  **起音听感检查。** 使用同增益的成对录音，比较不同音域中的擦弦声和气息量。
- 🟢 [Done] **AUv3の時刻欠落への対応**。ホストのサンプル時刻が無効または非有限のとき、受信イベントは現在のバッファ位置で処理する。時刻フラグの有無にかかわらず、NaNの時刻でノートが現在のバッファから鳴ることを回帰テストで確認する。
  **Missing AUv3 sample clock.** If the host clock is unavailable or non-finite, events are handled at the current buffer position. The regression covers a NaN timestamp with and without the sample-time-valid flag.
  **AUv3 采样时钟缺失。** 当宿主时钟无效或非有限时，在当前缓冲位置处理事件。回归测试覆盖有无有效标志的 NaN 时间戳。
- 🟢 [Done] **30秒の和音・XY連続操作テスト**。`--sustained-morph` で5音を保持し、バイオリン・ヴィオラ・チェロを切り替えながらTIMBREとDIFFUSIONを動かす。48 kHz・256フレームで無音、処理期限超過、レンダースレッドのCPU時間を計測する。
  **30-second chord and XY regression.** Run `--sustained-morph` to hold five notes while switching violin, viola and cello and moving TIMBRE and DIFFUSION. It measures quiet blocks, elapsed deadline misses and render-thread CPU time at 48 kHz with 256-frame blocks.
  **30秒和弦与XY连续操作回归。** 使用 `--sustained-morph` 持续五音和弦，切换小提琴、中提琴和大提琴并调整TIMBRE与DIFFUSION。以48 kHz、256帧测量静音块、处理超时和渲染线程CPU时间。
  MacのオフラインAUテストでは5,625ブロック中、無音0、最小RMS 0.00634、経過時間の期限超過1,643、スレッドCPU時間の期限超過0。実機の出力欠落は別途測定する。
  The offline Mac AU test measured 5,625 blocks, zero quiet blocks, minimum RMS 0.00634, 1,643 elapsed-time misses and zero thread CPU misses. Device output gaps still require a hardware test.
  Mac离线AU测试共5,625块，静音0，最小RMS 0.00634，经过时间超时1,643次，线程CPU超时0。真机输出缺失需另行测量。
- 🟢 [Done] **負荷に応じた発音数制御**。音声コールバックの経過時間とレンダースレッドのCPU時間を併用する。CPUに余裕がある状態で経過時間だけが延びた場合は発音枠を維持し、両方に余裕が出るまで増枠を保留する。CPU負荷や締切への圧迫が続けば従来どおり発音枠を下げる。
  **Load-aware voice limit.** Use elapsed time and render-thread CPU time together. Late buffers with ample CPU headroom preserve the current voice limit and postpone increases. Sustained CPU or deadline pressure still reduces the limit.
  **按负载调整发音数。** 同时参考实际经过时间与渲染线程CPU时间。CPU有余量时，仅经过时间延长会保持当前发音上限并推迟扩容。持续的CPU压力或较小的截止时间余量仍会降低上限。
  制御ロジックのテストでは、CPUに余裕がある遅延が100回続いても16音を維持し、CPU過負荷時は5音まで縮小。30秒のMacオフラインAU再測定では、5,625ブロック中、無音0、CPU時間超過0、経過時間超過3,464。発音枠は初期値の5音で推移し、減枠はなかった。
  The controller test retained 16 voices across 100 late buffers with ample CPU headroom and dropped to five under CPU overload. The repeated Mac offline AU test recorded zero quiet blocks, zero CPU misses and 3,464 elapsed-time misses across 5,625 blocks. The limit stayed at its initial five voices.
  控制器测试中，CPU有余量的100次延迟保持16音，CPU过载时降至5音。Mac离线AU复测共5,625块，静音0、CPU超时0、经过时间超时3,464次。上限保持初始的5音。
- 🟢 [Done] **出力レベルとA-440の切替を平滑化**。マスター音量と基準音のゲインを4 msの時定数で補間し、消音時はゼロに収束させる。AUv3のバッファ途中に届く音量変更と、UIからの基準音のオン／オフをテストする。
  **Smoothed master gain and A-440.** Both gains use a 4 ms time constant and settle to exact zero when muted. Regression tests cover a mid-buffer AUv3 volume event and switching the tuning reference from the UI.
  **平滑主音量与A-440切换。** 两路增益采用4毫秒时间常数，静音后归零。回归测试覆盖缓冲块中途的AUv3音量事件及界面切换基准音。
- 🟢 [Done] **AUv3マスター音量のランプ**。ホストが指定する開始位置とフレーム数でゲインを線形補間する。バッファをまたぐフェードと、途中で別のランプへ切り替える場合をテストする。ホストのサンプル時刻が無効でも、相対オフセット付きイベントは指定位置で適用する。
  **AUv3 master-volume ramps.** Interpolate gain at the start offset and duration requested by the host. Tests cover fades crossing a buffer boundary and replacing a ramp in flight. Relative event offsets also work when the host sample clock is unavailable.
  **AUv3主音量渐变。** 按宿主指定的开始位置和帧数线性调整增益。测试覆盖跨缓冲渐变及中途替换渐变。宿主采样时钟无效时仍按相对偏移执行事件。
- ⭕️ [Pending] **実機での演奏確認**。iPhone・iPadの実機で、スタンドアロンとDAW内のAUv3それぞれで弦楽器プリセットを切り替え、和音を30秒保持しながらXYパッドを動かす。持続中の意図しない無音区間とバッファ期限超過を記録する。
  **Device playback.** On physical iPhone and iPad, switch string presets and move the XY pad while holding a chord for 30 seconds in standalone and DAW-hosted AUv3. Record unexpected silent intervals and buffer deadline misses.
  **真机演奏。** 在 iPhone 和 iPad 真机的独立应用及 DAW 内的 AUv3 中切换弦乐预设，持续按住和弦 30 秒并移动 XY 控制板，记录意外静音区间和缓冲超时次数。

## 起動

[Spectral.xcodeproj](Spectral.xcodeproj) をXcodeで開き、Macでは **Spectral-macOS**、iPhone・iPadでは **Spectral** を選んで実行します。実機ではアプリとAUv3の署名チームを設定してください。

ネイティブDSPはRustで、Xcodeのビルド時にコンパイルします。iOS向けターゲットは `rustup target add aarch64-apple-ios aarch64-apple-ios-sim`、Intel Mac向けは `rustup target add x86_64-apple-darwin` で追加できます。

## インターフェイスのモーション

[Anime.js 5.0.0](https://github.com/juliangarnier/anime/releases/tag/v5.0.0) をアプリとAUv3に同梱しています。JavaScriptCoreで生成した補間曲線をSwiftUIで再生し、システムの「視差効果を減らす」設定に従います。同梱ファイルとMITライセンスは [Studio/Resources/AnimeJS](Studio/Resources/AnimeJS) にあります。

## 音づくり

上部のディスプレイには、フィルター・エフェクト・マスター音量を通った左右チャンネルの実波形が表示されます。SYNTH・FX・PATCHの各画面から確認できます。

1. **OSCILLATOR A**の下部にある**SDS**ブロックで、**TIMBRE**ノブを上下にドラッグします。サイン、奇数倍音、ノコギリ、メタル、ブルームの間を連続的にモーフできます。
2. **BLEND**で従来波形とSDSを混ぜます。100%でOSC AはSDSのみです。SDSブロックの残りのノブで変調指数、スペクトル傾斜、側帯波バランス、拡散、移流、倍音結合、位相の揺らぎを調整します。ノブはダブルクリックまたはダブルタップで初期値に戻せます。
3. **Mixer**でOSC Bやノイズを重ねます。**Poly-Mod**ではOSC BやフィルターEGでOSC Aのピッチ、側帯波深度、フィルターを変調できます。OSC AのPWMルートは、従来波形に対してはパルス幅、SDSに対しては側帯波深度を変調します。
4. フィルターと音量のADSRを独立に調整し、**FX**と**Patch**でエフェクトを設定・接続します。

SDSは最大32個の倍音を個別の複素振幅として更新し、上下3次までの側帯波を重ねます。オシレーターのピッチと同期はSynthのボイス側が管理します。Rust側ではスロットごとにスペクトルの履歴を保持し、音量エンベロープと最終ミックスはSynthの経路で処理します。

プログラムとAUv3の状態にはSDSの設定も保存されます。AUv3ではアドレス300〜312がSDS用です。StudioのAUv3コンポーネントは `aumu / SDS2 / SpDy` です。従来の `SDS1` を参照するDAWプロジェクトではStudioインスタンスへの差し替えが必要です。

### XYパッド / XY pad / XY 控制板

- OSC AのSDSブロックでは、XYパッドを横に動かすと **TIMBRE**、縦に動かすと **DIFFUSION** が変わります。両軸はノブと連動し、その値は音色メモリーとAUv3の状態に保存されます。VoiceOverでは軸ごとに調整できます。
- The XY pad in OSC A controls **TIMBRE** horizontally and **DIFFUSION** vertically. Both axes track the dials and persist in program memory and AUv3 state. VoiceOver can adjust each axis.
- OSC A 的 XY 控制板横向调节 **TIMBRE**，纵向调节 **DIFFUSION**。两轴与旋钮联动，并保存到音色存储和 AUv3 状态中。VoiceOver 可分别调节两轴。

### 倍音の形と時間変化 / Harmonic shaping / 谐波塑形

- **FORMANT** は倍音の山の強さ、**CENTER** はその中心（基音の2〜20倍）を調整します。**CONTOUR** は左で発音後に倍音が減衰し、右で持続中に倍音が膨らみます。FORMANTを0、CONTOURを中央にすると従来の音色になります。
- **FORMANT** boosts a band of harmonics. **CENTER** moves its peak from 2× to 20× the fundamental. Turn **CONTOUR** left for harmonics that decay after the attack, or right for harmonics that bloom during the note. FORMANT at zero and CONTOUR at center preserve the original sound.
- **FORMANT** 调整谐波峰值的强度，**CENTER** 将峰值位置设为基频的 2 至 20 倍。**CONTOUR** 向左让谐波在起音后衰减，向右让谐波在持续发音时渐强。FORMANT 归零且 CONTOUR 居中时保留原音色。

シンセサイザーのプリセットに **Formant Pad** と **Glass Pluck** を追加しました。
**Formant Pad** and **Glass Pluck** are available under Synthesizers.
在「合成器」分类中可选择 **Formant Pad** 和 **Glass Pluck**。

## Prophet-5 Rev.2と同時発音数

参照元のSynthと同じRev.2風の4段ローパスフィルターと、立ち上がりが直線に近いフィルターエンベロープを搭載しています。レゾナンスを上げたときも低域が残りやすい設計です。プリセットメニューの **シンセサイザー → Prophet-5 Rev.2** では、2基のノコギリ波を使った参照元の音色を呼び出せます。OSC Aの **BLEND** でSDSを混ぜられます。

リアルタイム演奏は5音から始まり、発音枠を使い切った状態でCPUに余裕が続くと最大16音まで増えます。音声バッファの処理が締切に近づく状態が続くと、5音を下限に減らします。AUv3のオフライン書き出しでは最大16音を使います。

## 音色を調整するブロック / Sound controls by block / 音色控制模块

| ブロック / Block / 模块 | コントロール / Controls / 控件 |
| --- | --- |
| オシレーター A / Oscillator A / 振荡器 A | OSC COLOR |
| ミキサー / Mixer / 混音器 | SUB, MIX DRIVE |
| フィルター / Filter / 滤波器 | MOTION, RATE, LADDER, DRIVE, FEEDBACK, 6–24 dB/oct |
| 演奏設定 / Performance / 演奏设置 | AUTO PAN |

フィルターの **RATE** は **MOTION** と **AUTO PAN** の共通速度です。

The filter's **RATE** controls both **MOTION** and **AUTO PAN**.

滤波器的 **RATE** 同时控制 **MOTION** 和 **AUTO PAN** 的速率。

## 楽器プリセット

SYNTH・FX・PATCHのナビゲーション右端にある音符アイコンから、楽器プリセットを選べます。弦楽器、木管楽器、金管楽器、打楽器、鍵盤楽器に分かれています。音色はSDS Studioの合成パラメーターで作成しています。

## 検証

```sh
cargo test --release --offline --locked --manifest-path NativeEngine/Cargo.toml
cargo build --release --offline --locked --manifest-path NativeEngine/Cargo.toml
xcrun swiftc -O -import-objc-header NativeEngine/SpectralDSP.h \
  -L NativeEngine/target/release -lspectral_dsp \
  Studio/Sources/SynthApp/{SampleLoop,AnalogOscillatorShape,ProphetCore,Rev3Parameters,InstrumentPreset,InstrumentText,SynthAUControls,EffectsGraph,EffectsDSP,MIDIInputState,HostedSynthAudioUnit,SpectralOscillator,OutputScope}.swift \
  Studio/Tests/SpectralIntegration.swift -o /tmp/sds-studio-integration
/tmp/sds-studio-integration
```
