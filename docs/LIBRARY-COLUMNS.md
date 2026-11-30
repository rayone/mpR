# Library columns and file metadata: writers, purpose and use by DJ Spark

This is the canonical reference for every Library column and the file metadata behind it. Per column it gives the source field, the process that writes it, what it is for, and how the set builder uses it (**DJ Spark** is the interpreter; the deterministic planner `Planner.swift` consumes the data).

It was read from source on 2026-11-26: `Sources/Library/ColumnValues*.swift`, `Sources/App/LibraryTable.swift`, `Sources/Core/Measures.swift`, `Sources/Library/Asset.swift`, `Sources/Storage/Store.swift`, `Sources/Planner/*`, `Resources/plugins/analyzer/src/tag_writer.py`, plus `ARCHITECTURE.md` and `docs/ANALYSIS-METRICS.md`. Nothing here was measured by running the app. Accuracy of the measurements is in `docs/ANALYSIS-METRICS.md`; most are still unverified against labels.

## 1. How to read this

### Writers (the processes that put a value in a column)

| Writer | What it is | Writes |
|---|---|---|
| **Indexer** | Swift `Indexer.probe`, on import and on every rescan (files whose size and date are unchanged are not re-read) | File facts and a copy of embedded tags into `asset`, `asset_location` |
| **NativeID3Tagger / TagService** | Pure Swift ID3v2.3/v2.4 reader and atomic writer, with a retry queue (`tag_write` table) for offline or read-only files | Tag edits and ratings (POPM) back into MP3s |
| **analyzeR** | The `analyse.batch` JSON-RPC plugin (Python: Beat This!, Essentia/Discogs-EffNet heads, DCLAP, librosa, pyloudnorm). Host side: `AnalysisDecode` publishes the result | `analysis_summary` (scalars), `asset_tag` (labels), `analysis.sqlite` (curves, cues, vectors); optionally portable tags into MP3s (`tag_writer.py`) |
| **SongBench** | Optional plugin, capability `evaluate.song`, called by `LibraryStore` | `TXXX:SB_*` scores |
| **Listener** | Double-click edit, rating, confirmed key or tempo, queue play | `tech.tags`, `tech.userRating`, `tech.userKey`, `user_override`, `play_event` |
| **File system** | macOS | Size, created, modified dates (read by the Indexer) |

### Storage

- `library.sqlite`: `asset` (identity, duration, rate, channels, `tech` blob with codec facts and the tag copy), `asset_location`, `analysis_summary` (one row per audio revision, scalars), `asset_tag` (facet, tag, score, rank, source), `user_override`, `play_event`, `tag_write`, `grouping` (schema v6: saved custom Library groupings, versioned JSON).
- `analysis.sqlite`: regenerable dense data keyed by `(audio_rev, analysis_version)`: embeddings, beat and downbeat times, cues, fingerprint, per-second curves.
- Everything analytical is keyed to **audio revision** (SHA-256 of the audio payload; for MP3 the ID3 blocks are excluded). A tag-only edit leaves it unchanged. `Asset.current` returns measures only while `measures.revision == audioRevision`, so analysis of different audio never shows. Analysis below version 4 (`Measures.minimumVersion`) shows as "Update needed".

### Columns shown by default

Everything except the *optional* columns (marked ○ below). Order and grouping follow `ColumnValues.sourceGroups`, so the table, Columns panel and Filters panel agree.

### Editable cells

Only Title, Artist, Album, Genre, Year, Track, Comment and Score (`ColumnValues.editable`). Every measurement is read-only on purpose, because by hand it would disagree with the audio.

### "Planner" legend

- **Yes**: read by the planner in the way described.
- **Indirect**: only through another field.
- **No**: stored and shown, not read by the planner today.

## 2. Track & Tags

Written by the Indexer from the file's embedded tags (stored in `asset.tech.tags`, a dictionary of friendly and raw frame names). Edits go to the library copy and to the MP3 together: `LibraryStore.setField` upserts the asset and enqueues a frame write in one transaction, then `TagService.drain()` writes the MP3 atomically. Non-MP3 files are not tag-written, so their audio revision cannot shift.

