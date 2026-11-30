# Analysis metrics: what mpR measures, with what, and how well

A reference for the analysis pipeline. It lists every measurement, what produces it, where it is stored, whether the
planner uses it, and what checking it against labels showed. For the architecture see `ARCHITECTURE.md` §2; for the
plugin contract see `docs/PLUGINS.md`.

Analysis version 4, `analyzeR` plugin 2.0.0 (`id: "analyzer"`). Recorded on the development Mac (M5 Max class, macOS 27.2) on
2026-11-25. The M3 8 GB qualification run has not been done.

## Installed runtime

- **Main app (`mpR.app`)**: Pure native Swift (zero bundled Python runtime or models). Reads and atomically writes ID3v2.3/v2.4 frames and POPM ratings via `NativeID3Tagger`.
- **`analyzeR` plugin** (content-addressed Python 3.12 env in `_store/envs/<sha256>`): onnxruntime 1.32.0, numpy 2.5.5, numba 0.68.1, librosa 1.0.1,
  soundfile 0.14.0, soxr 1.1.0, pyloudnorm 0.2.0, scipy 1.18.1, torch 2.15.0, beat-this 1.1.0, tokenizers 0.23.3, mutagen 1.47.0.
- **Weights**, cached in `_store/blobs/<sha256>` and APFS-cloned into `analyzer/data/`: 19 Essentia ONNX files (Discogs-EffNet backbone plus 18 heads, 19 `.onnx` + `.json` pairs),
  Beat This! `final0`, S-KEY (`skey.onnx`), and the DCLAP audio/text ONNX + RoBERTa tokenizer pack, each verified against a pinned size and SHA-256. Licences: CC BY-NC-SA 4.0, MIT, and AGPL-3.0.

### ONNX Runtime execution policy (Apple Silicon)

All ONNX models in `analyzeR` share one canonical session factory (`Resources/plugins/analyzer/src/sessions.py`). Every session runs with `ORT_ENABLE_ALL`, `ORT_SEQUENTIAL`, `inter_op_num_threads = 1`, thread spinning disabled (`session.intra_op.allow_spinning = 0`, `session.inter_op.allow_spinning = 0`), `session.dynamic_block_base = 4`, error-only logs (`set_default_logger_severity(3)`), contiguous `float32` inputs, and `intra_op_num_threads = max(1, perf_cores // workers)` (`sysctl -n hw.perflevel0.physicalcpu`) so worker threads never oversubscribe physical performance cores.

| Model | Execution provider | Shape / chunk policy | Measured single-track warm (M5 Max, ORT 1.32.0) | Real-audio parity vs CPU FP32 |
|---|---|---|---|---|
| `discogs-effnet-bsdynamic-1` (18 MB CNN) | `CoreMLExecutionProvider` (`NeuralNetwork`, `CPUAndNeuralEngine`, `RequireStaticInputShapes=1`) | Static `batch_size = 16` padded/sliced; CPU fallback chunks at `64` | **43.4 ms** vs 545.9 ms CPU (**12.6× faster**); cold compile 1.59 s once, cache-hit load **28.1 ms** | Embeds cos min **0.999758** (mean 0.999929), mean track vector **0.999943**, styles cos min **0.999029**, max 16-head mean-prob diff **0.0070** |
| 18 EffNet MLP heads (514 KB–2.7 MB each) | `CPUExecutionProvider` (strict) | Dynamic chunks of `256` embeddings | Sub-millisecond per head | Exact reference (FP32) |
| `model_epoch_36` (DCLAP audio, 22 MB) | `CoreMLExecutionProvider` (`MLProgram`, `CPUAndNeuralEngine`, `RequireStaticInputShapes=1`) | Static `s35 = 1001` (10 s window); 45 partitions run on CoreML BNNS/AMX FP32 (`NeuralNetwork` rejected: 725 ms due to partition ping-pong) | **439.4 ms** vs 490.5 ms CPU (36 windows); cache-hit load 457.9 ms | Embeds cos min **1.000000** (`max_abs = 0.000000`) |
| `clap_text_model` (DCLAP RoBERTa text tower) | `CPUExecutionProvider` (strict) | Dynamic batch × 77 tokens | Lazy on `embed.text` | Exact reference (FP32) |

