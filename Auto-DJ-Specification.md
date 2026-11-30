# Automated DJ for personal music libraries

**Product and engineering specification · Version 1.2 · implementation baseline · 15 November 2026**

> **Baseline note:** This is the original v1.2 product specification. Several implementation choices have evolved — see [`ARCHITECTURE.md`](ARCHITECTURE.md) for the authoritative as-built system and [`docs/PLUGINS.md`](docs/PLUGINS.md) for the JSON-RPC 2.0 plugin contract. Specifically: persistence uses a thin `libsqlite3` wrapper (`library.sqlite` + `analysis.sqlite`) rather than GRDB; the UI is a single-window `RootView` rather than a 4-view sidebar; live Audio Units run natively in `AVAudioEngine` while VST3 hosting/inspection runs out-of-process via the Spotify `Pedalboard` plugin (`v0.9.26`, `GPL-3.0-only`); audio analysis & DCLAP sound embeddings live in `analyzeR` (`Resources/plugins/analyzer`); the AI DJ interpreter lives in `planR` (naming the DJ after whichever local LLM is configured); network casting lives in `streamR`; and `mpR.app` itself ships zero bundled Python runtimes or models, provisioning each plugin on first-use confirmation.

A listener adds music files or folders from any accessible location and describes a session in their own words. The player analyses the recordings, finds material that fits, and performs a continuous mix of the requested length. Most tracks may be original AI generations with filenames such as “take_042.wav”. A file with audio and no tags is a fully supported input.

> “Give me 45 minutes of dark, driving electronic music. Start energetic, calm down in the middle, then build back up. Keep the transitions subtle.”

Success means the listener can hear the requested shape in the finished set. The opening should sound energetic from its first audible passage. The middle should feel calmer even when playback volume is matched. The final build should arrive before the session ends. A plausible list of titles is insufficient to establish any of these outcomes.

## 1. Listener workflow

1. **Select libraries.** A library is a named collection of individually added files and indexed folders, all referenced in place. Allow multiple libraries per session, recursive indexing, and overlapping folder selections. Display the number of unique playable recordings, analysis progress and unavailable files. Store original paths and access bookmarks; display tag-write status per location.
2. **Analyse once.** Start work immediately. The listener can prepare a request while analysis runs. Show how much material is ready for planning. An item with usable mood and loudness measurements may participate in a simple segue while deeper rhythmic analysis is pending.
3. **Describe the set.** Accept natural language or equivalent controls for duration, vibe, energy over time and mixing style. Show the interpreted request as editable words and a time-based curve. Offer flat, build, cooldown, valley, waves and custom shapes. Allow individual points to be moved, added or held.
4. **Preview or play.** Show planned length, energy curve, source filenames or user titles, audible ranges, and transitions. Offer a short audition of the opening, the lowest-energy passage, the final peak or any handoff. Play should work without opening the editor.
5. **Steer and save.** Support skip, replace upcoming track, “less intense from here”, extend session, and save/replay. A saved mix retains its source regions, track order, transition automation and asset revisions. “Another mix like this” retains the brief and searches for a new plan.

**Proposed baseline:** native Apple silicon macOS, user-selected files and folders on accessible volumes, on-device analysis and playback. Global streaming catalogues, track identification, artist popularity and embedded generator prompts are unnecessary dependencies. A generation prompt or title, if present, can aid search. Audio evidence and user corrections determine eligibility.

### Four main views

Use four destinations in a collapsible sidebar. One main view occupies the window at a time. Keep a compact transport with play/pause, skip, time and output selection available throughout; allow it to fade in fullscreen. Preserve the active set and playhead when navigating.

| View | Main interaction |
|---|---|
| Library | Add files and folders, browse or audition passages, see indexing and tag-write status, and export tracks or playlists. Open detailed analysis in a contextual inspector. |
| Set Designer | Write the brief, draw or edit the timed energy curve, compare it with the predicted set, and audition or replace a passage or handoff. |
| Live Mix | Follow the current and incoming decks, cue points, waveforms, transition and queue. Steer the remainder of the set, change an upcoming handoff or open the master effects rack. |
| Visualizer | Watch the finished mix in a dedicated audiovisual view. Provide windowed, fullscreen and detachable second-display presentation so the operator can keep Live Mix on the main display. |

### TokyoNight Day and Night

Offer **Follow System** (initial setting), **TokyoNight Day** and **TokyoNight Night** under Appearance. Follow System maps macOS light to Day and dark to Night. Persist an explicit override across launches. Apply the selection to Library, Set Designer, Live Mix, Visualizer, inspectors, controls, sheets and detached displays. Resolve one set of semantic colours for SwiftUI and Metal. A live appearance change updates open windows on the next display update while preserving audio transport, queue, selected cues and spectrogram history.

