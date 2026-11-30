import Foundation
var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }
let perth = TimeZone(identifier: "Australia/Perth")!
var cal = Calendar(identifier: .gregorian); cal.timeZone = perth
let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 23, minute: 40))!
func R(_ s: String) -> BriefParser.Reading { BriefParser.read(s, now: now, timeZone: perth) }
func secs(_ r: BriefParser.Reading) -> Double { r.ending.map { ClockPolicy.resolve($0, now: now).seconds } ?? 0 }

// MARK: what the reader takes from text (length, avoid, transitions, repeats)

check(secs(R("45 minutes of dark, driving electronic music. Keep the transitions subtle.")) == 2700, "45 minutes = 2700 s")
check(R("45 minutes. Keep the transitions subtle.").transitions == .subtle && R("a club set, 30 minutes").transitions == .club && R("30 minutes, whole songs only").transitions == .wholeSongs, "transition words are read")
check(R("45 minutes of music").transitions == nil, "no transition word: nothing is invented")
check(secs(R("until 00:30")) == 3000, "until 00:30 from 23:40 Perth = 3000 s across midnight")
check(secs(R("for 1 hr 20 mins")) == 4800, "1 hr 20 mins = 4800 s")
check(secs(R("play for 90 mins")) == 5400 && secs(R("an hour and a half of jazz")) == 5400, "90 mins and an hour and a half")
check(secs(R("1h30 of house")) == 5400, "1h30")
let c = R("80 minutes or until 00:30")
check(c.ambiguousEnding && c.warnings.contains { $0.contains("earlier") }, "80 min or 00:30 is flagged ambiguous with an editable rule")
if case .earliest(let s, _, _)? = c.ending { check(s == 4800, "ambiguous reading keeps both limits") } else { check(false, "ambiguous reading should carry both limits") }
check(secs(R("80 minutes or until 00:30, whichever comes first")) == 3000 && !R("80 minutes or until 00:30, whichever comes first").ambiguousEnding, "whichever comes first picks the earlier limit explicitly")
let none = R("play something nice")
check(none.ending == nil && secs(none) == 0, "no length stated: nothing invented")
check(R("allow repeats").allowRepeats && !R("no repeats, allow repeats").allowRepeats, "repeat flag")
let syd = TimeZone(identifier: "Australia/Sydney")!
var sc = Calendar(identifier: .gregorian); sc.timeZone = syd
let n2 = sc.date(from: DateComponents(year: 2026, month: 10, day: 4, hour: 0, minute: 10))!
check(BriefParser.read("play until 02:30", now: n2, timeZone: syd).warnings.contains { $0.contains("does not exist") }, "nonexistent local time surfaces a warning")

check(Set(R("Only electronic music, no r&b, rap. Can include pop.").excludedGenres) == ["r&b", "rap"], "no r&b, rap are avoided; pop is not")
check(Set(R("45 minutes of electronic music, without country or metal").excludedGenres) == ["country", "metal"], "without X or Y avoids both")
check(R("45 minutes of house. Avoid rock, but pop is fine").excludedGenres == ["rock"], "a negation ends at 'but'")
check(R("something popular for 20 minutes").excludedGenres.isEmpty && !Genre.containsWord("something popular", "pop"), "genre words match whole words only")

// MARK: the set spec

var spec = SetSpec()
check(spec.parts.count == 4 && abs(spec.shares().reduce(0, +) - 1) < 1e-9, "the default set has four parts whose shares sum to 1")
// "Start from a shape" runs exactly this: the template's parts, then resolveEnergies. Every template but Flat must stay non-flat.
let expected: [String: [Double]] = ["Flat": [0.50], "Warm-up, peak, cool-down": [0.30, 0.70, 0.88, 0.30], "Build": [0.30, 0.50, 0.70, 0.88],
                                    "Peak time": [0.70, 0.88, 0.30], "Cooldown": [0.88, 0.50, 0.30, 0.12],
                                    "Valley": [0.88, 0.50, 0.30, 0.70, 0.88], "Waves": [0.70, 0.88, 0.30, 0.70, 0.88, 0.30]]
check(Set(expected.keys) == Set(SetSpec.templates.map(\.name)), "every template has an expected arc")
for t in SetSpec.templates {
    var s = SetSpec(); s.parts = SetSpec.template(t.name); s.resolveEnergies()
    check(s.parts.map(\.energy) == expected[t.name]!, "the \(t.name) shape keeps its levels after resolveEnergies: \(s.parts.map(\.energy))")
    if t.name != "Flat" { check(Set(s.parts.map(\.energy)).count > 1, "the \(t.name) shape is not flat") }
}
var edited = SetSpec(); edited.parts = SetSpec.template("Build"); edited.parts.append(.init(shape: .hold)); edited.resolveEnergies()
check(edited.parts.map(\.energy) == [0.30, 0.50, 0.70, 0.88, 0.50], "adding a cue does not flatten the shape: \(edited.parts.map(\.energy))")
// Build is resolved against what follows it, not by a fixed offset that snaps back onto its neighbour's level.
check(SetSpec.energies(for: [.build, .hold]) == [0.30, 0.50] && SetSpec.energies(for: [.build, .ease]) == [0.70, 0.30]
      && SetSpec.energies(for: [.build, .peak]) == [0.70, 0.88] && SetSpec.energies(for: [.build]) == [0.70],
      "Build then Hold rises, Build then Ease lifts to High, Build then Peak climbs")
