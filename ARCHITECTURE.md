# mpR architecture

How each part works, what it reads and writes, and where it is weak. Everything here was read from the source; where a number is a heuristic it says so.

```mermaid
flowchart LR
  Files[(Audio files, read in place)] --> Indexer
  Indexer --> LibraryStore
  LibraryStore <--> Store[(SQLite)]
  LibraryStore <--> NativeTagger[NativeID3Tagger, pure Swift]
  LibraryStore <--> AnalyzeR[analyzeR plugin, JSON-RPC 2.0]
  Describe[Description: plain words] --> PlanR[planR plugin, JSON-RPC 2.0]
  PlanR --> Spec[Cues: sound, energy shape, length, vocals] --> Planner
  Queue --> Planner
  LibraryStore --> TrackBuilder --> Planner
  Planner --> Plan[MixPlan]
  Plan --> Queue[SessionModel queue]
  Queue --> Player[MixPlayer + MixRenderer]
  Player --> Speakers[This Mac]
  Player --> Tap[Processed-PCM tap]
  Tap --> Spectrum --> Waterfall[Metal waterfall, paused when idle]
  Tap --> Feed[PCMFeed] --> StreamR[streamR plugin, JSON-RPC 2.0] --> Receivers
  Player -.-> AU[Live Audio Unit]
  VST3[VST3 / AU files] -.-> Pedalboard[Pedalboard plugin, JSON-RPC 2.0]
```

## 1. Library manager

**Files:** `Core/CamelotKey.swift`, `Library/Indexer.swift`, `Library/LibraryStore.swift`, `Library/Asset.swift`, `Library/Library.swift`, `Library/LibraryQuery.swift`, `Library/Grouping.swift`, `Library/GroupBucketer.swift`, `Library/BuiltinGroupings.swift`, `Library/Cleanup.swift`, `Storage/*`.

- **Indexing in place.** `Indexer.enumerate` expands files and folders into audio file URLs. `Indexer.probe` reads the header through AudioFile (codec, rate, channels, frames, bit rate, embedded tags) and computes an identity. Nothing is copied or moved. Music.app's own folder is never touched, because reading it triggers a macOS permission prompt.
- **Identity.** An `Asset` is identified by `audioRevision`, a SHA-256 of the audio payload. For MP3 the ID3v2 and ID3v1 blocks are excluded, so editing tags does not change identity. Other containers hash the whole file, so a tag edit on m4a or flac does change it (known gap).
- **Locations.** One recording can have several `Location`s (path, size, date, bookmark, `available`). `Location.resolvedURL()` follows the bookmark, so a moved file is found without touching its old path. A rescan first checks each stored path, then the bookmark. The app is not sandboxed and its bookmarks are plain (not security-scoped), so there is no access grant to hold: playback, analysis and tag reads simply open the resolved URL.
- **Rescan.** Once per launch after the window appears, and on request, every library source folder is re-read. A file whose size and date match is not re-read. Only newly found recordings are analysed.
- **Remove vs Trash.** *Remove from library* writes the paths and revisions to an ignore list so a rescan does not bring them back; files stay. *Move to Trash* uses `FileManager.trashItem`, does not touch the ignore list (a restored file returns on the next rescan), and can include same-name files such as `_raw.wav` once an encoding suffix is dropped.
- **Persistence.** `Store` is SQLite through a thin wrapper over the system libsqlite3 (no packages): WAL mode, `synchronous=NORMAL`, parameterised statements, schema versioned with `PRAGMA user_version`, one transaction per migration. Two databases, both keyed to the SHA-256 of the audio payload. `library.sqlite` holds the user's data (libraries and sources, assets, locations, membership, overrides, pending tag writes, plans, play events, analysis failures) plus one `analysis_summary` row of scalar measurements per audio revision and the many-to-many `asset_tag` table (facet, tag, score, rank, source). `analysis.sqlite` holds what can be regenerated — embeddings, beat and downbeat times, cues, the fingerprint and the per-second curves — keyed by `(audio_rev, analysis_version)`. A folder from before the split has its `mpr.sqlite` renamed to `library.sqlite` (after an `mpr-before-split.sqlite` copy) and its version 3 measurements copied into the summary columns. The `analysis/<revision>.json` files in the data folder are older per-revision copies that the first migration imported; the app reads the databases.
- **Search.** `LibraryQuery` is a value type: every whitespace-separated term must appear in the name, a path, the codec, an embedded tag value, or the start of the revision.
- **Grouping.** `GroupBucketer` partitions the filtered tracks into 1- or 2-level sections (`LibraryGroupRow` group headers in `LibraryTable`) with 1-click group queuing (`SessionModel.enqueueBatch` + Undo toast), library-relative percentile tiers, 6% BPM lanes, clash-free Camelot Hamiltonian cycles (`CamelotKey`: U-Turn 4-Quadrant and Zipper 6-Zone), and serpentine `Wave` sub-sorting. Built-in presets live in `BuiltinGroupings`; custom groupings are persisted in `library.sqlite` (`grouping` table, schema v6, versioned JSON). `planR` (`Planner`) does not consume groupings yet.
- **Cleanup.** `Cleanup.analyze` proposes recordings you probably do not want, in four groups: duplicates (the same take under names that differ only by `_raw`, `_mastered`, `(copy)` or `_copy`; one copy is kept, chosen by quality or by smallest file), recordings shorter than 30 s, files inside code, test or asset folders, and files no longer on disk. It only proposes ids; removing from the library never touches files.
- **Tag write-back.** `NativeID3Tagger` (`Storage/NativeID3Tagger.swift`) reads and atomically writes ID3v2.3/v2.4 frames and POPM ratings in pure Swift with zero Python dependency, preserving `APIC`, `TXXX:GEN_STYLE`, `COMM`, other apps' `POPM`, and `TXXX:SB_*` frames byte-for-byte. During `analyse.batch`, `analyzeR` also writes portable analysis tags atomically when `write_tags: true` (with `TagService` queuing retry rows for read-only or offline files).