| Semantic role | Day | Night |
|---|---|---|
| Canvas | #e1e2e7 | #1a1b26 |
| Primary foreground | #3760bf | #c0caf5 |
| Selection accent | #2e7de9 | #7aa2f7 |
| Deck A | #007197 | #7dcfff |
| Deck B | #8c6c3e | #e0af68 |
| Target energy curve | #9854f1 | #bb9af7 |

Use the foreground for the achieved energy curve. Differentiate target and achieved curves by line style and direct labels, and identify decks with A/B labels. Derive readable control, grid and heat-map colours per appearance. In Day, strong spectral energy becomes darker or more saturated against the light canvas; in Night it becomes brighter. Preserve the same dB scale, geometry, deck mapping and calibration in both. Test representative screenshots with Increase Contrast and reduced motion. Palette references: [TokyoNight Day](https://github.com/folke/tokyonight.nvim/blob/main/extras/alacritty/tokyonight_day.toml) and [TokyoNight Night](https://github.com/folke/tokyonight.nvim/blob/main/extras/alacritty/tokyonight_night.toml).

### Visualizer behaviour

The default fullscreen presentation is a low-angle 3D spectral waterfall. Its horizontal axis is log frequency, height is master spectral level, and depth is elapsed history. Keep the camera fixed by default. During a blend, colour each frequency band by the relative post-fader contribution from decks A and B. Measure height independently from the post-effects master to retain cancellation and master processing. Keep the master colour neutral when deck attribution is unavailable. Low-angle, overhead and front views share the same timestamped analysis. Reduced motion selects the front view with restrained decay. The inspector uses the combined flat presentation described below.

Show a live EQ-style spectrum above a scrolling spectrogram. Both plots share a horizontal logarithmic frequency axis, low to high. The top trace shows current level by frequency; history flows down from the top of the lower plot, with the theme-specific colour ramp encoding level. Use the active theme canvas, a fine high-contrast trace, a restrained heat map and sparse frequency marks. Allow spectrum only, history only, or combined view, with adjustable history duration and peak hold. The display is read-only. During a blend, optional deck overlays show each deck after its gain and EQ; the master trace shows the result after master effects.

Compute windowed FFTs on timestamped PCM off the render callback using Accelerate/vDSP; draw the trace and a circular history texture with MetalKit. Use the post-effects master signal before local mute. The view must work with an unanalysed file from the first audible buffer. Provide adjustable visual delay for buffered network outputs. Preserve fullscreen and detached display modes. Target 1080p at 60 fps on the base M3; verify frame times and audio underruns during a two-deck blend and concurrent indexing. Under load, drop visual updates first.

### Standalone import contract

The installed player must be able to build its entire DJ index from audio on a base M3 Mac. On first launch, the listener can disconnect the network, select a folder of untagged MP3s and create a timed, mixed session. Ship the required analysis code, model weights, text tokenizer and configuration with the offline-capable installation. The player owns model execution and job scheduling. A separate bundled helper process is acceptable. A generator, tagger, DAW, user-installed Python environment, model-server app, paid plug-in or first-run model download cannot be a prerequisite.

Decode each file and assign a local asset ID. Derive duration and source timing from the decoder, validate cue timing against decoded playback for variable-bitrate files and encoder delay, then analyse the audio for the fields in section 3. Generate passage embeddings and energy trajectories, beat and downbeat maps, structure and vocal estimates, loudness and transition candidates locally. Provide the matching local text encoder or equivalent local mapping for vibe requests. The player alone must turn a request into a playable plan. Report low-confidence fields and choose a suitable transition; beatless music remains usable.

Persist results in the player's own versioned index and automatically write portable summaries to the source file’s tags after analysis and user corrections. A compatible analysis record from the generator may save work after verifying the audio revision and analysis configuration. Missing, incomplete, stale or incompatible records trigger local analysis of the affected fields. SongBench scores may optionally rank alternative takes. Core DJ eligibility and ranking must work when every track has an unknown quality score.

## 2. What a request means

| Input | Interpretation |
|---|---|
| Libraries and duration | Search only selected, available libraries. Duration measures audible session time, including overlaps once. Pause suspends session time. An “until” request sets a local clock deadline. Pause consumes time before that deadline. |
| Vibe | A set of independently weighted qualities such as dark, warm, dreamy, tense, playful, organic or cinematic. Qualifiers may apply globally or to a particular stage. |
| Energy | Perceived drive or intensity on a normalized scale. Rhythm, attack, density, bass movement and arousal provide evidence. Playback gain remains independent. |
| Stages | Time-ordered targets with a start time, end time, target range and shape. “Calm from minute 15 to 25” creates a sustained interval. “Start building at minute 25” anchors the onset of the rise. |
| Selection preferences | Optional texture, instrumentation, genre, rhythmic feel, vocal preference, variety and repeat policy. “Prefer instrumental” is soft. “Instrumental only” excludes passages or tracks with uncertain vocal status according to the selected whole-song or excerpt policy. |
| Performance preferences | Whole songs or DJ edits, preferred transition style, and ending policy. Default to gentle edits at musical boundaries, low-effect transitions, no repeat of the same asset, and a resolved ending. Offer an explicit exact-stop option. |

**Interpretation contract.** Preserve the original text and distinguish user-specified constraints from inferred defaults. Interpret “dark” primarily as a vibe and “calm” as lower activation; allow both at once. Resolve vocabulary through an editable descriptor dictionary, an audio–text model validated on the target library, or user-selected reference tracks. Ordinary audio-only embeddings support similarity to an audio reference; free text needs a separate mapping. The player includes an offline request interpreter that translates prose into validated controls. It must never invent an audio measurement, filename or feasible duration.

### Offline request interpreter and clock policy

“Play an uplift trance set which tails off to dark ambient pads until 00:30” produces an opening and main style of uplifting trance, a gradual late transition, a dark ambient ending with sustained pads, and the original deadline phrase. The text model extracts these fields. Swift validates them, resolves time and schedules playback. The passage search ranks the sound of the recordings. Keep the original wording and expose inferred stage timing for editing. Never submit the library or its audio to the interpreter.

Represent the ending as one of duration, local deadline or earliest of both. Store duration in seconds; store a deadline as a resolved instant plus the originating time zone and display it with its date. Resolve a bare clock time to its next local occurrence at request acceptance. Use the system calendar for midnight and daylight-saving transitions; surface the resolved time before playback when a local time repeats or does not exist. A duration-only request pauses its audible clock. On resuming a deadline request, replan the remaining time; if the deadline has passed, finish the session without starting a new track. Apply the deadline to local programme output. Receiver buffering affects the audible endpoint and must be identified when displaying a network finish estimate.

At 23:40 in Perth, “for 1 hr 20 mins” gives 4,800 audible seconds; “until 00:30” gives 3,000 seconds until the next calendar day. An explicit “whichever comes first” selects the earlier limit. For an ambiguous “80 minutes or until 00:30,” show the two end times and an editable ending rule before committing. Keep the most recent valid brief if an edit fails validation.

**Interpreter candidates.** Evaluate Spark-X2.6-1.7B first with thinking disabled; compare Gemma 4 E2B in text-only mode and retain Qwen3.5-2B 4-bit MLX as a reference. Bundle the selected interpreter and its required runtime assets with the offline installation. Load on demand and release after a validated brief when memory pressure warrants it. Keep request interpretation separate from audio embeddings and background music analysis. [Spark MLX integration](https://github.com/XHToken/Spark-MLX-LLM) · [Gemma 4](https://ai.google.dev/gemma/docs/core) · [Qwen MLX checkpoint](https://huggingface.co/mlx-community/Qwen3.5-2B-4bit)

**Example interpretation.** For the opening brief, the following positions and numbers are proposed defaults since the listener specified only the order and duration. The controls must let them change these before or during playback.

| Session time | Audible intention | Candidate evidence |
|---|---|---|
| 0–8 min | Begin driving; hold around 0.80 energy | Choose an energetic entry cue. Avoid spending the first two minutes inside a quiet intro. |
| 8–18 min | Descend toward 0.35 | Progressively thinner arrangements or gentler attacks. Keep dark timbres so the session still feels related. |
| 18–25 min | Hold the low point around 0.30–0.40 | Sustain a lower-intensity passage. A brief breakdown followed by an immediate drop cannot cover this stage. |
| 25–42 min | Rebuild toward 0.85 | Increase rhythmic drive and density across several phrases. Reserve a credible peak for late in the set. |
| 42–45 min | Deliver the peak and finish deliberately | Choose a closing phrase with a usable ending near the deadline. |

## 3. Library analysis and persistence

Run decoding and inference in resumable background jobs. Begin with standard decodable WAV, AIFF, FLAC, MP3 and AAC/M4A inputs; verify each format with fixtures on the deployment target. Preserve the original channels and resolution on the playback path. Resample separate analysis copies to each algorithm’s required input. Use source-frame positions or an equivalent exact timebase for every stored region.

| Record | Fields and extraction | Decision it supports |
|---|---|---|
| Asset and revision | Stable local ID, library memberships, file locations, size, audio-payload digest independent of tags, decoded duration, channels and sample rate. Detect renames and multiple paths to identical bytes. | Keep one playable candidate for an exact copy; invalidate stale analysis when audio changes. |
| Sound identity and variation | Audio embedding, section summaries, acoustic fingerprint and optional user-linked generation family. Suggest near variants by multiple signals, including aligned audio similarity or repeated motifs. | Avoid playing five nearly identical generations. A similarity score alone may group candidates for review; it must never automatically delete or merge audio. |
| Vibe and energy | Time series of valence, arousal, mood scores, perceived drive, timbre and instrumentation. Estimate energy combining perceptual outputs with onset density, rhythmic strength and spectral features. Aggregate robustly by section. | Distinguish “same atmosphere, lower energy” from a genre switch. Use confidence and human listening labels to calibrate the scale on generated music. |
| Rhythm and harmony | Beat and downbeat timestamps, local tempo and stability, alternative half/double tempo, meter estimate, key confidence and local chroma. | Establish whether passages can sustain a beatmatch or a melodic overlap. Ambient, rubato or changing-meter audio remains eligible for other techniques. |
| Structure and vocals | Section boundaries, optional labels, vocal activity, instrumental runs, first/last audible events, endings, candidate entries/exits and protected phrases. | Find a point that delivers the target energy immediately, avoids overlapping leads and preserves a musical ending. A confident boundary is useful even if the section name is uncertain. |
| Loudness and condition | Integrated and short-term loudness, true peak, silence, abrupt endings, clipping indicators and decode failures. | Choose gain trim, reserve overlap headroom, and downgrade unsuitable cue points. An abrupt ending may support a cut even when it cannot support an outro blend. |
| User knowledge | Editable tags, preferred entry/exit, energy or mood correction, protected region, bans and family links. Keep provenance and time scope. | Manual corrections survive reanalysis. If a changed revision invalidates a time-based correction, flag it for review. |

### Implementation and model selection

Use Swift and SwiftUI for the app and planner, AVAudioEngine for two-deck playback, SQLite through GRDB for persistence, and Accelerate plus MetalKit for the visualizer. Reuse the existing processed-PCM output path where available. Host AU through the native audio path; isolate VST3 hosting behind a C++ boundary. Keep the existing Python PoC as the analysis reference. A bundled worker or a verified native conversion can provide offline inference. Pin each selected runtime, preprocessing procedure, model revision, tokenizer and licence in the release manifest.

| Capability | First implementation | Selection decision |
|---|---|---|
| Energy, rhythm descriptors and local harmony | Reuse the PoC’s librosa, NumPy, SciPy, soundfile and soxr analysis. Compute passage energy and slope; retain the pre-calibration measurements. | Compare loudness-matched passages against listener labels. Keep uncertain key or tempo optional. |
| Text-to-passage retrieval | Evaluate LAION-CLAP Music with paired audio and text encoders against descriptive tags and the existing mood heuristic. | Compare retrieval on user-authored prompts. FIGMA is a research challenger; its published checkpoint has non-commercial terms. Verify the full selected model runs offline and matches its reference on real music. |
| Musical boundaries and rhythm | Start with Beat This! small0 and signal-based section candidates. | Compare the full beat model and SongFormer on difficult generated examples. Score downbeat timing and useful handoff boundaries separately. |
| Vocal activity | Prototype a windowed vocal/instrumental classifier and check it on solo vocals, choirs, synth leads and quiet intros. | Bundle a validated local estimator; expose uncertainty and shorten overlaps where reliable vocal windows are unavailable. |
| Generation quality | Accept compatible Tencent SongBench scores from the PoC as optional take-ranking evidence. | Test every core DJ operation with all quality scores missing. |
| Other PoC tools | Use Mutagen as the tag-write reference and Pedalboard as an offline effects reference where applicable. | Cached matplotlib plots and MLX generation are independent of live rendering and playback. |

Record the winning model, measured quality and on-device cost before bundling. Keep earlier Essentia and All-In-One results as comparison data where available. [CLAP Music](https://huggingface.co/laion/larger_clap_music) · [FIGMA model card](https://huggingface.co/nishitanand/FIGMA) · [Beat This!](https://github.com/CPJKU/beat_this) · [SongFormer](https://github.com/ASLP-lab/SongFormer) · [SongBench](https://github.com/Tencent/SongBench)

**Persistent objects.** Store Library, Asset, AssetLocation, AnalysisRevision, Section, Cue, UserOverride, SessionBrief, MixPlan and PlayEvent. Each plan entry references an exact asset revision and source range; each transition references both entries, their time maps and automation curves. Store the analysis configuration, model version and calibration version. A transaction publishes a completed analysis revision atomically. Failed jobs preserve the last usable revision for unchanged audio. Removed or disconnected drives become unavailable without erasing corrections or saved sets.

### File locations and tag writeback

Accept individual files and folders through the picker or drag and drop. Local drives, removable drives, mounted network shares and downloaded files in synced folders all use the same import flow. Record the original and last-resolved path and persistent access bookmark for each location. Index files in place. Removing a library reference leaves the source on disk. Relink moved files by user selection and audio identity; retain missing entries and their analysis while a volume is offline.

The database is authoritative for analysis, provenance, user edits and full-resolution timelines. On writable MP3s create ID3v2 tags if absent. Write confident global BPM to TBPM, musical key to TKEY and mood to TMOO in v2.4 or a named TXXX field in v2.3. Use namespaced TXXX fields for app-specific values such as energy and analysis version. Default new tags to v2.4 and preserve supported existing tag versions. Preserve artwork, lyrics, credits and unrelated frames. Keep existing user-authored values on conflict and store the inferred value separately. Use format-native tags for other writable containers. Keep dense passage vectors, grids and automation in the database. [Mutagen ID3 documentation](https://mutagen.readthedocs.io/en/latest/user/id3.html)

Commit analysis and a per-location pending write together. Write only against the expected audio revision, merge against current tags and verify the written fields and unchanged audio payload. Serialize writes to a location and recover pending jobs after interruption. Tag-only changes must not create a new asset, invalidate cues or restart analysis. Preserve successful analysis when the source is offline, read-only or locked; show the reason and retry when writable. A writable export copy can receive pending tags independently of its original.

### Music and playlist export

Offer **Playlist only**, **Music files only** and **Music files with playlist** for a saved set or selected tracks. Preserve the selected order, including intentional repeats. Use UTF-8 M3U8 as the interoperable playlist format. For playlist-only export, resolve paths from the playlist destination and use absolute paths where a relative path is unsuitable. Surface unavailable entries before completion.

For combined export, copy complete original-format audio files into a Music subfolder without transcoding, apply the current portable tags to the copies and write relative paths in the M3U8. Give distinct assets collision-safe filenames; repeated appearances of the same revision may reference one copy. Verify each playlist entry against its intended exported file. The folder must work after being moved to another Mac with the original drives disconnected.

For a saved DJ set, also include a versioned mix-plan JSON in combined export. It references the same portable audio files and records source ranges, cue points, playback rates and transition automation so this player can reconstruct the planned performance. Generic M3U8 players play the tracks in order. Stage export before publishing, report missing sources or copy failures, and preserve an existing export if replacement fails.

### Portable mix plan version 1

Store UTF-8 JSON alongside the M3U8. Asset paths in a portable plan are relative to the plan directory. Reject absolute paths, traversal outside the export folder, unknown major versions and invalid ranges. Resolve a moved file by audio digest. Specify the digest algorithm and audio-payload extraction version in each asset revision record. Preserve unrelated user tags when checking identity.

Required root fields are version, outputRateHz, endFrame, assets, entries, transitions and masterEffects. Each asset records its plan-local ID, path, audio revision and native sample rate. Each entry references an asset and uses half-open source-frame and output-frame intervals. A rate envelope gives source seconds consumed per output second. Automation points use offsets in output frames from their containing interval start. Require strictly increasing offsets and define linear interpolation between points, holding the endpoint value beyond the final point. Save explicit gain curves or a versioned built-in transition curve, EQ parameters and bypass state. Save master effects in processing order with format, component identifier, version, state encoding and serialized state. On a missing or incompatible effect, identify the slot and offer explicit bypass or relink; preserve its saved state.

The following timing fixture describes two 60-second clips with a 5-second overlap at unity speed. The expected output is exactly 115 seconds or 5,520,000 frames at 48 kHz. The fixture uses short illustrative revision IDs; exported assets carry verified full digests.

```json
{
  "version": 1,
  "outputRateHz": 48000,
  "endFrame": 5520000,
  "assets": [
    {"id":"a","path":"Music/a.mp3","revision":"fixture-a","sourceRateHz":48000},
    {"id":"b","path":"Music/b.mp3","revision":"fixture-b","sourceRateHz":48000}
  ],
  "entries": [
    {"id":"e1","asset":"a","sourceFrames":[0,2880000],"outputFrames":[0,2880000],"rate":[[0,1.0]]},
    {"id":"e2","asset":"b","sourceFrames":[0,2880000],"outputFrames":[2640000,5520000],"rate":[[0,1.0]]}
  ],
  "transitions":[{"from":"e1","to":"e2","outputFrames":[2640000,2880000],"curve":"equalPowerV1"}],
  "masterEffects":[]
}
```

For equalPowerV1, over normalized overlap progress u from 0 to 1, apply cos(πu/2) to the outgoing deck and sin(πu/2) to the incoming deck. Outside a transition, default gain is unity and deck EQ is bypassed unless entry automation specifies otherwise. Replaying the plan must work offline without regenerating the selection or rerunning analysis.

## 4. Set planning and duration

**Candidate retrieval.** Filter on library membership, availability, bans and explicit constraints first. Retrieve a diverse shortlist for each stage using vibe, energy range and texture. Include passages that themselves make the desired movement. An evolving four-minute track may carry the first part of a build by itself. Target fit is evaluated over its audible span, including internal breakdowns.

**Sequence search.** Treat each option as an asset, entry cue, exit cue, playback-rate envelope and transition from the previous option. Search several partial sequences in parallel with a bounded beam. Retain alternatives with different elapsed times and variant families. Rank paths by time-weighted energy deviation, vibe mismatch, handoff risk, edits to the originals, repetition and remaining duration error. Weight a sustained miss more heavily than a short musical fluctuation. For overlap regions estimate the combined trajectory, then check the rendered transition. A simple greedy “nearest track” search is the comparison baseline.

**Session arithmetic.** For a two-deck plan with pairwise overlaps, audible duration equals the sum of each excerpt’s rendered duration minus the sum of overlaps. Compute rendered duration from source range and actual playback rate. The final plan stores integer output-frame positions. For example, four rendered excerpts of 190, 205, 185 and 200 seconds with three 20-second overlaps give 720 audible seconds. A strict twelve-minute request can be met by this plan.

**Ending policy.** Proposed defaults are a natural finish within ±15 seconds of the request, or an exact stop at the requested output frame if the listener chooses it. Seek a suitable final phrase first. For exact stop, apply a click-free ending within the allowed edit policy. Where “whole songs only” and “exactly 45 minutes” conflict, offer the nearest feasible whole-song duration or a timed ending. Never claim an exact fit while silently cutting a protected phrase.

**Infeasible requests.** Return the best feasible plan and identify the unmet soft preference, or explain why no valid plan exists. For example, “These folders contain only 26 minutes of eligible instrumental audio. Play a shorter set, add a folder, or enable repeats.” For a feasible duration with weak mood coverage, highlight the affected time span and offer the closest available vibe. Any relaxation of an explicit exclusion requires a listener choice.

**Mood-path comparison.** Implement the MOODetector-style baseline in the evaluation harness: sample the requested path at evenly spaced points and retrieve the nearest eligible recordings in arousal/valence space. Compare the finished sets at equal audible time on the same library. Score activation and emotional character separately, including high-energy dark material. A low-confidence valence estimate may be corrected by the listener. Treat the paper’s window size and distance threshold as experimental settings. [MOODetector, §§2.2, 4](https://mir.dei.uc.pt/pdf/Conferences/MOODetector/INForum%202011.pdf)

## 5. Transition selection and playback

| Technique | Entry conditions | Execution and fallback |
|---|---|---|
| Natural ending / clean handoff | A resolved ending, live performance, quiet passage or uncertain beat grid | Preserve the last musical event, then start the next cue. Preserve intentional space when the brief allows it. |
| Short radio segue | Compatible ending and intro, limited sustained melodic or vocal conflict | Gain-match the local passages and overlap their tails. Shorten or move the handoff if the incoming vocal masks the outgoing line. |
| Phrase blend | Reliable local grids, compatible meter and phrase lengths; modest tempo adjustment | Align downbeats and phrase boundaries. Use the measured common span. Compare local harmony when pitched material overlaps. Fall back to a short segue if predicted drift exceeds tolerance. |
| Bass exchange | Phrase blend is viable and both passages carry strong bass | Automate deck EQ so the incoming bass takes over on a phrase boundary. Check summed bass, loudness and true peak in a rendered preview. |
| Deliberate cut | Clear outgoing resolution and a strong incoming accent, often across styles or tempos | Cut at the selected musical event with click suppression. Prefer this to a forced stretch when the listener permits a conspicuous change. |

**Cue-window baseline.** Store four optional, user-editable source markers: intro start, intro end, outro start and outro end. Validate the order within each pair and convert the usable spans to rendered time after tempo adjustment. Following Mixxx’s Full Intro + Outro behaviour, overlap for the shorter span: when the outro is shorter, align the starts; when the intro is shorter, align the ends. User-locked cues and protected phrases take precedence. With missing or inconsistent cues, use an eligible short segue or clean handoff. [Mixxx manual, Intro/Outro Cues and Auto DJ](https://manual.mixxx.org/2.7/en_gb/chapters/djing_with_mixxx)

**Phrase candidates.** Kim et al. observed peaks in transition lengths at multiples of 32 beats in a dance-heavy corpus. On a stable 4/4 dance passage, include 32-beat and multiple-phrase candidates that fit the detected boundaries. Rank them alongside other feasible lengths using actual vocals, harmony and section timing. A transition into beatless ambient pads may resolve on a tail with no incoming downbeat. [Kim et al., §6.3 and Fig. 6](https://mir-aidj.github.io/djmix-analysis/)

Choose among these per handoff. The *subtle* preset favours clean endings, short segues and gentle phrase blends. The *club* preset gives longer rhythmic overlaps and bass exchange greater weight. *Whole songs* protects source content. Stem isolation, looping and conspicuous effects can follow once the core system performs reliably.

**Audio engine.** Schedule two decks against one sample clock. Give each deck independent cueing, time stretch, gain and EQ. Sum the decks, apply shared AU/VST3 processing through the player’s supported host path, and feed the resulting PCM to local or network output. Queue the incoming audio early; perform inference, file access and network operations outside the real-time render callback. Account for processor latency and tails in the audible timeline. Keep the network stream continuous through ordinary handoffs. Receiver buffering shifts wall-clock audibility; it does not change the planned programme duration.

**Transport and edits.** A seek into an overlap restores both deck positions, rates and automation. A skip prepares the replacement, then replans the remaining duration from the new audible position. During a live change, freeze the audible transition and enough scheduled audio to cover renderer buffering; display when the revision takes effect. If a source disappears, use buffered audio to reach a viable handoff and choose another eligible asset. If the library is exhausted, finish cleanly and report the achievable duration.

## 6. Acceptance and delivery

These are proposed release gates, not measured product results. Calibrate perceptual thresholds with the intended user’s library before locking them.

| Test fixture | Acceptance condition |
|---|---|
| Appearance | Switch Day, Night and Follow System during a two-deck blend with a detached visualizer. Verify all four views, cue and curve legibility in each theme, persistent manual selection, uninterrupted playhead and continuous spectral history. |
| Reference mix fixtures | At unity tempo, a 24 s outro and 8 s intro must produce an 8 s overlap starting 16 s into the outro under the cue-window baseline. Reverse the durations and verify start alignment. Test a stable 4/4 passage and a beatless ending; compare target-arc and handoff scores with the reference baselines. |
| Untagged, offline library | On a clean M3 installation with an empty database, network disabled and no companion apps, import enough playable, untagged MP3s with opaque filenames and no sidecars to satisfy a 45-minute brief. Include variable-bitrate audio, an energetic track with a quiet intro and a beatless passage. Request an energetic opening, calm middle and final build. Verify the actual rendered duration, audition all three stages and the handoffs, then restart and replay from the local index. |
| In-place import and writeback | Import an untagged MP3 from a removable drive and a tagged MP3 from another folder. Confirm both paths persist, new ID3 fields survive reopening in an independent reader, existing artwork survives, audio payloads match and a rescan queues no reanalysis. Retry a pending write after a read-only source becomes writable. |
| Portable export | Export a set containing two distinct files with identical basenames and a repeated entry. Move the folder, disconnect the sources, play the M3U8 in another player, and reopen the mix plan in this app. Verify order, tags, references, cues and intended length; exercise a missing-source failure. |
| Energy valley and stable mood | On a feasible 45-minute fixture, loudness-matched opening and closing excerpts are independently judged more energetic than the middle. Listeners also recognize the requested vibe across the three stages. Use held-out human ratings for this test. |
| Duration and overlaps | An offline render of the twelve-minute example has exactly 720 seconds at the output sample rate in exact mode. A natural-finish plan reports its actual duration and meets its displayed tolerance. |
| Generated variants | Exact copies at multiple paths occur once. Distinct generations with similar intros remain separately auditionable. A variant cooldown prevents back-to-back siblings when suitable alternatives exist. |
| Difficult material | Test drifting beats, quiet openings with high-energy choruses, irregular phrase lengths, uncertain vocals and truncated endings. Verify fallback choice by ear. A low-confidence grid cannot authorize a long beatmatch. |
| Perceptual quality | Blind-compare the planner with shuffle plus crossfade and with greedy whole-track mood matching. Rate arc fidelity, vibe fidelity, transition quality and variety separately. Include examples where the simpler system wins. |
| Playback continuity | On the target Mac, playback remains gap-free at the tested sample rate while indexing. Stress-test skips, seeks into overlaps, sample-rate changes between files, plug-in delay and a mounted library disconnect. Check local output and one network renderer. |
| Honest failure and replay | An impossible brief explains the binding constraint. A saved plan with unchanged assets and processing settings reproduces the same sequence and cue schedule. A missing revision is identified before replay or substitution. |

### Release measurements

Develop on the user’s M5 MacBook Air; record its actual memory configuration at test time. Qualify the minimum supported configuration separately on a base M3 MacBook Air with 8 GB memory. Record macOS build, app revision, model revisions, power state and output route. Targets below are engineering acceptance criteria. Measurements are outstanding.

| Workload | Gate |
|---|---|
| Request interpreter | Freeze at least 50 labelled briefs, including reversed stages, exclusions, mixed genre and texture, midnight, combined ending rules and pauses. Score field correctness, valid schema and exact time semantics. Require all hard timing and exclusion fixtures to pass. Rank qualifying candidates by p95 submit-to-correct-brief latency including validation and retries; report cold and warm runs, failures, peak memory and audio underruns during playback. |
| Spark backend comparison | On M5 Air, compare Spark’s W8A8 and native W8 execution paths with matching source weights, quantization scheme, template, token cap and thinking disabled; record the actual backend selected. On M3 8 GB test the supported fallback independently. Verify the chosen 1.7B conversion, bundle size, runtime memory and deployment OS. GGUF file sizes and M5 timings cannot establish those MLX or M3 figures. |
| Indexed library | With 10,000 indexed tracks, record cold-launch time separately. From an open app, measure at least 30 requests and target p95 under one second from Play to first local audio for a prepared plan. Report planning latency separately for a fresh 45-minute request. |
| Concurrent playback | Run two hours at stereo 48 kHz, 256-frame local device buffer, built-in three-band EQ and limiter enabled, with repeated two-deck transitions, 1080p waterfall and background indexing. Require zero device underruns. Report resident and peak process-tree memory, swap growth and indexing throughput after thermal warmup. |
| Graphics and receiver | Target 60 fps at 1080p; record median and p95 frame time and dropped frames. Degrade visual detail or skip an update before affecting audio. Repeat a handoff on a named network receiver. Record receiver buffering separately from local scheduling. |
| Musical quality | Freeze at least 30 generated tracks and 15 requests before final evaluation; keep sibling takes in the same evaluation partition. Blind and randomize comparisons against the current PoC and shuffle with crossfade. Proposed v1 pass rule: across three independent listeners, a majority prefers the proposed set to each baseline on at least 10 of 15 requests for arc fidelity, with no lower median score for transition quality or vibe fit. Report ties, failures and repertoire. |
| Continuous integration and hardware | Automate offline renders, export round trips, migrations and payload-preservation checks. Mark listening and physical hardware results pending until the named test is run. |

**First end-to-end milestone.** On a clean offline Mac, import two untagged MP3s, compute local passage and cue data, schedule a timed handoff, export the audio, playlist and plan, disconnect the original location and replay the export. Repeat after relaunch. Use disposable test copies to exercise tag writes. Then deliver the longer energy-arc fixture. 

**Delivery order.** First establish an offline vertical slice from untagged files to one audible, timed valley-shaped set using simple segues. Next add phrase-aware mixing, editable cues and variant suppression. Then add live steering, resumable indexing and network continuity tests. Benchmark library size, indexing speed, plan latency and peak memory on a named Apple silicon configuration before publishing performance targets.

**Parallel implementation.** One integration lead owns shared contracts and the runnable app. For the first milestone, parallelize library I/O and deterministic deck rendering against the same two fixtures, then integrate and replay the exported set. Expand to request interpretation, analysis, planning and visuals as their inputs become executable. See AGENTS.md for task ownership, sequencing and acceptance evidence.

## 7. Prior art and reference reading

| Work | Established capability | What to use in this design |
|---|---|---|
| Cardoso, Panda and Paiva, *MOODetector* (2011) | Automatically estimates arousal and valence, lets the listener draw a mood trajectory, and visualizes mood changes within tracks. Its path mode selects songs near successive reference points. | Closest precedent for the request interface and a reproducible selection baseline. Extend evaluation to actual audible time, excerpt choice and transition feasibility. [Paper](https://mir.dei.uc.pt/pdf/Conferences/MOODetector/INForum%202011.pdf) |
| Van de Veire and De Bie, *Drum and Bass Auto-DJ* | A research implementation of an automatic DJ designed for drum and bass. | Study genre-specific automatic mixing. Test its assumptions separately on ambient tracks, vocal pop and irregular AI generations. [Original project](https://github.com/aida-ugent/dnb-autodj) |
| Algoriddim djay, *Automix* | Offers automated transition styles, duration in bars or seconds, tempo behaviour and configurable track start/end points. | Reference for transition controls and cue overrides. Make a time-varying session brief the primary control in this player. [Mac manual](https://help.algoriddim.com/user-manual/djay-pro-mac/settings/automix) |
| Mixxx User Manual, *DJing with Mixxx* | Editable intro/outro regions and documented Auto DJ alignment rules for unequal region lengths. | Reference implementation behaviour for the cue-window fallback and timing fixtures. [Manual](https://manual.mixxx.org/2.7/en_gb/chapters/djing_with_mixxx) |
| Kim et al., *A Computational Analysis of Real-World DJ Mixes using Mix-To-Track Subsequence Alignment* (ISMIR 2020) | Examines cue placement and tempo/key changes in 1,557 DJ mixes using alignment to source tracks. | Use observed DJ practice to design transition candidates and listening tests. [Research and examples](https://mir-aidj.github.io/djmix-analysis/) |

**Books for implementation.** *How to DJ Right* by Frank Broughton and Bill Brewster gives the team a shared vocabulary for selection and performance. Meinard Müller’s *Fundamentals of Music Processing*, second edition (2021), provides the engineering basis for rhythm, structure and alignment. Peter Knees and Markus Schedl’s *Music Similarity and Retrieval* (2016) is relevant to candidate retrieval and combining acoustic and listener evidence. [DJ practice](https://groveatlantic.com/book/how-to-dj-right/) · [Music processing and notebooks](https://www.audiolabs-erlangen.de/fau/professor/mueller/bookFMP) · [Music retrieval](https://link.springer.com/book/10.1007/978-3-662-49722-7)