extension SetSpec { func with(parts: [Part]) -> SetSpec { var s = self; s.parts = parts; return s } }
var legacy = SetSpec(); legacy.parts = [.init(energy: 0.3), .init(energy: 0.7), .init(energy: 0.3)]; legacy.resolveEnergies()
check(legacy.parts.map(\.energy) == [0.3, 0.7, 0.3], "a part with no shape keeps its explicit energy")
let peakTime = SetSpec.template("Peak time"), pw = SetSpec().with(parts: peakTime).shares()
check(pw[1] > 0.5 && pw[1] > 2 * pw[0] && pw[1] > 3 * pw[2], "Peak time spends most of the set on the peak: \(pw)")
let valley = SetSpec().with(parts: SetSpec.template("Valley")).shares()
check(abs(valley[0] - 8.0 / 45) < 0.01 && abs(valley[3] - 17.0 / 45) < 0.01, "Valley follows the specification's 8, 10, 7, 17, 3 minute split: \(valley.map { $0 * 45 })")
check(SetSpec.template("Cooldown").last?.shape == .chill && SetSpec.snap(0.12) == 0.12, "Chill reaches the Quiet level")
spec.parts = SetSpec.template("Build")
check(spec.parts.map(\.energy) == [0.30, 0.50, 0.70, 0.88], "the Build template rises")
let st = spec.stages(totalSeconds: 2700)
check(st.first?.startSeconds == 0 && st.last?.endSeconds == 2700 && zip(st, st.dropFirst()).allSatisfy { abs($0.endSeconds - $1.startSeconds) < 1e-6 }, "stages tile the whole set without gaps")
let curve = TargetCurve(stages: st, totalSeconds: 2700)
check(abs(curve.energy(at: 2700 * 0.125) - 0.30) < 1e-9 && abs(curve.energy(at: 2700 * 0.875) - 0.88) < 1e-9, "the middle of each part sits at its own energy")
check(abs(curve.energy(at: 2700 * 0.25) - 0.40) < 0.02, "a boundary is halfway between neighbouring levels")
spec.parts = [.init(styles: ["trap"], moods: [], energy: 0.7, weight: 1), .init(styles: ["trance", "techno"], moods: ["uplifting", "driving"], energy: 0.7, weight: 2), .init(styles: [], moods: [], energy: 0.12, weight: 1)]
let ph = spec.phases(totalSeconds: 2400)
check(ph?.map(\.genres) == [["trap"], ["trance", "techno"], []] && ph?.last?.endSeconds == 2400 && ph?[1].startSeconds == 600 && ph?[1].endSeconds == 1800, "weights set each part's share of the time: \(ph?.map { ($0.startSeconds, $0.endSeconds) } ?? [])")
check(ph?[1].vibe == ["uplifting": 1, "driving": 1], "a part's several moods are all asked for")
check(SetSpec().phases(totalSeconds: 600) == nil, "parts with no style and no mood make no phases")
spec.transitions = .wholeSongs; spec.avoid = ["rap"]
let b = spec.brief(lengthSeconds: 1800)
check(b.wholeSongsOnly && b.excludedGenres == ["rap"] && b.phases?.count == 3 && b.stages.last?.endSeconds == 1800, "the brief carries transitions, avoid, phases and a stage curve")
var shared = SetSpec(); shared.parts = [.init(energy: 0.3), .init(energy: 0.7), .init(energy: 0.3)]
check(shared.phases(totalSeconds: 900) == nil, "no set-level and no part tags make no phases")
shared.parts[1].styles = ["trance"]
shared.styles = ["ambient"]; shared.moods = ["dreamy"]
let sp = shared.phases(totalSeconds: 900)
check(sp?.map(\.genres) == [["ambient"], ["trance"], ["ambient"]] && sp?.map { $0.vibe } == Array(repeating: ["dreamy": 1.0], count: 3),
      "set-level style and mood apply to every part, and a part's own style replaces only the style: \(sp?.map(\.genres) ?? [])")