| Column | Source (keys tried in order) | Writer | Purpose | DJ Spark / planner use |
|---|---|---|---|---|
| File name | last path component of the first location, else `asset.name` | Indexer | Identify the file | Names in plan notes. `Cleanup` matches `_raw`/`(copy)` name variants. `Variants` also treats names that differ only by such suffixes as one take |
| Title | `title`, `TIT2`, `TT2` | Indexer; listener edit via NativeID3Tagger | Display, search, export | None |
| Artist | `artist`, `TPE1`, `TP1`, `TPE2` | same | Display, search | None |
| Album | `album`, `TALB`, `TAL` | same | Display, search | None |
| Length | `Asset.duration` | Indexer (audio header) | Display, filters | Yes: duration and frame count drive length arithmetic, cut points and whole-song fit |
| Genre | explicit genre frame (`genre`, `TCON`, ID3v1 codes decoded); `analyzeR` fills `TCON` only when empty | Indexer; listener edit | Display, search, Avoid, style fit | **Yes, strongest style evidence**: `Genre.evidence` scores a named genre 1.0, so a tag beats the 0.9 cap of mood-table fit. The leading comma fields of a generator comment count as genre text too. Avoid removes only recordings whose own genre text names an avoided genre (never one you queued) |
| Track | `track number`, `TRCK`, `TRK` (number before `/`) | Indexer; edit | Sorting within an album | None |
| Year | `year`, `TDRC`, `TYER`, `TYE`, `date` (first four chars) | Indexer; edit | Display, filters | None |
| Comment ○ | `comments`, `COMM:`, `COMM` (line breaks shown as " · ") | Indexer; edit | Display, search | **Yes, as genre text**: the first four comma-separated fields ("English, 90 BPM, Electropop, Dark Pop") feed `Genre.evidence`; later mentions or "influences" score 0.4 and do not match. Vocal text in a comment is a label to check vocal measurements against (not yet used by code) |
| Embedded tags | count of `tech.tags` | Indexer | Show how much metadata the file carries | None (the Inspector lists the raw frames, including `TXXX:MPR_*` and `GEN_STYLE`) |

## 3. Library (mpR's own records)

| Column | Source | Writer | Purpose | DJ Spark / planner use |
|---|---|---|---|---|
| Score | `tech.userRating`, 0.0 to 10.0 in 0.1 steps (`—` is none, 0 is a real score) | Listener; `NativeID3Tagger` writes an ID3 `POPM` frame and reads it back on scan (the file wins) | Your own taste signal | Yes, small: `combinedScore` (mean of your score and the SongBench overall, whichever exist) becomes `PlanningTrack.qualityScore`, and `Planner` subtracts `0.05 × quality` from a candidate's cost. Optional evidence only |
| Plays | count of `play_event` rows for this audio revision | `LibraryStore` records a play (`Store` inserts into `play_event`) | See what you actually listen to | None |

## 4. analyzeR · Rhythm & Key

All come from one `analyse.batch` call. Beat This! (`final0`, MPS with CPU fallback, DBN post-processor off) gives beats and downbeats. Stored in `analysis_summary`; the beat and downbeat times themselves are in `analysis.sqlite`.

| Column | Field | Method | Purpose | DJ Spark / planner use |
|---|---|---|---|---|
| BPM | `bpm` | Energy-weighted median inter-beat interval, folded into 75–150. A tempo you confirm (`user_override`) replaces it and is trusted. analyzeR also writes `TBPM` (rounded) into MP3s; an existing different `TBPM` is kept and the estimate goes to `TXXX:mpR.inferred.bpm` | Mix compatibility, sorting, filters | **Yes**: beat-matched blends need tempos within 6% (half/double allowed); the incoming tempo is nudged by at most 6%; bar length = 60 / bpm × meter |
| BPM confidence ○ | `bpmConfidence` | Share of intervals within 2% of the median | Trust indicator | **Yes**: ≥ 0.5 sets `bpmConfident`, one half of `hasTrustedGrid` (the other: downbeats exist). No trusted grid, no beat-matched blend |
| Grid stability ○ | `beatStability` | `1 − std(ibi)/mean(ibi)` | Trust indicator | **Yes**: both tracks need ≥ 0.9 for a beat-matched blend |
| Beats | `beatCount` | Beats in the reported grid | Sanity check | No |
| Meter ○ | `meter` | Modal downbeat spacing; only 2, 3, 4, 6, 8 or 12 with at least half the spans agreeing; empty otherwise | Bar length | **Yes**: both tracks must match (default 4); sets blend length in bars. Most test tracks report none, so the planner falls back to 4 |
| Key | `key`, `scale`, `camelot`, `keyConfident`. A key you confirm (`tech.userKey`) wins. Shown with `?` when not confident. analyzeR writes `TKEY` only when `key_confident` | Deezer S-KEY (`skey.onnx`, harmonic VQT + ChromaNet ConvNeXt over 24 major/minor classes; Krumhansl fallback) | Harmonic mixing | **Yes**: `Planner` adds a clash cost beyond 1 Camelot step, and `Transitions` only trusts keys when `hasTrustedKey`; clashing keys cap overlap at 1.5 s, which becomes a clean handoff |
| Key correlation ○ | `keyCorrelation` | S-KEY de-softmaxed winning key probability (or Krumhansl correlation on fallback) | Trust indicator | Indirect: ≥ 0.4 is part of `key_confident` |
| Tonal ○ | `tonalProb` | Essentia `tonal_atonal` head (column 0 of exported ONNX graph) | Trust indicator | Indirect: below 0.5 forces the key to not-confident |
| Tuning (cents) ○ | `tuningCents` | librosa `estimate_tuning` on STFT magnitude | Info | No |