CoreML caches are isolated by ORT version and shape bucket under `<data>/cache/coreml/ort-<ver>/<bucket>/` with a POSIX `flock` compile lock across workers. `MLComputeUnits` is strictly `CPUAndNeuralEngine` (never `ALL`) so CoreML never contends with Beat This! PyTorch MPS on the GPU. Environment overrides: `MPR_ORT_PROVIDER=cpu` (force pure CPU), `MPR_ORT_THREADS=<n>`, `MPR_ORT_PROFILE_DIR=<dir>` (Perfetto JSON traces flushed on shutdown), and `MPR_ORT_PROFILE_COMPUTE_PLAN=1`.

**4-worker steady-state ONNX throughput** (12 × 3-min tracks = 180 EffNet patches + 16 heads + 36 DCLAP windows per track, Apple M5 Max, 6 P-cores / 12 E-cores / 128 GB RAM, ORT 1.32.0):
- Previous CPU baseline (`intra=2`, spinning on, `chunk=256`): **3.53 s** (`3.40 trk/s`, `p50=1169 ms`, `p95=1188 ms`)
- New hybrid ANE + CoreML (`intra=1`, spinning off, `dynamic_block_base=4`, `EffNet NN b=16`, `DCLAP MLProgram`): **2.21 s** (`5.44 trk/s`, `p50=711 ms`, `p95=794 ms`, **1.60× faster** while halving CPU thread demand).
- **Pending:** Base M3 (4 P-cores, 8 GB RAM) qualification run has not been executed yet.

## Labels used for checking

"Checked" below means compared with one of these:

- **Generator comments:** the BPM and key stated in `TXXX:GEN_STYLE` or `comments`. `TBPM` and `TKEY` are not used,
  because mpR writes those itself.
- **Reference app:** another analysis app's values on benchmark songs recorded during pipeline evaluation.

Numbers recorded against those labels in the version 3 pipeline are kept below only where the method behind them is still
in use. Most are not: the tempo rule, the key frontend and the mood source all changed in version 4, so their old scores
say nothing about the new pipeline.

## Storage: which database holds what

| Data | Where |
|---|---|
| Scalar measurements (every row of the tables below that is a single number or word) | `library.sqlite`, table `analysis_summary`, one row per audio revision |
| Mood, style and instrument labels with score and rank | `library.sqlite`, table `asset_tag` (facet, tag, score, rank, source); a `user` row survives reanalysis |
| EffNet and DCLAP vectors, beat and downbeat times, cue JSON, fingerprint, vocal/energy/sub-bass curves, full head scores | `analysis.sqlite`, one row per `(audio_rev, analysis_version)` |
| Per-second series and cues the planner walks (derived from the same result) | `analysis.sqlite`, `detail` column |

Both databases are WAL with `synchronous=NORMAL`. Everything is keyed to the SHA-256 of the audio payload, so a tag-only
edit changes nothing.

## File, identity and tags

| Metric | Produced by | Planner uses it |
|---|---|---|
| Duration, sample rate, channels, codec, bitrate | Swift `Indexer` (audio header) | Duration, rate, frames |
| Audio revision (identity) | Swift CryptoKit SHA-256 of the audio payload; MP3 skips the ID3 tags | Keys all stored analysis |
| Tags: genre, comment, `GEN_STYLE`, ratings, SongBench scores | Pure-Swift `NativeID3Tagger` (`Sources/Storage/NativeID3Tagger.swift`) & `Indexer` | Genre, comment text and user rating / SongBench `qualityScore` |
| Tag write-back: BPM, key, genre, mood, and every `TXXX:MPR_*` measurement | `analyzeR` (`tag_writer.py`, atomic ID3v2.4) + pure-Swift `NativeID3Tagger` / `TagService` retry queue | — |

## Decode and level