check(shared.summary == "ambient dreamy calm → trance dreamy high → ambient dreamy calm", "the summary shows what each part will use: \(shared.summary)")
let tabEntries = [TagVocabulary.Entry(name: "dub techno", count: 3), .init(name: "dub", count: 1), .init(name: "trance", count: 5)]
func tab(_ typed: String, free: Bool) -> String? {
    TagVocabulary.tabChoice(typed: typed, offered: TagVocabulary.suggestions(from: tabEntries, matching: typed), allowFree: free)
}
check(tab("du", free: true) == "dub techno", "Tab takes the top suggestion even when free text is allowed: \(tab("du", free: true) ?? "nil")")
check(tab("dub", free: true) == "dub" && tab("Trance ", free: false) == "trance", "Tab keeps an exact name as typed, and cleans the text")
check(tab("zzz", free: true) == "zzz" && tab("zzz", free: false) == nil && tab("  ", free: true) == nil, "Tab falls back to free text only when nothing is offered and the field allows it; empty adds nothing")

// MARK: the interpreter's extraction resolves into an editable spec (deterministic Swift, injected clock)

func X(stages: [(styles: [String], moods: [String])] = [], excluded: [String] = [], vocal: String? = nil,
       transition: String? = nil, duration: String? = nil, deadline: String? = nil, endingPhrase: String? = nil,
       choice: String? = nil) -> InterpreterWorker.Extraction {
    var x = InterpreterWorker.Extraction()
    x.stages = stages.map { var s = InterpreterWorker.Extraction.Stage(); s.styles = $0.styles; s.moods = $0.moods; return s }
    x.excludedStyles = excluded; x.vocalPreference = vocal; x.transitionPreference = transition
    x.durationPhrase = duration; x.deadlinePhrase = deadline; x.endingPhrase = endingPhrase; x.endingChoice = choice
    x.model = "Spark-X2.6-1.7B"; return x
}

// The opening brief: sounds and order from the sentence, 45 minutes, energy shapes proposed by Swift.
let r1 = SetSpec.resolve(X(stages: [(["uplifting trap"], []), (["trance"], []), (["lo-fi pads"], [])],
                           duration: "45 minutes", choice: "duration"), now: now, timeZone: perth)
check(r1.spec.parts.map(\.styles) == [["uplifting trap"], ["trance"], ["lo fi pads"]], "sounds and order come straight from the model (styles normalised): \(r1.spec.parts.map(\.styles))")
check(r1.spec.parts.map(\.shape) == [.build, .hold, .ease], "energy shapes default to build in, hold, ease out")
check(r1.spec.lengthMinutes == 45, "45 minutes resolves to a 45-minute length")
if case .duration(let s)? = r1.ending { check(s == 2700, "a duration phrase yields a .duration(2700) rule") } else { check(false, "expected a duration ending") }
let two = SetSpec.resolve(X(stages: [(["trance"], []), (["ambient"], [])], duration: "30 minutes", choice: "duration"), now: now, timeZone: perth)
check(two.spec.parts.map(\.energy) == [0.70, 0.30], "two interpreted parts descend instead of coming out flat: \(two.spec.parts.map(\.energy))")
check(r1.spec.parts.map(\.energy) == [0.30, 0.50, 0.30] && r1.spec.parts[0].energy < r1.spec.parts[1].energy, "three interpreted parts open below the hold they climb into: \(r1.spec.parts.map(\.energy))")

// A mood word the model dropped ("dark techno" came back as styles [techno], no moods) is restored from the listener's own text.
let dropped = SetSpec.resolve(X(stages: [(["techno"], [])], duration: "30 minutes", choice: "duration"), text: "30 minutes of dark techno", now: now, timeZone: perth)
check(dropped.spec.parts.first?.moods == ["dark"] && dropped.notes.contains { $0.contains("\"dark\"") }, "a dropped mood word is restored and reported: \(dropped.spec.parts.map(\.moods)) \(dropped.notes)")
let kept = SetSpec.resolve(X(stages: [(["trance"], ["uplifting"])], duration: "30 minutes", choice: "duration"), text: "30 minutes of uplifting trance", now: now, timeZone: perth)
check(kept.spec.parts.first?.moods == ["uplifting"] && kept.notes.isEmpty, "a mood the model returned is not added twice")
let split = SetSpec.resolve(X(stages: [(["house"], []), (["trance"], [])]), text: "house into euphoric trance", now: now, timeZone: perth)
check(split.spec.parts.map(\.moods) == [[], ["uplifting"]], "a restored mood goes to the part whose style follows it: \(split.spec.parts.map(\.moods))")
let genreOnly = SetSpec.resolve(X(stages: [(["techno"], [])]), text: "techno, trance and ambient", now: now, timeZone: perth)
check(genreOnly.spec.parts.first?.moods.isEmpty == true, "a genre word is never turned into a mood")

// The spec's own example: energy words that describe the arc over time are not sounds, so they are never added as moods.
let arc = SetSpec.resolve(X(stages: [(["electronic"], [])], duration: "45 minutes", choice: "duration"),
                          text: "45 minutes of dark, driving electronic music. Start energetic, calm down in the middle, then build back up.", now: now, timeZone: perth)