## 5. analyzeR · Energy, Dance & Mood

| Column | Field | Method | Purpose | DJ Spark / planner use |
|---|---|---|---|---|
| Energy | `energy` (mean) plus the per-second curve in `analysis.sqlite` | 0.5 × loudness (−40 to −10 dB) + 0.3 × onset rate (÷6) + 0.2 × centroid (÷5000 Hz). A heuristic, not a perceptual model | The energy arc | **Yes, the main fit**: the per-second curve is rescaled to the library's own 5th–95th percentile and matched to the cue energy shapes (Build, Hold, Ease, Peak, Chill). Also drives the timeline graph. A `user_override` can scale it |
| Energy band ○ | `energyBand` low/mid/high (cuts at 0.35 and 0.6) | derived | Filtering | Indirect only (filters, grouping) |
| Dance | `danceabilityDFA` × 100 | Streich and Herrera DFA ÷ 4, Numba. Also written as `TXXX:MPR_DANCEABILITY` | Info, filtering | No. DFA values are not verified against the reference app |
| Danceability ML ○ | `danceabilityML` | Mean `danceable` probability, Essentia head | Info | No |
| Dance band ○ | `danceBand` | derived bucket | Filtering | No |
| Mood | `primaryMood`, else the highest `vibe` key | Strongest label of the mood heads and `mtg_jamendo_moodtheme`; written to `TMOO` when empty | Display, search | See `vibe` below |
| Style | `primaryStyle` | Top Discogs `Genre---Style` label (400 classes; cutoff 0.15, at most five tags in `asset_tag`) | Display, search | **Yes, fallback only**: when a file has no explicit genre text, `TrackBuilder` adds `primaryGenre`, `primaryStyle` and the six best-ranked `style`, `genre` (Jamendo) and `mtt` tags as weak genre evidence. Fallback evidence is weak (0.4), so it never outranks a genre tag |
| Analysed genre ○ | `primaryGenre` | Genre half of the top Discogs label | Display | Same fallback as Style |
| Aggressive / Happy / Party / Relaxed / Sad ○ | `moodAggressive`, `moodHappy`, `moodParty`, `moodRelaxed`, `moodSad` | Five Essentia mood heads; written as `TXXX:MPR_MOOD_*` | Display, filtering | **Yes**: they fill `vibe` as `aggressive`, `uplifting`, `energetic`, `calm`, `dark`. The planner's eleven descriptors (`MoodDescriptor.all`) are those plus mood tags |
| Approachability ○, Engagement ○ | `approachability`, `engagement` | Regression heads | Info | No |
| Texture ○, Acoustic ○, Electronic ○ | `textureBucket`, `acousticProb`, `electronicProb` | `mood_acoustic` and `mood_electronic` heads | Sound character | No |
| Timbre ○, Brightness ○ | `timbreBucket`, `timbreBrightProb` | `timbre` head | Sound character | No |
| Onsets / s | `onsetRateHz` | Mean of the per-second onset rate | Info | Indirect: it is one third of the energy formula |
| Centroid Hz | `spectralCentroidHz` | Mean of the per-second centroid | Info | Indirect: part of the energy formula |