## 2. Analysis tools (`analyzeR`)

**Files:** `Resources/plugins/analyzer/` (`src/plugin.py`, `src/pool.py`, `src/decode.py`, `src/beats.py`, `src/sessions.py`, `src/track.py`, `src/effnet.py`, `src/dclap.py`, `src/tag_writer.py`, `src/grid.py`, `src/harmony.py`, `src/dance.py`, `src/mel.py`, `src/artifact.py`), `Resources/plugins/sdk/`, `Analysis/AnalysisResult.swift`, `Core/Measures.swift`, `Storage/Store.swift`.

Audio analysis and DCLAP sound similarity are unified in the `analyzeR` JSON-RPC 2.0 plugin (`id: "analyzer"`, capabilities `["analyse.batch", "embed.text"]`, contract in `docs/PLUGINS.md`). Its scaffold ships in the app; it installs on first use (via the modern `PluginSetupSheet` onboarding shown when adding a library) into `~/Library/Application Support/mpR/plugins/analyzer/<version>` using Cargo-style content-addressed environment caching (`_store/envs/<sha256>`) and blob caching (`_store/blobs/<sha256>`), automatically reusing any existing Essentia, Beat This!, or DCLAP weights on disk.

The host sends up to ten recordings per `analyse.batch` call (`PluginHost.setBatch`). Inside `analyzeR`, Beat This! loads once in the parent coordinator process (MPS/CPU) and feeds a pure-CPU worker pool (zero `torch` in CPU workers) that runs decode, DSP, Discogs-EffNet + 18 heads, and DCLAP audio embeddings in a single pass, and optionally writes portable tags back to MP3 files atomically. `AnalysisDecode` publishes scalar `Measures`, `asset_tag` rows, and `AnalysisRecord` (including `dclap_windows_f16`) into `library.sqlite` and `analysis.sqlite` atomically. `Store.loadAssets()` reads v4 `analysis_summary` and `asset_tag` moods directly, and `SoundScorer` reads `dclap_windows_f16` from `analysis.sqlite` and embeds text queries via `analyzeR`'s `embed.text` capability.

Per file it measures:

| Measurement | How |
|---|---|
| Loudness | pyloudnorm: BS.1770 integrated LUFS, EBU R128 loudness range from 3 s blocks, body loudness as the 90th percentile of those blocks |
| True peak | 4× soxr resample of short windows around samples above −3 dBFS only |
| Silence at the edges | RMS below −60 dBFS in 50 ms windows |
| Tempo and grid | Beat This! `final0` on MPS gives beats and downbeats. The reported tempo is the energy-weighted median inter-beat interval, folded into 75–150; `bpmConfidence` is the share of intervals within 2% of it. No DBN post-processor is installed, so raw downbeats can mark half-bars: `meter` is reported only for a plausible, consistent bar and is empty otherwise |
| Key | Deezer S-KEY (`skey.onnx`, harmonic VQT + ChromaNet ConvNeXt over 24 major/minor classes, de-softmaxed probability distribution; Krumhansl `chroma_cqt` fallback), Camelot code, with a margin to the far runner-up. `key_confident` needs a far-key margin of at least 0.05, a winning key probability (`keyCorrelation`) of at least 0.4 and `tonal_prob` of at least 0.5 |
| Energy | Per second, 0 to 1: 0.35 × loudness (−34 to −8 dB) + 0.25 × onset drive (÷8) + 0.25 × onset rate (÷6) + 0.15 × spectral centroid (÷4500 Hz), displayed and planned on shared library-wide p05–p95 calibration (`EnergyScale`). A heuristic, not a perceptual model |
| Danceability | Numba Streich and Herrera DFA on the 44.1 kHz copy (÷4), and the mean `danceable` probability of the Essentia head |
| Sub-bass | 4th-order low-pass at 120 Hz, RMS per second |
| Sections and cues | Novelty curve over MFCC and chroma; sections closer than 6 s are merged; entry and exit cue candidates are scored by whether they sit on a downbeat or a section boundary and by the energy around them |
| Intro and ending kind | From the first and last 12 audible seconds |
| Vocals | `voice_instrumental` per EffNet patch: `instrumental` below 5% of patches above 0.55, `sparse` below 40%, else `vocal`. Gender is classified only on patches where voice ≥ 0.55; both ≥ 0.6 on a quarter of them is `duet` |
| Style, genre, mood, MTT, instruments | 400 Discogs `Genre---Style` probabilities, 87 Jamendo genres (`mtg_jamendo_genre`), 56 mood/theme labels, 50 MagnaTagATune tags (`mtt`), 40 instruments, five mood heads, approachability, engagement, acoustic/electronic texture and timbre brightness. Per-label cutoffs and a five-tag cap decide what is stored; the cutoffs are a guess pending labels |
| Embeddings | Discogs-EffNet mean and per-patch vectors, and DCLAP per-window vectors plus their L2-normalised mean when the host's DCLAP pack is installed |
| Fingerprint | Chroma-cens bit fingerprint used by `Variants` to group near-identical takes. It only groups; it never merges or removes audio |

**Known limits.** The EffNet mel frontend has not been compared with Essentia's own (cosine parity ≥ 0.995 on three tracks is specified but not yet measured; Essentia cannot be installed here). DFA values have not been compared with the reference app on its three files. `meter` is conservative: on three test tracks the raw detector spacing gave 8, 1 and 1 reported beats, so two of them report no meter and the planner falls back to its own bar length. Worker cost on 100 jobs made from 19 real files, 4 CPU workers and Beat This! on MPS, was 0.764 tracks/s (130.9 s) on the development Mac; the M3 8 GB target is not yet measured.

Analysis older than version 4 (the version 3 columns from the bundled worker) is treated as not analysed and shows as "Update needed".

## 3. Request interpreter and set planner

**Files:** `Planner/InterpreterWorker.swift`, `worker/interpreter.py`, `Planner/SetSpec.swift`, `BriefParser.swift`, `TargetCurve.swift`, `Genre.swift`, `TrackBuilder.swift`, `Planner.swift`, `Transitions.swift`, `PlanMath.swift`, `App/SetDesignerView.swift`.

The pipeline is: **description → interpreter (on-device LLM) → editable cues → `SessionBrief` → search over your analysed tracks → `MixPlan`**. The listener types what they want in plain words; a local model turns it into cues they can correct; the planner is rule-based and offline.

### The interpreter (`planR`: prose → cues)

The one input the listener needs is a sentence: "45 minutes of uplifting trap into trance, winding down to lo-fi pads." **Update cues** invokes the active `"dj.interpret"` JSON-RPC 2.0 plugin (`Resources/plugins/planr/`, name `"planR"`), whose active display name defaults to `planR` (and can still be customized in `data/config.json`, e.g. for another LLM), and turns its reply into editable cues through `SetSpec.resolve` (including vocal policy resolution `.instrumentalOnly` / `.preferInstrumental` / `.preferVocal`, `allowRepeats`, and optional stage energy hints). On first use when `planR` is not installed yet, mpR displays the consistent `PluginSetupSheet` confirmation and installs `planR` on confirm.