check(arc.spec.parts.first?.moods == ["dark", "driving"], "only the modifiers before the style are restored, not energetic or calm: \(arc.spec.parts.map(\.moods))")
let negated = SetSpec.resolve(X(stages: [(["techno"], [])]), text: "techno, nothing too dark", now: now, timeZone: perth)
let negated2 = SetSpec.resolve(X(stages: [(["techno"], [])]), text: "no dark techno", now: now, timeZone: perth)
check(negated.spec.parts.first?.moods.isEmpty == true && negated2.spec.parts.first?.moods.isEmpty == true, "a negated mood word is not restored")
let merged = SetSpec.resolve(X(stages: [(["dark", "techno"], ["uplifting"])], duration: "45 minutes", choice: "duration"), text: "45 minutes of dark driving techno into uplifting trance", now: now, timeZone: perth)
check(merged.notes.contains { $0.contains("\"trance\"") && $0.contains("did not return") }, "a genre the interpreter dropped is reported, not guessed: \(merged.notes)")

// Required fixture 1: 23:40 Perth, "wrapped up by 00:30" -> a clock deadline, not a fixed length.
let r2 = SetSpec.resolve(X(stages: [(["deep house"], []), (["techno"], [])], vocal: "no vocals",
                           deadline: "until 00:30"), now: now, timeZone: perth)
if case .deadline(let inst, let tz)? = r2.ending {
    check(ClockPolicy.resolve(.deadline(instant: inst, timeZoneID: tz), now: now).seconds == 3000, "until 00:30 from 23:40 Perth is a 3000 s deadline across midnight")
} else { check(false, "a deadline phrase must yield a .deadline rule, not a duration") }
check(r2.spec.vocal == .instrumentalOnly, "\"no vocals\" resolves to .instrumentalOnly vocal policy")
let r2p = SetSpec.resolve(X(stages: [(["house"], [])], vocal: "prefer instrumental"), now: now, timeZone: perth)
let r2v = SetSpec.resolve(X(stages: [(["pop"], [])], vocal: "with vocals"), now: now, timeZone: perth)
let r2u = SetSpec.resolve(X(stages: [(["ambient"], [])], vocal: "whispered poetry"), now: now, timeZone: perth)
check(r2p.spec.vocal == .preferInstrumental && r2v.spec.vocal == .preferVocal, "vocal preferences resolve to preferInstrumental and preferVocal")
check(r2u.spec.vocal == .none && r2u.notes.contains { $0.contains("whispered poetry") }, "an unrecognized vocal note is reported, not guessed")
let r2f = SetSpec.resolve(X(stages: [(["trance"], ["uplifting"]), (["melodic trap"], [])], vocal: "female vocals only", duration: "35 mins", choice: "duration"), now: now, timeZone: perth)
let r2m = SetSpec.resolve(X(stages: [(["rock"], [])], vocal: "male vocals only"), now: now, timeZone: perth)
let r2vo = SetSpec.resolve(X(stages: [(["pop"], [])], vocal: "vocals only"), now: now, timeZone: perth)
check(r2f.spec.vocal == .femaleOnly && r2f.spec.lengthMinutes == 35, "35 mins + female vocals only resolves to .femaleOnly and 35 min")
check(r2m.spec.vocal == .maleOnly && r2vo.spec.vocal == .vocalOnly, "male vocals only and vocals only resolve to strict vocal policies")

// Required fixture 2: "until midnight" -> a .deadline rule (parser must resolve the worded time).
let r3 = SetSpec.resolve(X(stages: [(["dark ambient"], [])], deadline: "until midnight", endingPhrase: "goodnight", choice: nil),
                         now: now, timeZone: perth)
if case .deadline? = r3.ending { check(true, "until midnight resolves to a .deadline rule") } else { check(false, "until midnight should be a .deadline, got \(String(describing: r3.ending))") }
check(r3.endingPhrase == "goodnight", "the literal ending phrase is carried verbatim for protection")

// Ambiguous ending: both a length and a clock time, no explicit choice -> keep the length, say so.
let r4 = SetSpec.resolve(X(duration: "80 minutes", deadline: "until 00:30"), now: now, timeZone: perth)
if case .duration(let s)? = r4.ending { check(s == 4800, "both given, no choice: keep the 80-minute length") } else { check(false, "ambiguous ending should keep the duration") }
check(r4.notes.contains { $0.contains("both") }, "the ambiguous ending is reported for the listener to resolve")
let r4e = SetSpec.resolve(X(duration: "80 minutes", deadline: "until 00:30", choice: "earliest"), now: now, timeZone: perth)
if case .earliest(let s, _, _)? = r4e.ending { check(s == 4800, "an explicit 'earliest' carries both limits") } else { check(false, "explicit earliest should yield .earliest") }

// Worded duration: "Two hours" must parse (the model keeps it verbatim).
let r5 = SetSpec.resolve(X(stages: [(["jazz"], [])], duration: "Two hours"), now: now, timeZone: perth)
check(r5.spec.lengthMinutes == 120, "Two hours resolves to 120 minutes")