**How `vibe` is used.** `Planner.vibeCost` and `Genre.fit` score each track against the mood words in a cue. Ranks are calibrated per library: each descriptor is replaced by its rank among planned recordings (skipped under 12 scored recordings), so "dark" means the darkest available. `Genre.profiles` is a hand-written table mapping a style to descriptors (trap = dark, aggressive, driving, tense). It is not a trained model.

**Hidden label rows.** `asset_tag` holds five facets from the single Discogs-EffNet backbone pass: 400 Discogs styles (`facet="style"`), 87 Jamendo genres (`facet="genre"`), 56 mood/theme labels (`facet="mood"`), 50 MagnaTagATune tags (`facet="mtt"`), and 40 instruments (`facet="instrument"`). All five are shown in the Inspector under **Measured tags**, written to MP3 files as `TXXX:MPR_DISCOGS_STYLES`, `MPR_JAMENDO_GENRES`, `MPR_MOOD_THEMES`, `MPR_MTT_TAGS`, and `MPR_INSTRUMENTS`, and `style`/`genre`/`mtt` supplement `TrackBuilder`'s `genreWeak` when a file lacks an explicit genre tag.

## 6. analyzeR · Vocals & Structure

| Column | Field | Method | Purpose | DJ Spark / planner use |
|---|---|---|---|---|
| Vocals | `vocalClass` instrumental / sparse / vocal. Cutoffs: `instrumental` below 5% of patches above 0.55, `sparse` below 40% | EffNet `voice_instrumental` per patch; `TXXX:MPR_VOCAL_PRESENCE` | Request filtering | **Yes**: the *vocal policy* from DJ Spark's description (`instrumentalOnly`, `vocalOnly`, `preferInstrumental`, `preferVocal`) filters or scores tracks through `Planner.vocalCost` and the eligibility rules |
| Vocal % ○ | `vocalPct` | Share of voiced patches | Info | **Yes**: fallback mean when the per-second vocal curve is missing |
| Vocal gender ○ | `vocalGender` (female/male/duet/instrumental). Gender is classified only where voice ≥ 0.55; both ≥ 0.6 on a quarter of patches means duet | EffNet `gender` head; `TXXX:MPR_VOCAL_GENDER` | Request filtering | **Yes**, for `femaleOnly` / `maleOnly` eligibility in `Planner.swift`. (`docs/ANALYSIS-METRICS.md` still says "not yet consumed"; the source disagrees. That doc needs a fix) |
| First vocal (s) ○, Last vocal (s) ○ | `firstVocalSec`, `lastVocalSec` | From the voice curve | Find vocal-free intros and outros | No. The vocal curve itself (`vocalSeries`) is used for vocal overlap in `Transitions.choose` |
| Intro ○ | `introKind` (hard beat, build, pad, ambient, vocal pickup) | mpR rules on the first 12 audible seconds | Inspector info | No |
| Ending ○ | `endingKind` (fade, abrupt, resolved, truncated, unknown) | mpR rules on the last 12 audible seconds | Transition choice | **Yes**: abrupt or truncated gives a clean cut; resolved with little outro keeps its ending; fade lets the next song come in under it for at least 8 s; abrupt endings are only de-clicked |
| Lead silence (s) ○, Trail silence (s) ○ | `leadingSilence`, `trailingSilence` (RMS under −60 dBFS in 50 ms windows) | analyzeR | Default entry and exit | **Yes**: default entry and exit points, and whether a song "reached its ending" when deciding fade or de-click |

The per-second **sections, entry cues and exit cues** have no column. They live in `analysis.sqlite` (`cues_json`, from MFCC and chroma novelty, scored by downbeat and section boundary). The planner uses the best three entry and three exit cues per song. You can lock cues with a `user_override`.

## 7. analyzeR · Loudness

| Column | Field | Method | Purpose | DJ Spark / planner use |
|---|---|---|---|---|
| LUFS | `lufs` | pyloudnorm BS.1770 integrated loudness | Level matching, filters | Indirect: it is part of the energy formula. The planner has no direct gain-match step in the code read |
| LUFS body ○ | `lufsBodyP90` | 90th percentile of 3 s block loudness | Info | No |
| True peak | `truePeakDb` | 4× soxr on windows over −3 dBFS | Clipping risk | No |
| Sample peak ○, Clipped samples ○ | `samplePeakDb`, `clippedSamples` | numpy | Quality check | No |
| LRA | `lraLU` | EBU R128 loudness range from 3 s blocks | Dynamics | No |