| Metric | Method | Verified? |
|---|---|---|
| Decode | Once per file in the CPU worker (plus mono read in the parent Beat This! lane): soundfile (libsndfile) for WAV, AIFF, CAF, FLAC, MP3; macOS `afconvert` for M4A and AAC; librosa only if both fail | Legacy `Tests/Formats` currently prints `SKIP` after analysis moved out of `worker/analyze.py`; plugin format test pending |
| Analysis copies | soxr in memory: mono 44.1, 22.05, 16 and 48 kHz from a single decode | One decode per track, asserted by the plugin's own timing counters (`decode_runs`) |
| Integrated loudness (LUFS) | pyloudnorm, BS.1770 | Not against a reference meter |
| Loudness range (LRA) | pyloudnorm on 3 s blocks, mpR's percentile rule | No |
| Body loudness (`lufs_body_p90`) | 90th percentile of the 3 s blocks | No |
| True peak | 4× soxr resample of short windows around samples above −3 dBFS | No |
| Sample peak, clipped samples | numpy | No |
| Leading and trailing silence | numpy, RMS in 50 ms windows, −60 dBFS | Yes: the planner's default entry and exit |
| Ending kind (fade, abrupt, resolved, unknown) | mpR's rules on the last 12 audible seconds | Yes: transition choice |
| Intro kind (hard beat, build, pad, ambient, vocal pickup) | mpR's rules on the first 12 s | Shown in the inspector |

## Rhythm

| Metric | Method | Planner uses it | Verified? |
|---|---|---|---|
| Beats, downbeats | Beat This! `final0`, in its own process, on MPS (CPU fallback), DBN post-processor off | Yes: beatmatching | No listening check |
| BPM | Energy-weighted median inter-beat interval of those beats, folded into 75–150 | Yes | Not yet against the 162 labelled tracks the version 3 slope rule was scored on |
| BPM confidence | Share of intervals within 2% of the median | Yes: `bpmConfident` at 0.5 and above | No |
| Grid stability | `1 − std(ibi)/mean(ibi)` on the reported grid | Yes | No |
| Meter | Modal spacing between downbeats on the reported grid, reported only for 2, 3, 4, 6, 8 or 12 with at least half the spans agreeing | Yes: bar length | Conservative on purpose; on three test tracks the raw spacing gave 8, 1 and 1 beats, so two report no meter |
| Danceability, DFA | Streich and Herrera detrended fluctuation analysis on the 44.1 kHz copy, Numba, ÷4 | No | **Not verified**: the reference app's three values (0.28, 0.29, 0.28) have not yet been reproduced with this implementation |
| Danceability, model | Mean `danceable` probability of the Essentia head | No | No |

The version 3 tempo check (91 of 162 labels within 4%, least-squares slope) does not carry over: the plugin reports the
energy-weighted median interval instead, and that rule has not been scored against the labels.

## Harmony

| Metric | Method | Planner uses it | Verified? |
|---|---|---|---|
| Key, scale, Camelot | Deezer S-KEY (`skey.onnx`, harmonic VQT + ChromaNet ConvNeXt over 24 major/minor classes, de-softmaxed probabilities; Krumhansl `chroma_cqt` fallback) | Yes | **Verified on 174 labelled tracks**: 140/174 (80.5%) exact key match, 30/174 (17.2%) relative major/minor, 171/174 (98.3%) within 1 Camelot step (vs 102/174 = 58.6% exact for Krumhansl), at 561 ms median CPU (11.4× faster than full-track HPSS + `chroma_cqt`) |
| Key confidence | Far-key margin ≥ 0.05, winning probability (`key_correlation`) ≥ 0.4, `tonal_prob` ≥ 0.5 | Yes: decides whether the key is trusted | Yes: 220/226 library revisions pass after fixing the inverted `tonal_atonal` column |
| Tonality | Mean tonal probability of the Essentia `tonal_atonal` head (column 0 of the exported ONNX graph); forces `key_confident` false when atonal | Through key confidence | Verified on synthetic C-major triad (`0.996`) and library tracks |
| Tuning (cents, reference Hz) | librosa `estimate_tuning` on precomputed STFT magnitude (`hop_length=8192`) | No | Within 1 Hz on the 3 reference tracks (10.7 ms/track) |

**Local keys and passage vectors are gone.** Both were computed in version 3 and nothing read them.

## Timbre, energy and structure