// Kept fields: a request that states nothing leaves length, avoid and transitions untouched.
var keep = SetSpec(); keep.lengthMinutes = 33; keep.avoid = ["metal"]; keep.transitions = .club
let r6 = SetSpec.resolve(X(stages: [(["house"], [])]), keeping: keep, now: now, timeZone: perth)
check(r6.spec.lengthMinutes == 33 && r6.spec.avoid == ["metal"] && r6.spec.transitions == .club, "fields the request does not state are kept from the current spec")

// Moods: only measured descriptors become mood tags; the rest are reported, never silently matched.
let r7 = SetSpec.resolve(X(stages: [(["techno"], ["dark", "spicy"])]), now: now, timeZone: perth)
check(r7.spec.parts.first?.moods == ["dark"], "a measured mood is kept, an unmeasured word is dropped from matching")
check(r7.notes.contains { $0.contains("spicy") }, "the unmeasured mood word is reported")

// The brief carries the resolved deadline, not a silent .duration.
let b2 = r2.spec.brief(lengthSeconds: 3000, ending: r2.ending, endingPhrase: r2.endingPhrase)
if case .deadline = b2.ending { check(true, "brief carries the deadline rule through to the planner") } else { check(false, "brief dropped the deadline rule") }

// Deterministic cleanup in SetSpec.resolve:
// 1. Bare mood word duplicated in `styles` ("uplift" in styles ["uplift", "trance", "melodic trap"], moods ["uplift"]) is stripped from styles.
// 2. "No rap." in `text` backstops `excluded_styles` even if the model left `excludedStyles` empty.
// 3. Stage style "lo-fi pads" mistakenly placed in `endingPhrase` by a small model is rejected when `text` has no spoken-ending cue.
let rClean = SetSpec.resolve(
    X(stages: [(["uplift", "trance", "melodic trap"], ["uplift"])], vocal: "female vocals only", duration: "35 mins"),
    text: "35 mins of uplift trance and melodic trap female vocals only",
    now: now, timeZone: perth
)
check(rClean.spec.parts.first?.styles == ["trance", "melodic trap"] && rClean.spec.parts.first?.moods == ["uplifting"],
      "bare mood word 'uplift' is stripped from styles and normalized to 'uplifting' in moods: \(rClean.spec.parts.first?.styles ?? []) / \(rClean.spec.parts.first?.moods ?? [])")
check(Genre.soundQueries(genres: ["trance", "melodic trap"], vibe: ["uplifting": 1]) == ["uplifting trance", "melodic trap"],
      "soundQueries preserves 'melodic trap' qualifier instead of overwriting it with 'uplifting trap'")
check(Genre.allSoundQueries(phases: [Phase(startSeconds: 0, endSeconds: 600, genres: ["trance", "melodic trap"], vibe: ["uplifting": 1])]) == ["melodic trap", "uplifting trance"],
      "allSoundQueries does not generate 'uplifting trap' when 'melodic trap' is specified")

let rBackstop = SetSpec.resolve(
    X(stages: [(["trap"], ["uplift"]), (["trance"], []), (["lo-fi"], ["pads"])], excluded: [], duration: "45 min", endingPhrase: "lo-fi pads", choice: "duration"),
    text: "45 min uplift trap which transitions to trance and ends with lo-fi pads. No rap.",
    now: now, timeZone: perth
)
check(rBackstop.spec.avoid == ["rap"], "BriefParser backstops excluded_styles ('No rap.' -> ['rap']) when model omits it")
check(rBackstop.endingPhrase == nil, "stage style 'lo-fi pads' from 'ends with lo-fi pads' is not accepted as a spoken endingPhrase")
check(rBackstop.spec.parts.map(\.moods) == [["uplifting"], [], ["ambient"]], "uplift -> uplifting and pads -> ambient in resolved stage moods")

// MARK: tag vocabulary: genres and moods come from the library, autocomplete ranks them

let tagSets: [[String: String]] = [
    ["comments": "English, 90 BPM, Electropop, Dark Pop with Trap influences, trap hi-hats, 808"],
    ["comments": "English, 92 BPM, Electropop, Dark Pop with Trap influences, plucked synth"],
    ["comments": "English, 98 BPM, Electronic Pop / Synthwave, dark synthwave, analog arpeggio"],
    ["genre": "Dream Pop, Shoegaze", "comments": "instrumental"],
    [:]]