## 8. SongBench (optional plugin)

| Column | Source | Writer | Purpose | DJ Spark / planner use |
|---|---|---|---|---|
| SongBench | `TXXX:SB_SCORE_OVERALL` (1–10) | SongBench `evaluate.song`, saved as `SB_*` tags in MP3s. A score in the file wins over `tech.songBenchComputed` | A model's quality score | Yes, small: half of `combinedScore`, so it lowers a candidate's cost by `0.05 × quality`. (`ANALYSIS-METRICS.md` says `qualityScore` is not populated; `TrackBuilder` does populate it from `combinedScore`.) |
| SB melody, arrangement, musicality, vocal, instrumental, mixing, structure ○ | `TXXX:SB_<PART>` | SongBench | Part scores for review | No |

## 9. File & Technical

Written by the Indexer from the audio header (`Indexer.probe` reads codec, rate, channels, frames, bit rate and embedded tags through AudioFile) and the file system. It computes the audio revision. Nothing is copied or moved.

| Column | Field | Purpose | DJ Spark / planner use |
|---|---|---|---|
| Format | codec · rate · channels · bit depth or kbps | Quality overview | None |
| Sample rate, Channels, Bit depth, kbps | `sampleRate`, `channels`, `tech.bitDepth` ("Compressed" for lossy), `tech.bitrateKbps` | Filters, `Cleanup` picks the better duplicate by quality | Rate and frames drive the renderer's timing (one 48 kHz output clock; source rates converted) |
| Size | first location's size | Cleanup keeps the smaller duplicate on a tie | None |
| Created, Modified ○ | location `created` (earliest copy) and `modified` (latest). Modified drives rescan change detection | File system | None |
| Locations | every location's path, bookmark, size, availability (`asset_location`) | Finds moved files via the bookmark; lists copies | Yes, indirectly: only an available location can be played, so unavailable files cannot be chosen |
| Status | Ready or Unavailable | Missing volume or file | Same: unavailable tracks are not planned |
| Analysis | Analysed or Pending (`hasPlanningAnalysis`, version ≥ 4) | Shows what still needs analysing | Yes: tracks with no analysis are not specially protected. They carry the flat energy penalty and have no grid, key or cues |

## 10. Metadata with no column

| Data | Where | Writer | Used by planner |
|---|---|---|---|
| Audio revision | `asset.revision` | Indexer (SHA-256) | Keys every analysis row |
| Variant family (`familyID`) | `asset.family`, computed by `Variants` | CHROMA-CENS fingerprint, plus name rules | Yes: repeats of a family are penalised; it never merges or removes audio |
| Fingerprint | `analysis_summary.fingerprint` | analyzeR | Yes (`Variants` only) |
| DCLAP window vectors | `analysis.sqlite:dclap_windows_f16` | analyzeR | Yes: `SoundScorer` embeds the cue text (`embed.text`) and `Genre.fit` mixes the best window score |
| EffNet mean and windows, sub-bass curve | `analysis.sqlite` | analyzeR | No |
| Per-second energy, vocal, RMS, onset, centroid curves | `analysis.sqlite` | analyzeR | Energy and vocal: yes. The rest: no |
| `banned`, confirmed BPM, key, `vibe`, `energyScale`, locked cues | `asset.banned`, `user_override` | Listener | Yes: `TrackBuilder` applies them over measurements |
| `asset_tag` facets (`style`, `genre`, `mood`, `mtt`, `instrument`) | `library.sqlite` | analyzeR; a `user` row survives reanalysis | `style`, `genre`, `mtt`: fallback genre evidence. `mood`: feeds `vibe`. `instrument`: display only. No table column; shown in the Inspector under Measured tags and written to MP3s as `TXXX:MPR_*` frames |
| Analysis failures | `analysis_failure` | analysis host | No (shown in the UI) |

## 11. What DJ Spark itself sees

The AI DJ (`planR`, default model Spark-X2.6-1.7B, INT4, MLX) **never sees the library, a column or an audio file**. Its input is your sentence; its output is stages, styles, moods, excludes, vocal, transition and repeat preferences and verbatim duration and deadline phrases. Swift (`SetSpec.resolve`, `BriefParser`, `ClockPolicy`) turns them into cues. The planner then reads the columns above. So the columns shape the result in three ways:

1. **Vocabulary**: genre suggestions come from the genre tags and generator comments in your library (`TagVocabulary`); mood suggestions are the eleven measured descriptors, counted by how many recordings score at least 0.6.
2. **Eligibility**: Avoid, vocal policy, banned and availability decide which tracks may play at all.
3. **Cost**: energy fit, mood and style fit, key and tempo agreement, transition risk, cut distance, cue distance, variant repeats and the small quality bonus decide which fit best (beam search, 8 states, 14 candidates per step).

### Fields the planner does not use yet

Beats, tuning, LUFS body, true peak, sample peak, clipped samples, LRA, intro kind, first/last vocal second, approachability, engagement, acoustic, electronic, timbre, texture, dance (DFA and ML), energy and dance bands, instruments, sub-bass curve, EffNet vectors, SongBench part scores, plays, size, format, tags other than genre/comment, and **Library groupings** (groupings are a Library browse and 1-click queue tool; DJ Spark / `Planner.swift` does not read them yet). `Energy` is used through its per-second curve, not the mean shown in the column.

### Changes made after the first version of this document (2026-11-26)

Measured on the development library (187 reachable files of 226 analysed revisions, M5 MacBook Air). The 174 key-labelled tracks are the ones whose generator metadata states a key (155 from the `K:` header of `TXXX:GEN_ABC_SCORE`, 19 from "key is X, scale is Y" comments). A generator's stated key describes the prompt, not necessarily the audio, so these are weak labels.

| Change | Result |
|---|---|
| **Key detector: Krumhansl → S-KEY** (`skey.onnx`, MIT, 338 KB) | Exact key: 102/174 (58.6%) → 140/174 (80.5%). Within one Camelot step: 139/174 (79.9%) → 171/174 (98.3%). Median 561 ms against 6,404 ms per track on one CPU thread. EDMA, Temperley and Sha'ath profiles scored 55.2%, 44.3% and 50.0% exact |
| **`tonal_prob` read the wrong column** | `tonal_atonal-discogs-effnet-1.onnx` puts the tonal activation in column 0, while its JSON lists `atonal` first and `tonal` second. `POSITIVE` pointed at column 1, so `tonal_prob` was 0.003 to 0.43 (mean 0.10) and `key_confident` was false for all 226 revisions. A synthetic C-major triad scores 0.996 in column 0. After the fix 220 of 226 revisions are confident. The cause of the swapped columns is not established; it is a measured property of this export |
| **Two new tag heads on the existing backbone pass** | `mtg_jamendo_genre` (87 genres, `facet="genre"`) and `mtt` (50 MagnaTagATune tags, `facet="mtt"`). Each costs about 0.1 ms per track on CPU |
| **Intro kind** | HPSS now runs on the first 12 audible seconds only, because `intro_kind` is the only reader of the percussive part. The sections that used it before are unchanged. Its output has not been compared with the full-track version |
| **Tuning** | Estimated from an STFT magnitude instead of the waveform: 10.7 ms against 171.7 ms, same value (1.0 cents) on the one track compared |

What was **not** measured: whether the S-KEY keys are right on audio whose key you know independently (only generator labels were available); accuracy of the Jamendo and MTT tags (no labelled set; the cutoffs 0.15 and 0.20 are guesses); the cost on an M3 with 8 GB; the full 3-track `analyse.batch` took 8.8 s wall time on this Mac with three workers, which includes model loading.

### Does mpR notice that these are missing and re-analyse?

**Yes.** On launch and on rescan, `LibraryStore.idsNeedingAnalysis` checks `Asset.needsAnalysis`, `Store.analysedRevisions(version:requiredFacets:)` (which requires `style`, `genre`, `mood`, `mtt` and `instrument` in `asset_tag` alongside `analysis_summary` and `analysis.sqlite`), and DCLAP embeddings.