- **Model.** Default configured model is Spark-X2.6-1.7B, INT4, MLX (`XHToken/Spark-X2.6-1.7B-INT4` @ `895c76f8…`), loaded with the native W8 backend (`w8_qmv_backend="native"`), thinking disabled. Verified on M5 Max: 5/5 schema-valid at 0.35–0.59 s warm and ~2.1 GB RSS (chosen over Gemini/Qwen candidates because Spark had the best JSON formatting accuracy). Runs standalone via `plugin.py dj.interpret "<prompt>"` or under `PluginHost`.
- **Isolation.** `planR` runs in its own content-addressed Python 3.14 MLX venv (`_store/envs/<sha256>`) and stores its verified `model.safetensors` in `_store/blobs/<sha256>`, never bundled inside `mpR.app`. It never sees the library or audio files.
- **What the model extracts.** Ordered stages (styles, mood words, an optional energy hint), styles to exclude, vocal/transition/repeat preferences, and the request's **phrases** verbatim: a duration phrase, a deadline phrase, the literal ending words, and which of duration/deadline/earliest the listener chose. It never sets a duration in seconds, a resolved clock time, or an energy number. If it cannot produce valid JSON it returns an error, and `describe()` shows it and leaves the cues unchanged: there is no rules-based fallback that would invent a set.
- **Deterministic resolution (`SetSpec.resolve`).** Swift validates and resolves the phrases: `BriefParser.parseMinutes`/`parseClock` read "45 minutes", "two hours", "until 00:30", "until midnight"; `ClockPolicy` resolves a bare clock time to its next local occurrence (injected clock and zone) and produces a `.duration`, `.deadline`, or `.earliest` `EndingRule`. Both a length and a deadline with no explicit choice keeps the length and says so. Each stage becomes a cue; moods are kept only when they are one of the eleven measured descriptors, and an unmeasured word is reported, never silently matched. The resolved ending and the verbatim ending phrase are carried on the brief (`SessionBrief.ending`, `.endingPhrase`), so a deadline set is planned as a deadline, not quietly as a fixed length.

The request is cues, not prose: once resolved, **Build set plans from the edited cues**, so changing a cue changes the set and the original sentence has done its job.

### The cues (what you edit)

The `planR` sheet opens with **Describe the set** at the top; below it the cue timeline the interpreter fills, then collapsed **Mix settings**, then **Build set**. The cues and settings are the planner's input:

| Field | Meaning |
|---|---|
| **Cues** (1 to 8, in order) | Each cue says what that stretch should sound like (**Open with / Move into / Finish with**), an **energy shape** word and a **length**. The energy shape is party words, not a percentage: Build, Hold, Ease, Peak, Chill. `SetSpec.resolveEnergies` turns the words into the 0…1 curve the planner plans on, reading Build as rising toward the next cue and Ease as falling toward it, so the listener never edits a number. Length is a weight (0.25 to 3), shown as a time when the set has a length, else a percentage. Style and mood are tag fields with autocomplete (type, then Tab or Return). "Start from a shape" replaces the cues from a template |
| **Set sound and mood** | Tag fields above the cues. A cue with no sound of its own uses the set's, and likewise for mood (`SetSpec.effectiveStyles`, `effectiveMoods`), so a one-genre set is typed once |
| **Length** (Mix settings) | The one place length is set by hand; the interpreter also sets it from a duration or deadline phrase. Empty means "as long as the queue" when the queue has tracks (its total less 12 s per join, never under 60 s) |
| **Transitions / Library / Avoid** (Mix settings) | Subtle, Club or Whole songs; which library to draw added tracks from; genre tags to leave out (removes only recordings whose own genre text names one; a track you queued yourself is never removed) |

The energy target is a plateau at each cue's level, joined to the next by a linear ramp (10% of the set, narrower for short cues). A cue with a style or mood becomes an ordered **phase** with the same time span, and each candidate track is scored against the phase it sits in.

**Tag vocabulary** (`Planner/TagVocabulary.swift`, `App/TagField.swift`). Genre suggestions are the genre names found in the recordings' own tags: the genre tag, and the first four comma-separated fields of the generator comment, with languages, tempos and "influences" phrases removed. The count beside a name is the number of recordings whose leading genre text contains it as a whole word, which is exactly what `Genre.score` matches, so the number is what Avoid or a cue's style would act on ("pop" counts "Dream Pop" and "Electronic Pop"; a genre only mentioned in passing counts 0). Names the planner already knows (`Genre.profiles` and `BriefParser.genreWords`) are always offered, with a count of 0 until a recording carries them, so autocomplete works on a library with no tags at all. Mood suggestions are the eleven measured descriptors, counted by how many recordings score 0.6 or more. Typing ranks names that start with the text first, then names with a word that starts with it, most common first; names already chosen are left out. Return takes the top suggestion; style and avoid accept free text, mood does not. The vocabulary is rebuilt when the library changes, not on each keystroke.