| Metric | Method | Planner uses it |
|---|---|---|
| Per-second energy curve | 0.35 × loudness (−34 to −8 dB) + 0.25 × onset drive (÷8) + 0.25 × onset rate (÷6) + 0.15 × spectral centroid (÷4500 Hz) | Yes: calibrated on library-wide p05–p95 bounds (`EnergyScale`) for both the planner arc and UI energy meters |
| Per-second sub-bass curve | 4th-order low-pass at 120 Hz, RMS | No (stored for future use) |
| Sections, entry and exit cues | Banded MFCC and chroma diagonal novelty, `find_peaks`, downbeat snapping | Yes: the best 3 entry and 3 exit cues |
| Fingerprint | `chroma_cens` chroma-delta bits | Yes: groups takes of the same song |
| Energy band, dance band | Derived buckets at 0.35 and 0.6 | Via grouping and filters |

None of these is checked against labels.

## Mood, style, instruments, vocals

| Metric | Method | Planner uses it | Verified? |
|---|---|---|---|
| 400 Discogs `Genre---Style` probabilities | Discogs-EffNet `PartitionedCall:0`, one pass per track | **Yes**: `TrackBuilder` supplements `genreWeak` from `primary_genre`, `primary_style`, and `asset_tag` `style`/`genre`/`mtt` rows when file tags lack an explicit genre; also displayed in Inspector | No |
| 87 Jamendo genre labels | `mtg_jamendo_genre-discogs-effnet-1` head (`facet="genre"`, `TXXX:MPR_JAMENDO_GENRES`) | **Yes**: supplements `genreWeak` in `TrackBuilder` and displayed in Inspector (`Measured tags` ▸ `Genre`, ~0.12 ms/track) | No |
| 50 MagnaTagATune tags | `mtt-discogs-effnet-1` head (`facet="mtt"`, `TXXX:MPR_MTT_TAGS`) | **Yes**: supplements `genreWeak` in `TrackBuilder` and displayed in Inspector (`Measured tags` ▸ `Mtt`, ~0.09 ms/track) | No |
| 56 mood/theme labels | `mtg_jamendo_moodtheme` head | **Yes**: loaded by `Store.loadAssets()` into `Measures.vibe` and displayed in Inspector | No |
| Five mood heads + derived descriptors | aggressive, happy, party, relaxed, sad heads + `MoodDescriptor.enrich` (`bright`, `warm`, `driving`, `ambient`, `tense`, `dreamy`) | **Yes**: `Store.loadAssets()` enriches all 11 planner mood descriptors using max-merge without overwriting stronger head/tag signals | No |
| 40 instruments | `mtg_jamendo_instrument` head | Stored in `asset_tag` and displayed in Inspector (`Measured tags`); not yet consumed by planner | No |
| Acoustic and electronic texture | `mood_acoustic`, `mood_electronic` heads | Stored (`texture_bucket`, `acoustic_prob`, `electronic_prob`), displayed in Library & Inspector; feeds `MoodDescriptor.enrich` (`warm`) | No |
| Timbre brightness | `timbre` head | Stored (`timbre_bucket`, `timbre_bright_prob`), displayed in Library & Inspector; feeds `MoodDescriptor.enrich` (`bright`, `warm`) | No |
| Vocal presence & curve | `voice_instrumental` per patch (`vocal_curve_f16`, `vocal_class`, `first_vocal_sec`, `last_vocal_sec`) | **Yes**: `vocalSeries` + `firstVocalSec`/`lastVocalSec` drive `Transitions.choose`, `SetSpec.resolve` parses vocal preferences, and `Planner.vocalCost` scores tracks | No |
| Vocal gender | `gender` head, gated to patches with voice ≥ 0.55; both ≥ 0.6 on a quarter of them is `duet` | Stored and displayed in Library & Inspector; not yet consumed by planner | No |
| Approachability, engagement | Regression heads | Stored and displayed in Inspector; not yet consumed by planner | No |
| Sound similarity | DCLAP, 10 s windows every 5 s | **Yes**: `Store.embedding` reads `analysis.sqlite:dclap_windows_f16` (falling back to legacy `sound_embedding`), and `SoundScorer` embeds queries via `analyzeR`'s `embed.text` RPC, wired into `Genre.fit` | Earlier max-window scoring found trance and ambient and missed techno; mean pooling not yet wired |
| SongBench quality (optional plugin) | torch + MuQ in the plugin's own environment | **Yes**: `TrackBuilder` reads `Measures` / `SB_SCORE_OVERALL` into `PlanningTrack.qualityScore` | — |