let g = TagVocabulary.genres(tagSets: tagSets)
func count(_ n: String) -> Int? { g.first { $0.name == n }?.count }
check(count("electropop") == 2 && count("synthwave") == 1 && count("dream pop") == 1 && count("shoegaze") == 1, "genre names come from each recording's own tags and are counted once per recording")
check(count("english") == nil && count("trap") == 0, "a language is not a genre, and a genre only mentioned in passing is not counted (trap: \(count("trap") ?? -1))")
check(count("electropop") == 2 && count("jazz") == 0 && g.map(\.count) == g.map(\.count).sorted(by: >), "most common first, and known genres are always offered with a count of 0")
check(!g.contains { $0.name.contains("bpm") || $0.name.contains("influence") || $0.name.contains(where: \.isNumber) }, "descriptors with numbers or 'influence' are not offered")
let mv = TagVocabulary.moods(vibes: [["dark": 0.9, "calm": 0.2], ["dark": 0.7, "calm": 0.65], ["dark": 0.3]])
check(mv.first { $0.name == "dark" }?.count == 2 && mv.first { $0.name == "calm" }?.count == 1 && mv.count == SetSpec.moods.count, "moods count recordings that score 0.6 or more, and every measured mood is offered")
check(TagVocabulary.suggestions(from: g, matching: "syn").first?.name == "synthwave", "typing 'syn' offers synthwave")
check(TagVocabulary.suggestions(from: g, matching: "pop").map(\.name).prefix(2).contains("dream pop"), "a word inside a name matches too (pop finds dream pop)")
let offeredDub = [TagVocabulary.Entry(name: "dub techno", count: 3), TagVocabulary.Entry(name: "dub", count: 1)]
check(TagVocabulary.commitChoice(typed: "dub", offered: offeredDub, allowFree: true) == "dub", "Return adds an exact name as typed, not the longer suggestion")
check(TagVocabulary.commitChoice(typed: "dub t", offered: offeredDub, allowFree: true) == "dub t", "free text is added as typed when the field allows it")
check(TagVocabulary.commitChoice(typed: "dar", offered: [.init(name: "dark", count: 4)], allowFree: false) == "dark", "a limited field takes the top suggestion")
check(TagVocabulary.commitChoice(typed: "zz", offered: [], allowFree: false) == nil && TagVocabulary.commitChoice(typed: "  ", offered: offeredDub, allowFree: true) == nil, "nothing valid to add adds nothing")
check(count("pop") == 2 && count("dream pop") == 1, "a count is what the tag matches: 'pop' counts Dream Pop and Electronic Pop (\(count("pop") ?? -1)), not 'Dark Pop with Trap influences'")
check(!TagVocabulary.suggestions(from: g, matching: "elec", excluding: ["electropop"]).contains { $0.name == "electropop" }, "tags already chosen are not offered again")
check(TagVocabulary.suggestions(from: g, matching: "").count == 8 && TagVocabulary.suggestions(from: g, matching: "zzz").isEmpty, "an empty query offers the most common; a miss offers nothing")
check(TagVocabulary.clean("  Dream   Pop. ") == "dream pop", "typed text is normalised")
let hyphenTags: [[String: String]] = [["genre": "Hip-Hop"], ["genre": "Hip Hop"], ["genre": "Lo-Fi"]]
let dedupedVocab = TagVocabulary.genres(tagSets: hyphenTags)
check(dedupedVocab.filter { $0.name == "hip hop" || $0.name == "hip-hop" }.count == 1 && dedupedVocab.first { $0.name == "hip hop" }?.count == 2,
      "TagVocabulary deduplicates 'Hip-Hop' and 'Hip Hop' into a single 'hip hop' entry with count 2")

// Calm opener into upbeat style ("calm pop into electronic") starts Calm and rises instead of starting High and dropping.
let rCalmOpen = SetSpec.resolve(X(stages: [(["pop"], ["calm"]), (["electronic"], [])], duration: "45 minutes", choice: "duration"),
                                text: "45 minutes of calm pop into electronic", now: now, timeZone: perth)
check(rCalmOpen.spec.parts.count == 2 && rCalmOpen.spec.parts[0].energy < rCalmOpen.spec.parts[1].energy,
      "calm pop into electronic rises in energy (\(rCalmOpen.spec.parts.map(\.energy))) instead of starting high")

// Structured PromptComposer: dynamic pool summary, no 20-min option, and any button combination composes clean grammar.
let poolAssets: [Asset] = (0..<6).map { i in
    var a = Asset(audioRevision: "pool-\(i)", name: "Pool \(i)", duration: 240, sampleRate: 48000, channels: 2,
                  locations: [Location(path: "/tmp/p\(i).mp3", size: 1, modified: now)])
    a.tech = Tech(codec: "MP3", formatID: "mp3", bitrateKbps: 320, frames: 240 * 48000,
                  tags: ["genre": i < 3 ? "Trance" : (i < 5 ? "Ambient" : "Hip-Hop, Rap")])
    var m = Measures(); m.revision = "pool-\(i)"; m.version = Measures.minimumVersion
    m.energy = i < 3 ? 0.82 : 0.18; m.bpm = i < 3 ? 136 : 95
    m.vocalGender = i < 3 ? "female" : nil; m.vocalClass = i < 3 ? "vocal" : "instrumental"
    m.vibe = i < 3 ? ["uplifting": 0.85, "driving": 0.75] : ["calm": 0.88, "dreamy": 0.80]
    a.measures = m
    return a
}
let summary = PromptComposer.summarise(primaryQueue: Array(poolAssets.prefix(2)), libraryAssets: poolAssets, now: now, calendar: cal)
check(!summary.timingOptions.contains { $0.label.contains("20") || $0.label.contains("30") || $0.label.contains("35") },
      "PromptComposer offers realistic DJ set lengths (>= 45 min) and never 20 min (\(summary.timingOptions.map(\.label)))")