### How tracks are scored

1. **Track build.** `TrackBuilder` turns each asset into a `PlanningTrack` (tempo, key, loudness, per-second energy, cues, mood, genre text, ending kind), applying your overrides (banned, confirmed tempo, locked cues).
2. **Calibration.** Energy is rescaled to the library's own 5th to 95th percentile, so "0.8 energy" means high for this library. Each mood score is replaced by its rank among the planned recordings, so "dark" means the darkest available. Mood ranking is skipped when fewer than 12 recordings have mood scores.
3. **Genre evidence.** A recording's own text is the only source: the genre tag, and the first four comma-separated fields of the generator comment ("English, 90 BPM, Electropop, Dark Pop…"). A genre named there scores 1. A genre only mentioned later ("trap hi-hats") or beside "influences" scores 0.4 and does not match. A library whose files carry no such text (for example untagged MP3s) gets no genre evidence, so genre text decides nothing there and style fit comes from the mood table below.
4. **Style and mood fit.** A part with a style or mood is scored per track. `Genre.profiles` maps each style to the mood descriptors it tends to have (trap = dark, aggressive, driving, tense; ambient = ambient, calm, dreamy). The interpreter often returns a whole request as one phrase ("dream trap trance"), so `Genre.expand` first splits a phrase into the styles it contains ("trap", "trance") and the moods its other words name ("dream" is dreamy). With several styles, a recording is judged against each on its own and keeps the best. The score is the profile weighted against the recording's descriptor ranks after subtracting its own mean rank, so a recording that ranks high on everything gains nothing from it. It is capped at 0.9, so a genre tag always beats it (fit 1). Each styled part then plays only from the best-fitting recordings that hold at least twice its length (`Planner.phasePoolMargin`); if the library holds less, the part note says so and all recordings stay eligible. It is a hand-written table over 11 measured descriptors, not a trained genre model, so trap and metal overlap and a wrong pick is possible; edit `Genre.profiles` if a style comes out wrong. `Tests/Planner` checks six requests on a descriptor-only library of five kinds. A part with neither a style nor a mood scores every track 1 (`Genre.fit` returns early), so only the energy target applies to it; the part note says so.
5. **Avoid.** A track whose genre text names an avoided genre is removed unless you queued it. A track with no genre text cannot be checked, and the result card says how many could not.
6. **Queue preference.** With queued tracks, a library recording costs 3.0 more than a queued one (`PlannerConfig.libraryCost`) and a queued song is trimmed at twice the usual cost, so the queue is used unless the length forces a cut. A queued track still drops out when it does not suit the length or the shape of the set. Tracks with no analysis are not specially protected: they carry the flat energy penalty like any other, so a long queue of unanalysed tracks can lose some to the length.
7. **Search.** A beam search (8 live states, 14 candidates per step) places (track, entry point, exit point) one after another. Entry and exit points are the song's own start and end, plus up to three top-scored cues each unless "whole songs" is set. A candidate costs: distance from the energy target (squared error counts extra), mood and style fit for the current part, key and tempo agreement with the previous track, the risk of the chosen transition, a fixed 0.15 per join, 0.5 × the fraction of the song cut away, 0.3 × how far the entry or exit is from an analysed cue, plus penalties for repeats of a variant family and for running past the end.
8. **Choice.** The cheapest finished path per 3 minutes of set wins. A path may also end up to 15% short of the length, because whole songs often cannot land inside the 15 s tolerance and one more song used to overshoot by a whole song (a 7 minute request gave 9.5 minutes). The final ranking charges the miss on both sides, so the closer one wins. With "stop exactly" this early finish is off.

### How transitions are chosen (`Transitions.choose`)