What happens:
- **New, unanalysed, or incomplete files** (including any file analysed before `mtg_jamendo_genre` or `mtt` were added, or missing any scalar in `Measures.missingMetrics`) are automatically queued when `analyzeR` is installed.
- **The development library was backfilled by a one-off script** (`scratch/backfill_key_and_tags.py`, not part of the app): S-KEY keys for the 187 reachable files, `tonal_prob` and the two tag facets for all 226 revisions, using the stored EffNet embeddings. Because all 226 revisions now have all five required facets, mpR will not re-run them unnecessarily on launch. 39 revisions have no reachable file, so they kept their old key (S-KEY still to be computed for them) and got `tonal_prob` and the new tags from stored embeddings.
- **Future optimisation for 10,000-track libraries:** Today, a missing facet triggers a full `analyse.batch` for that track (~0.76 tracks/s on this Mac). A future improvement could run newly added EffNet heads directly from the cached `effnet_windows_f16` in `analysis.sqlite` (~0.4 ms/track) without re-decoding audio.

### Known gaps found while writing this

- `docs/ANALYSIS-METRICS.md` marks vocal gender as "not yet consumed" and `qualityScore` as "not populated", but `Planner.swift` and `TrackBuilder.swift` use both. It also says tags are read by mutagen (`worker/tags.py`). That is wrong: nothing in `Sources` calls `worker/tags.py`. Reading is Apple AudioFile and AVFoundation (`Indexer`); the app's own tag reads and writes are `NativeID3Tagger`; mutagen only writes, inside two plugins. See section 12.
- Label cutoffs for mood, style and instruments are guesses, not fitted to a labelled set. The mood-to-style table (`Genre.profiles`) is hand-written.
- Few measurements have been checked against labels. See `docs/ANALYSIS-METRICS.md` for what has.
- The comment text is a label source for vocals that no test uses yet.

## 12. Who reads and writes tags: AudioFile, NativeID3Tagger, mutagen

Checked in source on 2026-11-26. No test was run for this section.

| Job | Implementation | Where |
|---|---|---|
| Read tags at import and rescan | Apple AudioFile info dictionary, plus AVFoundation ID3 metadata for frames the dictionary omits (`Indexer.embeddedID3Tags`). The result is the `tech.tags` copy behind every tag column | `Sources/Library/Indexer.swift`, `LibraryStore` tag-read task |
| Read ratings (POPM), frames and tags for edits and verification | `NativeID3Tagger.readRating`, `readFrames`, `readTags` (pure Swift) | `Sources/Storage/NativeID3Tagger.swift`, called from `TagService` |
| Write listener edits, ratings, queued retries | `NativeID3Tagger.writeFrames`, `writeRating`, `writeTags` through `TagService`; atomic temp copy and replace, audio revision checked | `TagService.swift` |
| Write analysis tags (`TBPM`, `TKEY`, `TMOO`, `TXXX:MPR_*`) during `analyse.batch` | **mutagen**, inside the analyzeR plugin | `Resources/plugins/analyzer/src/tag_writer.py` |
| Write `SB_*` scores | **mutagen**, inside the SongBench plugin; handles MP3, WAV, MP4 and FLAC | `Resources/plugins/songbench/src/score_tags.py` |
| `worker/tags.py` ("Tag read/write for mpR (mutagen)") | Legacy. No Swift or build script references it. `TagService.swift` line 19 still names it in a comment | `worker/tags.py` |

So the answer to "NativeID3Tagger or mutagen" is both, split by process:

- **The app never uses mutagen.** It reads tags with Apple frameworks and writes them with `NativeID3Tagger`. mpR works without any plugin installed.
- **Mutagen lives in plugins only**, which keeps the standalone-plugin rule (each works from the CLI without mpR) and lets SongBench write non-MP3 formats. `NativeID3Tagger` handles ID3 in MP3 only.
- **Two writers can touch the same file.** analyzeR and `TagService` both write ID3 frames. Both are atomic and preserve unrelated frames, and `NativeID3Tagger` preserves `TXXX:SB_*`, `APIC`, `COMM`, `GEN_STYLE` and other apps' `POPM` byte for byte. Nothing in the code I read serialises them against each other. That is a risk, not a measured bug.
- **Cross-check exists.** `Tests/Tags` and the development log say ratings and scores written by the Swift tagger were read back by a separate mutagen process. I did not rerun them.
- **Stale mentions to fix:** `docs/ANALYSIS-METRICS.md` line 161, the `worker/tags.py` comment in `TagService.swift`, and the `mutagen 1.47.0` pin in that doc's version list (it applies to the plugins, not the app).