**The label cutoffs are a guess.** `MOOD_THRESHOLDS`, `STYLE_THRESHOLD` (0.15) and `INSTRUMENT_THRESHOLD` (0.35) in
`src/effnet.py` were chosen because a flat 0.5 puts most of a dance library in `energetic`. They are not fitted to any
labelled set. A facet keeps at most five tags, and a track with nothing above its cutoff keeps its strongest label.

## Library columns: where each value comes from

Each column's text comes from `ColumnValues.text` (`Sources/Library/ColumnValues.swift`) and its sortable number from
`ColumnValues.number`. "Tag keys" are tried in order; the first one present wins. Analysis columns read the asset's
`measures`, which is valid only for the current audio revision, and show "—" until the file is analysed.

### From the file and the indexer

| Column | Field | Produced by |
|---|---|---|
| File name | last path component of the first location | Indexer, from the file path |
| Locations | every location's path | Indexer (`asset_location` table) |
| Length | `Asset.duration` | Indexer, from the audio header |
| Format | codec, sample rate, channels, bit depth or bitrate | Indexer header read, stored in `asset.tech` |
| Sample rate, Channels, Bit depth, kbps | `sampleRate`, `channels`, `tech.bitDepth`, `tech.bitrateKbps` | Indexer. Bit depth shows "Compressed" for lossy files |
| Size, Modified, Created | location metadata | File system, at index time |

### From the file's embedded tags

Tags are read by mutagen (`worker/tags.py`) and stored in `asset.tech.tags`.

| Column | Tag keys | Notes |
|---|---|---|
| Title | `title`, `TIT2`, `TT2` | |
| Artist | `artist`, `TPE1`, `TP1`, `TPE2` | |
| Album | `album`, `TALB`, `TAL` | |
| Year | `year`, `TDRC`, `TYER`, `TYE`, `date` | First four characters |
| Track | `track number`, `TRCK`, `TRK` | Sorts on the number before any "/" |
| Comment | `comments`, `COMM:`, `COMM` | Line breaks shown as " · " |
| Genre | `genre`, `tcon`, `tco`, `©gen` | `Genre.explicitGenres` decodes numeric ID3v1 genres. The planner also reads leading comment fields as genre |
| Embedded tags | all of `tech.tags` | Shows the count of fields |
| SongBench, SB melody … SB structure | `TXXX:SB_SCORE_OVERALL`, `TXXX:SB_<PART>` | A score in the file's tags wins; otherwise the one the plugin computed |

### From mpR's own records

| Column | Field | Produced by |
|---|---|---|
| Plays | `Asset.plays` | Count of `play_event` rows |
| Score | `tech.userRating`, 0–10, one decimal | The listener's rating, as an ID3 `POPM` frame on disk |

### From analysis (`analysis_summary` and `asset_tag`)

| Column | Field | Method |
|---|---|---|
| BPM | `bpm`, rounded | Beat This! final0, energy-weighted median interval, folded into 75–150 |
| Key | `Asset.keyCell` | A key the listener confirmed (`tech.userKey`) wins. Otherwise the detected key, with "?" when `keyIsConfident` is false, plus its Camelot code |
| LUFS | `lufs` | pyloudnorm integrated loudness |
| True peak | `truePeakDb` | 4× soxr on peak windows |
| LRA | `lraLU` | pyloudnorm blocks, 95th minus 10th percentile |
| Energy | `energy` | Mean of the per-second energy curve (library-calibrated via `EnergyScale` in Library / Decks / Inspector) |
| Dance | `danceability` × 100 | DFA ÷ 4 (`danceabilityDFA`) |
| Beats | `beatCount` | Beats in the reported grid |
| Onsets / s | `onsetRateHz` | Mean of the per-second onset rate |
| Centroid Hz | `spectralCentroidHz` | Mean of the per-second centroid |
| Mood | `primaryMood`, else highest `vibe` key | Single strongest mood label |
| Vocals | `vocalClass` (`instrumental` / `sparse` / `vocal`) | Shown by default |
| Vocal gender | `vocalGender` (`male` / `female` / `duet`) | Optional column |
| Style | `primaryStyle` | Shown by default |
| Texture | `textureBucket` | Optional column |
| Timbre | `timbreBucket` | Optional column |
| Energy band | `energyBand` | Optional column |
| Dance band | `danceBand` | Optional column |