- **Whole songs style, an abrupt ending, or a resolved ending with no room:** clean handoff (no overlap).
- **Stable grids on both sides, tempos within 6% (half/double allowed), compatible key, little vocal overlap:** a beat-matched blend over a whole number of bars, up to 32 beats, with the incoming tempo nudged by at most 6%. Club style with a loud tail uses a bass exchange (low EQ swaps across the overlap).
- **Otherwise:** a short segue of 4 s when vocals are unknown (6 s subtle, 8 s club when known). If the outgoing track already fades out, the next one comes in under it for up to 8 s; otherwise, if the keys or tempos clash, the overlap drops to 0 and becomes a `cleanHandoff`.
- A song left before its own ending fades over 1.5 s; one that reached its ending is only de-clicked (10 ms).

Overlaps use an equal-power curve. The plan's energy match is reported as "mean energy error".

### Known limits

- No listening test has been done; the checks are on the plan, not the audio.
- Beat-matched blends are rare on this library because tempos seldom land within 6%.
- Mood weights populate all eleven descriptors (`MoodDescriptor.enrich` blends the five Essentia heads, mood/genre tags, and acoustic/timbre/rhythm scalars) and DCLAP sound similarity (`SoundScorer` wired into `Genre.fit` when the sound pack is installed) supplements style matching, while genre matching still relies on embedded tags, analysis style/genre/MTT tags in `TrackBuilder`, and the hand-written `Genre.profiles` heuristic table. Trap is the weakest style on this library (best six tracks fit 0.68 to 0.71, against 0.83 to 0.89 for trance and ambient).
- Vocal curves (`vocalSeries`) and `firstVocalSec`/`lastVocalSec` drive `Transitions.choose`, and `SetSpec.resolve` + `Planner.vocalCost` enforce `.instrumentalOnly` / `.preferInstrumental` / `.preferVocal` vocal policies (with explicit `vocalPreference` strings resolved into those modes).
- Each part's share of the time is a weight you set (0.25 to 3); a described set gets equal shares.
- Short parts may get no track of their own if the energy target is better served elsewhere; this is not tested directly.
- Queue-seeded sets land within 12% of the length in the tests (7, 12 and 17 minutes from four 200 s songs plus a library), not exactly on it.

## 4. Play queue and session

**Files:** `App/SessionModel.swift`, `App/MixWorkspace.swift`, `App/DeckPanel.swift`.