check(!summary.ideas.isEmpty && summary.ideas.allSatisfy { !$0.prompt.contains("of 45 minutes") },
      "1-click ideas are dynamically built from pool metadata: \(summary.ideas.map(\.prompt))")
var draft = PromptComposer.Draft()
draft.timing = summary.timingOptions.first { $0.label == "45 min" }
draft.toggleStyle("pop"); draft.toggleStyle("electronic"); draft.toggleMood("calm")
check(draft.compose() == "45 minutes of calm pop into electronic.", "duration + mood + 2 styles: \(draft.compose())")
draft.timing = summary.timingOptions.first { $0.label == "until midnight" }
check(draft.compose() == "Calm pop into electronic until midnight.", "clicking 'until midnight' replaces '45 min' cleanly without broken grammar: \(draft.compose())")
draft.vocal = .femaleOnly; draft.transition = .smooth; draft.toggleAvoid("rap")
check(draft.compose() == "Calm pop into electronic until midnight. Female vocals only, smooth transitions. No rap.",
      "combining timing + styles + mood + vocals + transitions + avoid composes clean sentences: \(draft.compose())")

// Small-model merged stage recovery: when Spark emits [{"styles": ["calm pop", "electronic"], "moods": ["calm"]}, {"styles": [], "moods": []}],
// SetSpec.resolve drops the empty stage and splits on "into" into Part 1 (pop, calm) -> Part 2 (electronic).
var mergedSpark = InterpreterWorker.Extraction()
var ms0 = InterpreterWorker.Extraction.Stage(); ms0.styles = ["calm pop", "electronic"]; ms0.moods = ["calm"]; ms0.energy = 45
let ms1 = InterpreterWorker.Extraction.Stage()
mergedSpark.stages = [ms0, ms1]; mergedSpark.excludedStyles = ["rap"]; mergedSpark.durationPhrase = "45 minutes"; mergedSpark.endingChoice = "duration"
let rMerged = SetSpec.resolve(mergedSpark, text: "45 minutes of calm pop into electronic. No rap.", now: now, timeZone: perth)
check(rMerged.spec.parts.count == 2
      && Genre.expand(rMerged.spec.parts[0].styles).styles == ["pop"] && rMerged.spec.parts[0].moods == ["calm"]
      && rMerged.spec.parts[1].styles == ["electronic"]
      && rMerged.spec.parts[0].energy < rMerged.spec.parts[1].energy,
      "merged 'calm pop into electronic' splits into 2 ordered parts rising in energy: \(rMerged.spec.parts.map { ($0.styles, $0.moods, $0.energy) })")

// Screenshot regression: stale 628-min spec + Spark dropping "1 hour" (`duration_phrase: null`), leaking "trance"/"pop" into stage 1,
// and copying "1" into `energy`. Must resolve to 60 min, Part 1 ambient (calm, 0.30) -> Part 2 trance/pop (peak, 0.88).
var staleSpec = SetSpec(); staleSpec.lengthMinutes = 628
var buggySpark = InterpreterWorker.Extraction()
var bs0 = InterpreterWorker.Extraction.Stage(); bs0.styles = ["ambient", "trance", "pop"]; bs0.moods = ["calm"]; bs0.energy = 1
var bs1 = InterpreterWorker.Extraction.Stage(); bs1.styles = ["pop"]; bs1.moods = ["driving"]; bs1.energy = 1
buggySpark.stages = [bs0, bs1]; buggySpark.excludedStyles = ["rap"]; buggySpark.vocalPreference = "female vocals only"
buggySpark.transitionPreference = "smooth transitions"; buggySpark.durationPhrase = nil
let rBug = SetSpec.resolve(
    buggySpark,
    keeping: staleSpec,
    text: "1 hour of calm ambient into trance pop. Start calm and build to high energy. Female vocals only, smooth transitions. No rap.",
    now: now, timeZone: perth
)
check(rBug.spec.lengthMinutes == 60, "duration backstop overrides stale 628 min with 60 min (got \(rBug.spec.lengthMinutes ?? -1))")
check(rBug.spec.parts.count == 2 && rBug.spec.parts[0].styles == ["ambient"] && rBug.spec.parts[0].moods == ["calm"]
      && Set(rBug.spec.parts[1].styles) == ["trance", "pop"]
      && rBug.spec.parts[0].energy < rBug.spec.parts[1].energy,
      "leaked stage 1 styles are partitioned cleanly and rise from calm to high energy: \(rBug.spec.parts.map { ($0.styles, $0.moods, $0.energy) })")