The Columns panel, Filters panel, and Library table columns share one canonical logical grouping (`ColumnValues.sourceGroups`): **Track & Tags**, **Library (mpR)**, **analyzeR** (`Rhythm & Key`, `Energy, Dance & Mood`, `Vocals & Structure`, `Loudness`), **SongBench**, and **File & Technical**. These analyzeR columns are optional and hidden until turned on; they read the stored measurement and show "—" before analysis:

| Column | Field | Shown as |
|---|---|---|
| BPM confidence, Grid stability, Tonal, Danceability ML, Aggressive, Happy, Party, Relaxed, Sad, Vocal %, Acoustic, Electronic, Brightness, Approachability, Engagement | `bpmConfidence`, `beatStability`, `tonalProb`, `danceabilityML`, `moodAggressive`, `moodHappy`, `moodParty`, `moodRelaxed`, `moodSad`, `vocalPct`, `acousticProb`, `electronicProb`, `timbreBrightProb`, `approachability`, `engagement` | Percent of 0...1 |
| Meter, Key correlation, Tuning (cents) | `meter`, `keyCorrelation`, `tuningCents` | Number |
| LUFS body, Sample peak, Clipped samples | `lufsBodyP90`, `samplePeakDb`, `clippedSamples` | Number |
| Lead silence, Trail silence, First vocal, Last vocal | `leadingSilence`, `trailingSilence`, `firstVocalSec`, `lastVocalSec` | Seconds |
| Intro, Ending, Analysed genre | `introKind`, `endingKind`, `primaryGenre` | Word |

Additional stored fields shown in the inspector include cover art (dimensions, format, byte size), grid stability, meter, downbeats, tuning, tonal probability, key confidence, individual mood head scores and all vibes, silences, intro and ending kind, clipped samples, vocal percentage, approachability, engagement, acoustic/electronic/brightness probabilities, sections, entry/exit cues, personal rating, combined score, asset/revision/fingerprint identity, and every measured tag and SongBench field.

## Essentia history

Essentia was trialled in version 3 and is **not installed**: it is AGPL-3.0-only, and mpR's core stays MIT. Version 4 uses
Essentia's published ONNX exports instead (`discogs-effnet-bsdynamic-1` and the 18 heads), which are CC BY-NC-SA 4.0, with
onnxruntime as the only runtime. That is why the plugin exists: the weights are downloaded into its own `data/` folder and
never linked into `mpR.app`.

The version 3 trial measured Essentia's `Danceability` (DFA, ÷4) at 0.280, 0.291, 0.277 on the three reference songs,
against the reference app's 0.28, 0.29, 0.28, at about 0.05 s per file. The plugin implements standard Detrended
Fluctuation Analysis (Peng et al. 1994; Streich & Herrera 2005) cleanly in Numba (`src/dance.py`, MIT). **Parity of the
plugin's own DFA with those numbers has not yet been re-measured.**

## Open decisions

1. Run the parity checks: EffNet embeddings against Essentia's own mel frontend (cosine ≥ 0.995 on three tracks), and DFA
   against the reference app's three values.
2. Check the label cutoffs and the five-tag cap against a labelled set, and replace the guess with fitted thresholds.
3. Decide whether a DBN post-processor (`madmom`, not installed) should clean Beat This! downbeats; until then `meter` is
   reported conservatively.
4. Re-score tempo and key against the 162–186 labelled tracks now that the rules changed.
5. Vocals are now measured. The next step is checking `vocal_class` and `vocal_gender` against labelled tracks, then
   letting beat-matched blends depend on it.