`SessionModel` (main actor) owns the queue, the current plan and the player. The queue is a list of recordings with a file lease each. Two decks are always shown: **On Air** (the queue's current item) and **Next**.

- **Adding or removing while playing** does not restart audio. The session rebuilds the plan after the committed part and hands it to `MixPlayer.replace`, which swaps it under the render lock. Anything due within 6 s must be unchanged, otherwise it falls back to one short re-seek. Tracks added at the end keep the planner's transitions.
- **Auto DJ** is one button. With tracks in the queue, the planner treats them as preferred (see "Queue preference" above): it keeps the queued tracks that fit the length and the shape, drops the ones that do not, and adds library tracks only for the time they leave empty. With an empty queue it chooses every track from the library. A queue that Auto DJ itself built and nobody has touched counts as empty on the next press, so a second press starts from the library and does not re-seed from its own answer. Either way the set replaces the queue, and the result card opens with "Your queue: kept N of M" (distinct recordings; repeats are counted), with the library tracks added and the ones left out named. It is disabled while playing because it replaces the queue, and it discards its result if the queue changed while it was planning.
- **A set** loads its entries into the queue with the planner's cues and transitions. Tracks added later follow the end with a 4 s equal-power segue.
- **Audition** plays one library file through the same player as a one-entry plan, so there is one engine and one transport.

## 5. Player and streamer

**Files:** `Playback/MixRenderer.swift`, `Playback/MixPlayer.swift`, `Playback/Automation.swift`, `Playback/DSP.swift`, `Playback/TapForwarder.swift`, `App/AudioUnitEditor.swift`, `Output/*`, `Resources/plugins/streamr/`, `Resources/plugins/pedalboard/`.

```
plan entries → MixRenderer (two decks, EQ, limiter) → ring (2 s) → AVAudioSourceNode → tapMixer → main mixer → speakers
                                                                                         └─ tap → network (PCMFeed) and visualizer
```

- **Renderer.** `MixRenderer` renders a `MixPlan` deterministically in aligned blocks of absolute output frames, so seeking to any frame gives the same samples as playing straight through. Each entry's source audio is a `DeckBuffer` of 2^18-frame chunks, mono sources stored once. `MixPlayer` decodes 30 s ahead of the playhead on a background queue and drops chunks that fall behind it, so memory follows the window, not the track length (`Tests/Windowed`: a 4 minute WAV and AAC hold 3 of 41 chunks, 6 while playing, and windowed audio equals a full decode at six positions). Start and seek block only for the first 4 s of decode, which takes a few ms. The one slow step is the device start inside `AVAudioEngine.start()`: about 310 ms the first time in a session and 5 to 8 ms in later processes (M5 Max, two runs each), so it depends on CoreAudio's state. `MixPlayer.warmUp()` moves it off the main thread at launch, and with it the first start measured 8 ms. The M3 figure is pending. Decoding never happens on the audio path. `Automation` evaluates gain, rate and EQ curves per frame (the same code drives live play, offline render and tests). `DSP` has a three-band deck EQ (low shelf 200 Hz, peak 1 kHz, high shelf 4 kHz, coefficients recomputed only when a band changes) and a master peak limiter (ceiling 0.98, instant attack, 80 ms release). The render head and plan end are atomics, so the UI clock never takes the render lock.
- **Ring.** A lock-free single-producer, single-consumer ring holds 2 s. The audio callback only copies; if the ring runs dry it zero-fills and counts an underrun. A reposition closes the gate and waits for the callback to leave `read` (the `busy` flag) before it resets the ring.
- **Tap.** One tap on `tapMixer` carries the processed programme *before* the local volume and mute, so muting this Mac does not silence a network receiver. `MixPlayer` fans it out to consumers under a try-lock; if the lock is busy a consumer skips that buffer, never delaying audio. `TapForwarder` converts to interleaved int24 or int16 into preallocated buffers.
- **Plug-in slot & Pedalboard.** `MixPlayer.setEffect` puts one live `AVAudioUnit` between the source node and the tap mixer. For VST3 plug-ins without an Audio Unit twin, and for offline VST3/AU parameter inspection and DSP chain processing, mpR integrates Spotify **Pedalboard** (`Resources/plugins/pedalboard/`, `pedalboard==0.9.26`, `GPL-3.0-only`) out-of-process over JSON-RPC 2.0 (`effects.list`, `effects.inspect`, `effects.process`), offered via the unified first-use `PluginSetupSheet`.
- **Streamer (`streamR`).** Cast / Stream is powered by the optional `streamR` JSON-RPC 2.0 plugin (`Resources/plugins/streamr/`, capability `"stream.control"`), installed on first use via `PluginSetupSheet` and started lazily only when Cast is opened. It handles `stream.start`, `stream.discover`, `stream.scan_ranges`, `stream.select`, `stream.play_file`, `stream.stop`, `stream.set_volume`, `stream.feed_format`, `stream.transport`, `stream.seek`, `stream.set_title`, `shutdown`, and pushes JSON-RPC 2.0 notifications (`stream.ready`, `stream.receivers`, `stream.status`, `stream.log`, `stream.error`) to `OutputController`. `PCMFeed` sends processed PCM over a loopback socket with a bounded backlog. `streamR` is terminated immediately when mpR quits.
- **Not verified:** audio on a real receiver from the current UI, receiver latency, and seeking while casting.

## 6. Metal visualizers

**Files:** `Visual/SpectrumAnalyzer.swift`, `Visual/WaterfallRenderer.swift`, `Visual/VisualizerShaders.swift`, `App/Visualizer.swift`.

- **Analyzer.** The tap copies mono and stereo samples into preallocated rings under a try-lock. The FFT (4096 points, Hann window) and 1024-sample stereo AGC capture run in `snapshot()` on the display link, so a slow display drops frames, never audio. It produces 128 log-spaced bins from 30 Hz to 16 kHz on a fixed −90 to 0 dBFS scale, with fast attack, slow decay and peak hold.
- **Renderer.** `WaterfallRenderer` (Metal) keeps a circular history of spectrum rows and supports 7 selectable visualizers (`Mode`, cycled with `⌘V` / `⇧⌘V` via `View` or the Queue header): **3D Waterfall**, **Orbital Tunnel**, **3D EQ Towers**, **3D Stereo Phase** (3D goniometer floor, smoothed 128-bin polar crown, translucent glass membrane sphere pushed outward by 32 internal acoustic spikes, and 3 orbiting stereo gimbal rings), **3D Harmonic Aurora** (5 instanced 3D frequency-band curtains), **Mirrored Horizon**, and **Spectrum + History** (live spectrum with smoothed lava-lamp spectrogram bumps). Cover art drives dynamic palette ramping (`CoverPalette`).
- **Stopped or paused.** The view stops consuming the analyzer's retained PCM and clears the renderer's history and peak buffer; playback resumes visual updates when audio restarts.
- **Camera.** An orbit + pan camera (`yaw`, `pitch`, `distance`, `panX`, `panY`) across all 6 interactive 3D modes: drag to orbit, `⇧`-drag or right-drag to pan, scroll or pinch to zoom, and double-click to ease back to the preset over 0.3 s. A quick orbit release keeps turning and settles within 0.6 s. Orbit state persists in user defaults.
- **Toggle.** `⌥⌘1` (or the visualizer button) removes the Metal view entirely, so a hidden visualizer costs nothing.

## 7. Interface

`RootView` is one window: the Library (left; one `LibraryView` over one native `LibraryTable`, shown compact or full depending on its width, with a 4-stop `<` / `>` divider stepping across Full Library, 1:1 Cover Art, 1-column Library + Playlist, and Full Playlist), `MixWorkspace` (queue over the visualizer/cover backdrop, Next deck, On Air deck), `TransportStatus` (2-line dynamic context readout showing active transitions, countdowns, deadlines, Cast latency, FX, SongBench, and pinned mute/underrun/error alerts), and one transport bar with previous, play, next, stop, the **timeline**, volume, plug-in icon, and Cast icon. Global shortcuts (`Space`, `↑/↓`, `←/→`, `⌘F`, `⇧⌘F`, `⇧⌘⌫`, `⌘L`, `⌘O`, `⌘D`, `⌘↩`, `⌥⌘1`, `⌘I`, `⌥⌘3`, `⌘V`/`⇧⌘V`, `Esc`, `⌘,`, `⌘?`) are documented in `HelpView.swift` (`Help ▸ mpR Help`). The timeline draws the mix energy curve (`EnergyProfile.smoothed`, shared with `CurveView`) behind playback progress. `Theme.swift` defines TokyoNight Day and Night palettes for SwiftUI and Metal, `ColorScales.swift` defines semantic deck/queue colours, and `LibraryTable` supports inline editing, multi-row editing, and immediate Trash / Remove actions.

## 8. Tests

`./test.command [Suite]` builds and runs each suite in `Tests/<Name>/` (a `main.swift` with assertions and a `SOURCES` list) and prints a summary. All 42 suites: About, Brief, CastPanel, CastRoute, Cleanup, Columns, ComponentFlow, Components, Core, Cover, DJSpark, DJSparkReal, DeckLayout, E2E, Experiment, Export, FieldEdit, FilterUI, Formats, Grouping, LLMTrace, LibraryAccess, LibraryUI, Live, OnOff, Output, Panels, Planner, Playback, Plays, Plugins, Queue, RatingE2E, Selection, SessionE2E, SoundEmbed, SoundRank, Storage, Tags, Theme, Visual, Windowed. Suites that need a built runtime, a personal library or the gitignored experiment fixtures print `SKIP` and are reported as skipped. `SessionE2E` runs on a copy of your real index. `./layers.command` type-checks each source folder with only the folders below it (Core, Library, Analysis, Planner, Playback, Visual, Output, Export, Storage, Plugins, Everything), so an upward dependency fails. `swift build` also works through `Package.swift`, as one target.

`./build.command` assembles `mpR.app` with `swiftc` only, bundles **zero** Python runtime or models (only lightweight plugin scaffolds under `Resources/plugins/` plus Astral `uv`), and ad-hoc signs. The bundle is built in `.build-staging/` and replaces the old `mpR.app` only after signing and verification, so a failed build leaves the previous app and the build counter alone. **Every successful build changes the version.** `CFBundleShortVersionString` is the marketing version read from `VERSION` (raised by `./deploy.command`, fallback `0.2.0`); `CFBundleVersion` is a strictly increasing integer read from and written back to `.build-number` (gitignored), so the installed app's version always differs from the last and LaunchServices/About never shows a stale build. Override either with `VERSION=` or `BUILD=` (CI sets `BUILD` from its run number). `SCMRevision` in Info.plist records the git short SHA plus a `-dirty` flag for traceability. `MPR_DEPLOY_QUIT=1 ./deploy.command` bumps `VERSION`, builds, installs to `/Applications/mpR.app`, verifies the installed bundle, and relaunches it; check the version in the app's **About mpR**, not Finder Get Info, which can lag behind a LaunchServices refresh.