// Metric filters: Score above 6.5, Danaceability High (typo-tolerant), Approachability above 90% (and decimal 0.9 normalization).
let metricPrompt = "1 hour of calm ambient into trance pop. Start calm and build to high energy. Smooth transitions. No rap. Score above 6.5. Danaceability High. Approachability above 90%."
let parsedMetrics = MetricFilterParser.parse(in: metricPrompt)
check(parsedMetrics.count == 3
      && parsedMetrics[0] == MetricFilter(field: .score, op: .gt, value: 6.5, band: nil)
      && parsedMetrics[1] == MetricFilter(field: .danceability, op: .band, value: nil, band: "high")
      && parsedMetrics[2] == MetricFilter(field: .approachability, op: .gt, value: 90, band: nil),
      "MetricFilterParser parses Score > 6.5, typo 'Danaceability High', and Approachability > 90% without catching 'high energy': \(parsedMetrics.map(\.label))")
let decimalMetrics = MetricFilterParser.parse(in: "score 6.5+ and approachability > 0.9 and high engagement")
check(decimalMetrics == [
    MetricFilter(field: .score, op: .gte, value: 6.5, band: nil),
    MetricFilter(field: .approachability, op: .gt, value: 90, band: nil),
    MetricFilter(field: .engagement, op: .band, value: nil, band: "high")
], "MetricFilterParser handles 6.5+, 0.9 -> 90% normalization, and 'high engagement': \(decimalMetrics.map(\.label))")
let rMetric = SetSpec.resolve(buggySpark, text: metricPrompt, now: now, timeZone: perth)
check(rMetric.spec.metricFilters == parsedMetrics, "SetSpec.resolve attaches parsed metricFilters to spec")
var metricDraft = PromptComposer.Draft()
metricDraft.timing = summary.timingOptions.first { $0.label == "1 hour" }
metricDraft.toggleStyle("ambient"); metricDraft.toggleStyle("trance")
metricDraft.toggleMetric(MetricFilter(field: .score, op: .gt, value: 6.5, band: nil))
metricDraft.toggleMetric(MetricFilter(field: .danceability, op: .band, value: nil, band: "high"))
let composedMetricPrompt = metricDraft.compose()
check(MetricFilterParser.parse(in: composedMetricPrompt) == metricDraft.metrics,
      "PromptComposer metric chips round-trip cleanly through MetricFilterParser: \(composedMetricPrompt)")

// Bidirectional pill sync: editing text ("Score above 6.5" -> "Score above 5", removing "Danceability high") updates Draft pills immediately.
let editedText = "45 minutes of calm ambient into trance. Start energetic and ease down to chill. Male vocals only, club beat-matched transitions. No rap. Score above 5"
let synced = PromptComposer.Draft.parse(from: editedText, summary: summary)
check(synced.timing?.label == "45 min" && synced.styles == ["ambient", "trance"] && synced.styleFlow == .journey
      && synced.moods == ["calm"] && synced.arc == .windDown && synced.vocal == .maleOnly
      && synced.transition == .club && synced.avoid == ["rap"]
      && synced.metrics == [MetricFilter(field: .score, op: .gt, value: 5, band: nil)],
      "Draft.parse keeps all pills in sync with hand-edited prompt text (clears deleted pills and reflects Score > 5): \(synced.metrics.map(\.label))")

// Percentile-driven Quality & feel chips adapt dynamically to each library's actual score/approachability distribution.
let highRatedPool: [Asset] = (0..<8).map { i in
    var a = poolAssets[i % poolAssets.count]
    a.id = UUID(); a.audioRevision = "hi-\(i)"
    a.tech?.tags["TXXX:SB_SCORE_OVERALL"] = String(format: "%.2f", 7.5 + Double(i) * 0.25) // 7.5 ... 9.25 -> p75 = 9.0
    a.measures?.approachability = 0.60 + Double(i) * 0.03 // 60% ... 81% -> p75 = 75%
    a.measures?.danceBand = "high"
    return a
}
let highSummary = PromptComposer.summarise(primaryQueue: [], libraryAssets: highRatedPool, now: now, calendar: cal)
let scoreChipVal = highSummary.metricChips.first { $0.filter.field == .score }?.filter.value ?? 0
check(scoreChipVal >= 8.0, "Quality & feel score threshold adapts dynamically to pool's 75th percentile (got > \(scoreChipVal))")

let rClubFallback = SetSpec.resolve(X(stages: [(["trance"], [])], duration: "45 minutes"), text: "45 minutes of trance, club blends.", now: now, timeZone: perth)
check(rClubFallback.spec.transitions == .club, "SetSpec.resolve falls back to text for 'club blends' when interpreter omits transition_preference")

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
