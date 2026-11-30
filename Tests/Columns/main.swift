import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}

func asset(_ name: String, tags: [String: String] = [:], rating: Double? = nil, score: String? = nil, bpm: Double? = nil, duration: Double = 120) -> Asset {
    var all = tags
    if let score { all["TXXX:SB_SCORE_OVERALL"] = score }
    var tech = Tech(codec: "MP3", formatID: ".mp3", bitrateKbps: 320, frames: 100, tags: all, tagReaderVersion: 2)
    tech.userRating = rating
    tech.userRatingScale = rating == nil ? nil : Tech.ratingScale
    var a = Asset(audioRevision: "rev-" + name, name: name, duration: duration, sampleRate: 48000, channels: 2,
                  locations: [Location(path: "/music/\(name).mp3", size: 4_000_000, modified: Date(timeIntervalSince1970: 0))], tech: tech)
    if let bpm {
        var m = Measures(); m.revision = a.audioRevision; m.version = Measures.minimumVersion; m.bpm = bpm
        a.measures = m
    }
    return a
}

func names(_ query: LibraryQuery, _ assets: [Asset]) -> [String] { assets.filter(query.matches).map(\.name) }

// MARK: the filter language

check(ColumnFilter.parse("", numeric: true) == nil && ColumnFilter.parse("   ", numeric: false) == nil, "an empty box filters nothing")
check(ColumnFilter.parse("Pop", numeric: false) == .contains("pop"), "a text column takes contains, ignoring case")
check(ColumnFilter.parse("<5", numeric: true) == .compare(.less, 5) && ColumnFilter.parse(">= 7.5", numeric: true) == .compare(.greaterOrEqual, 7.5),
      "a number column takes < and >= (spaces ignored)")
check(ColumnFilter.parse("<=7", numeric: true) == .compare(.lessOrEqual, 7) && ColumnFilter.parse("!=0", numeric: true) == .compare(.notEqual, 0)
      && ColumnFilter.parse("=120", numeric: true) == .compare(.equal, 120) && ColumnFilter.parse("120", numeric: true) == .compare(.equal, 120),
      "<=, !=, = and a bare number mean what they say")
check(ColumnFilter.parse("5-7", numeric: true) == .range(5, 7) && ColumnFilter.parse("7 - 5", numeric: true) == .range(5, 7),
      "a range works in either order")
check(ColumnFilter.parse("-3", numeric: true) == .compare(.equal, -3), "a leading minus is a negative number, not a range")
check(ColumnFilter.parse("<abc", numeric: true)?.problem != nil && ColumnFilter.parse("abc", numeric: true)?.problem != nil
      && ColumnFilter.parse("130-", numeric: true)?.problem != nil,
      "text that is not a number expression is reported as unreadable, not silently matched as text")
check(ColumnFilter.parse("<abc", numeric: true)!.matches(shown: "x", number: nil, tolerance: 0), "an unreadable box filters nothing, so it never empties the list")
check(ColumnFilter.parse("-14 to -9", numeric: true) == .range(-14, -9) && ColumnFilter.parse("120..130", numeric: true) == .range(120, 130)
      && ColumnFilter.parse("130-120", numeric: true) == .range(120, 130), "LUFS-style ranges: '-14 to -9', '120..130', and a range typed backwards")
check(ColumnFilter.parse("2:30-4:00", numeric: true, time: true) == .range(150, 240) && ColumnFilter.parse(">3:00", numeric: true, time: true) == .compare(.greater, 180)
      && ColumnFilter.parse(">180", numeric: true, time: true) == .compare(.greater, 180) && ColumnFilter.parse("1:02:03", numeric: true, time: true) == .compare(.equal, 3723),
      "Length reads mm:ss, h:mm:ss and plain seconds")
check(ColumnFilter.parse("2:30", numeric: true, time: false)?.problem != nil, "mm:ss is only read in the Length field")
check(ColumnFilter.parse("ambient, drone", numeric: false) == .terms(include: ["ambient", "drone"], exclude: [])
      && ColumnFilter.parse("!instrumental", numeric: false) == .terms(include: [], exclude: ["instrumental"])
      && ColumnFilter.parse("pop, -live", numeric: false) == .terms(include: ["pop"], exclude: ["live"]),
      "a text box takes commas for 'or' and !word or -word to leave one out")

// The case the owner named: songs with a score below 5.
let low = asset("low", rating: 3.2), mid = asset("mid", rating: 5.0), high = asset("high", rating: 8.4), unrated = asset("unrated")
let rated = [low, mid, high, unrated]
var q = LibraryQuery(); q.columns["rating"] = "<5"
check(names(q, rated) == ["low"], "Score <5 lists only the song scored 3.2: a song with no score is not 'below 5' (\(names(q, rated)))")
q.columns["rating"] = "<=5"; check(names(q, rated) == ["low", "mid"], "Score <=5 includes 5.0")
q.columns["rating"] = ">=5"; check(names(q, rated) == ["mid", "high"], "Score >=5 includes 5.0 and excludes the unrated")
q.columns["rating"] = "5-9"; check(names(q, rated) == ["mid", "high"], "Score 5-9 is a range, both ends included")
q.columns["rating"] = "!=5"; check(names(q, rated) == ["low", "high"], "Score !=5 excludes 5.0 and still excludes the unrated")
q.columns["rating"] = "0"; check(names(q, [asset("zero", rating: 0), unrated]) == ["zero"], "a score of 0 is a score: =0 finds it, and the unrated is not 0")

// SongBench and BPM use the number the cell shows; a value on a rounding edge is equal to its displayed number.
let sb = [asset("a", score: "4.99"), asset("b", score: "5.01"), asset("c")]
q = LibraryQuery(); q.columns["songbench"] = "<5"
check(names(q, sb) == ["a"], "SongBench <5 uses the score itself (4.99 yes, 5.01 no, none no)")
let tempos = [asset("slow", bpm: 89.6), asset("exact", bpm: 120.4), asset("fast", bpm: 150), asset("blank")]
q = LibraryQuery(); q.columns["bpm"] = "=120"
check(names(q, tempos) == ["exact"], "BPM =120 finds the track whose cell reads 120 (stored 120.4)")
q.columns["bpm"] = ">120"; check(names(q, tempos) == ["fast"], "BPM >120 does not include the track that displays 120")
q.columns["bpm"] = "90-130"; check(names(q, tempos) == ["slow", "exact"], "BPM 90-130 includes 89.6, which displays as 90")
let lengths = [asset("short", duration: 59), asset("long", duration: 400)]
q = LibraryQuery(); q.columns["duration"] = ">300"; check(names(q, lengths) == ["long"], "Length >300 means seconds")

// Text columns, several columns at once, and the one-box search together.
let songs = [asset("s1", tags: ["TIT2": "Moon", "TPE1": "Ana", "TCON": "Pop"], rating: 7),
             asset("s2", tags: ["TIT2": "Sun", "TPE1": "Ana", "TCON": "Rock"], rating: 3),
             asset("s3", tags: ["TIT2": "Moonlight", "TPE1": "Bo", "TCON": "Pop"], rating: 9)]
q = LibraryQuery(); q.columns["title"] = "moon"; check(names(q, songs) == ["s1", "s3"], "Title contains 'moon' finds Moon and Moonlight")
q.columns["artist"] = "ana"; check(names(q, songs) == ["s1"], "two column filters must both match")
q.columns["rating"] = ">8"; check(names(q, songs).isEmpty, "...and a third that rules the rest out leaves none")
q = LibraryQuery(); q.columns["genre"] = "pop"; q.text = "bo"
check(names(q, songs) == ["s3"], "a column filter and the search box both apply")
q = LibraryQuery(); q.columns["rating"] = "<5"; check(q.isActive, "a column filter makes the query active, so Reset and the chips see it")
check(LibraryQuery() != q && LibraryQuery().columns.isEmpty, "an empty query has no column filters")

// MARK: what may be edited, and what is refused

check(ColumnValues.editable == ["title", "artist", "album", "genre", "year", "track", "comment", "rating"],
      "the editable columns are the standard ID3 fields and the score")
for key in ["bpm", "key", "mood", "energy", "lufs", "songbench", "sb_melody", "duration", "format", "name", "path", "tags"] {
    check(!ColumnValues.editable.contains(key), "\(key) is a measurement or a property, not editable")
}
check(ColumnValues.check("title", "  Hello  ") == .value("Hello") && ColumnValues.check("title", "   ") == .value(""), "text is trimmed and empty text means remove")
check(ColumnValues.check("title", "a\nb") == .failure("Title must be one line."), "a title cannot hold a line break")
check(ColumnValues.check("comment", "a\nb") == .value("a\nb"), "a comment can")
check(ColumnValues.check("year", "1999") == .value("1999") && ColumnValues.check("year", "99") != .value("99") && ColumnValues.check("year", "abcd") != .value("abcd"),
      "year must be four digits")
check(ColumnValues.check("track", "3") == .value("3") && ColumnValues.check("track", "3/12") == .value("3/12") && ColumnValues.check("track", "x") != .value("x")
      && ColumnValues.check("track", "3/") != .value("3/"), "track is a number or number/total")
check(ColumnValues.check("rating", "5.4") == .value("5.4") && ColumnValues.check("rating", "5.55") != .value("5.55")
      && ColumnValues.check("rating", "10.1") != .value("10.1") && ColumnValues.check("rating", "-1") != .value("-1")
      && ColumnValues.check("rating", "abc") != .value("abc") && ColumnValues.check("rating", "7") == .value("7.0"), "score is 0 to 10 in steps of 0.1")

// The library's own copy of the tags after an edit: the field's keys change, nothing else does.
let before = ["title": "Old", "TIT2": "Old", "TPE1": "Ana", "TPE2": "Album Artist", "TXXX:SB_SCORE_OVERALL": "7.5", "TBPM": "120"]
let after = ColumnValues.tags(afterSetting: "title", to: "New", in: before)
check(after["title"] == "New" && after["TIT2"] == "New" && after["TPE1"] == "Ana" && after["TXXX:SB_SCORE_OVERALL"] == "7.5" && after["TBPM"] == "120",
      "editing Title changes both title keys and nothing else")
let artist = ColumnValues.tags(afterSetting: "artist", to: "Bo", in: before)
check(artist["artist"] == "Bo" && artist["TPE1"] == "Bo" && artist["TPE2"] == "Album Artist", "editing Artist leaves the album artist alone")
let cleared = ColumnValues.tags(afterSetting: "title", to: "", in: before)
check(cleared["title"] == nil && cleared["TIT2"] == nil && cleared.count == before.count - 2, "an empty value removes the field's keys")
check(ColumnValues.tags(afterSetting: "bpm", to: "1", in: before) == before, "an analysis field name changes nothing")
check(ColumnValues.editText(asset("x", tags: ["TYER": "1999-05"]), "year") == "1999" && ColumnValues.text(asset("x", tags: ["TYER": "1999-05"]), "year") == "1999",
      "a full date shows and edits as its year")
check(ColumnValues.text(asset("x", tags: ["TRCK": "3/12"]), "track") == "3/12" && ColumnValues.number(asset("x", tags: ["TRCK": "3/12"]), "track") == 3,
      "track shows as written and filters as its number")

// Why a cell will not open: measurements are not tags, and only an MP3's tags are written. The reason is shown to the listener.
let mp3Song = asset("song"), wavSong: Asset = {
    var a = asset("clip")
    a.locations = [Location(path: "/music/clip.wav", size: 4_000_000, modified: Date(timeIntervalSince1970: 0))]
    return a
}()
check(ColumnValues.editBlocker(mp3Song, "title") == nil && ColumnValues.editBlocker(mp3Song, "comment") == nil, "an MP3's title and comment can be edited")
check(ColumnValues.editBlocker(wavSong, "title")?.contains("not an MP3") == true && ColumnValues.editBlocker(wavSong, "title")?.contains("clip.wav") == true,
      "a WAV's title is refused, and the reason names the file and why")
check(ColumnValues.editBlocker(wavSong, "rating") == nil, "a WAV's score can still be set: it lives in the library")
check(ColumnValues.editBlocker(mp3Song, "bpm")?.contains("measured") == true && ColumnValues.editBlocker(mp3Song, "key") != nil, "BPM and key are refused as measured, with a reason")

// A comment is the planner's genre evidence, so editing it changes what DJ Spark matches. Both keys it lives under are updated.
let generated = ["comments": "English, 92 BPM, Electropop, Dark Pop", "COMM:": "English, 92 BPM, Electropop, Dark Pop"]
check(Genre.evidence(tags: generated).strong.contains("electropop"), "a generator comment names the style Electropop")
let rewritten = ColumnValues.tags(afterSetting: "comment", to: "English, 128 BPM, Techno, House", in: generated)
check(rewritten["comments"] == "English, 128 BPM, Techno, House" && rewritten["COMM:"] == rewritten["comments"], "editing Comment updates both keys it lives under")
check(Genre.evidence(tags: rewritten).strong.contains("techno") && !Genre.evidence(tags: rewritten).strong.contains("electropop"),
      "after the edit the planner's genre evidence says Techno, not Electropop")
let generatorNote = "Global Metadata\nBasic Attributes: bpm is 92.\nGlobal Emotional Progression: calm"
check(ColumnValues.editText(asset("g", tags: ["comments": generatorNote]), "comment") == generatorNote, "the comment editor starts from the full multi-line text")
check(ColumnValues.check("comment", generatorNote) == .value(generatorNote), "a multi-line comment is accepted as it is, line breaks kept")
check(ColumnValues.text(asset("g", tags: ["comments": generatorNote]), "comment") == "Global Metadata · Basic Attributes: bpm is 92. · Global Emotional Progression: calm",
      "the cell shows a multi-line comment on one line")

// MARK: the default order

let library = [
    asset("no-tags-b"), asset("no-tags-a"),
    asset("t3", tags: ["TPE1": "Zed", "TALB": "Z-Album", "TRCK": "3", "TIT2": "Third"]),
    asset("t1", tags: ["TPE1": "Zed", "TALB": "Z-Album", "TRCK": "1", "TIT2": "First"]),
    asset("t10", tags: ["TPE1": "Zed", "TALB": "Z-Album", "TRCK": "10", "TIT2": "Tenth"]),
    asset("other-album", tags: ["TPE1": "Zed", "TALB": "A-Album", "TRCK": "5", "TIT2": "Five"]),
    asset("ana", tags: ["TPE1": "ana", "TALB": "Solo", "TRCK": "2", "TIT2": "Beta"]),
    asset("ana-untracked", tags: ["TPE1": "ana", "TALB": "Solo", "TIT2": "Alpha"]),
    asset("ana-ten", tags: ["TPE1": "ana", "TALB": "Solo", "TRCK": "10", "TIT2": "Omega"])
]
let ordered = LibraryOrder.sorted(library).map(\.name)
check(ordered == ["ana", "ana-ten", "ana-untracked", "other-album", "t1", "t3", "t10", "no-tags-a", "no-tags-b"],
      "default order: artist, then album, then track as a number (1, 3, 10), untracked after tracked, untagged last by file name (\(ordered))")
check(LibraryOrder.sorted(library.reversed()).map(\.name) == ordered, "the same order whatever order the library arrives in")
check(LibraryOrder.sorted([]).isEmpty, "an empty library sorts to an empty list")

// MARK: which cover the queue panel shows

let onAir = asset("on-air"), picked = asset("picked"), other = asset("other")
check(CoverChoice.asset(isPlaying: true, onAir: onAir, selected: picked)?.name == "on-air", "while music plays the cover is the song on air, not the selected row")
check(CoverChoice.asset(isPlaying: false, onAir: onAir, selected: picked)?.name == "picked", "paused or stopped, a selected recording's cover is shown")
check(CoverChoice.asset(isPlaying: false, onAir: onAir, selected: nil)?.name == "on-air", "nothing selected: a paused set keeps its cover")

// MARK: one kind of filter box for everything (the old chips and dropdowns are typed boxes now)
func keyed(_ name: String, key: String, minor: Bool) -> Asset {
    var a = asset(name)
    var tech = a.tech!; tech.userKey = UserKey(tonic: key, minor: minor); a.tech = tech
    return a
}
let keys = [keyed("c-major", key: "C", minor: false), keyed("a-minor", key: "A", minor: true), keyed("g-major", key: "G", minor: false)]
let camelots = keys.map { $0.camelot }
check(camelots == ["8B", "8A", "9B"], "fixture keys are C major 8B, A minor 8A, G major 9B (\(camelots))")
q = LibraryQuery(); q.columns["key"] = "8B"; check(names(q, keys) == ["c-major"], "Key 8B is exact: it lists C major only, not 8A")
q.columns["key"] = "8b"; check(names(q, keys) == ["c-major"], "a Camelot code is case-insensitive")
q.columns["key"] = "Am"; check(names(q, keys) == ["a-minor"], "a key name that is not a Camelot code is a plain contains (the cell reads 'Am · 8A')")
check(ColumnValues.camelotCode("1A") == "1A" && ColumnValues.camelotCode("12b") == "12B" && ColumnValues.camelotCode("13A") == nil
      && ColumnValues.camelotCode("A1") == nil && ColumnValues.camelotCode("11") == nil, "only 1A to 12B count as Camelot codes")
let unkeyed = asset("none")
q = LibraryQuery(); q.columns["key"] = "1A"
check(names(q, [unkeyed]).isEmpty, "Key 1A never lists a recording with no key")

let ready = asset("ready", bpm: 120), blank = asset("blank")
var offline = asset("offline"); offline.locations[0].available = false
q = LibraryQuery(); q.columns["status"] = "ready"; check(names(q, [ready, offline]) == ["ready"], "Status ready lists only available files")
q.columns["status"] = "unavail"; check(names(q, [ready, offline]) == ["offline"], "Status unavail lists only unavailable files")
q = LibraryQuery(); q.columns["analysis"] = "analysed"; check(names(q, [ready, blank]) == ["ready"], "Analysis analysed lists only analysed recordings")
q.columns["analysis"] = "pending"; check(names(q, [ready, blank]) == ["blank"], "Analysis pending lists only the rest")
q = LibraryQuery(); q.columns["duration"] = "60-180"
check(names(q, [asset("s", duration: 59), asset("m", duration: 90), asset("l", duration: 200)]) == ["m"], "Length 60-180 replaces the 1 to 3 minutes dropdown")
q = LibraryQuery(); q.columns["rate"] = "44100"
check(names(q, [asset("hz48")]).isEmpty, "Sample rate 44100 does not list a 48 kHz file")
q.columns["rate"] = "48000"; check(names(q, [asset("hz48")]) == ["hz48"], "Sample rate 48000 lists it")
q = LibraryQuery(); q.columns["format"] = "mp3"; check(names(q, [asset("mp3")]) == ["mp3"], "Format mp3 replaces the codec chips")
check(ColumnValues.filterOnly.map(\.key) == ["status", "analysis"] && ColumnValues.prompt("key").contains("8B"), "the two fields without a column are offered, with a hint")

// MARK: the richer filter boxes: key names, dates, "or" lists, exclusions, problems
let moods = [asset("calm", tags: ["TCON": "Ambient"]), asset("deep", tags: ["TCON": "Drone"]), asset("loud", tags: ["TCON": "Techno"]),
             asset("live", tags: ["TCON": "Ambient Live"])]
q = LibraryQuery(); q.columns["genre"] = "ambient, drone"
check(names(q, moods) == ["calm", "deep", "live"], "Genre 'ambient, drone' is an OR: both genres, and 'Ambient Live' contains ambient")
q.columns["genre"] = "ambient, !live"
check(names(q, moods) == ["calm"], "Genre 'ambient, !live' lists ambient without the live ones")
q.columns["genre"] = "!techno"
check(names(q, moods) == ["calm", "deep", "live"], "a lone exclusion lists everything except it")
q = LibraryQuery(); q.columns["genre"] = "ambient"; q.columns["title"] = "!x"
check(names(q, moods) == ["calm", "live"], "OR inside a field and AND between fields")

let keyNames = [keyed("c-major", key: "C", minor: false), keyed("a-minor", key: "A", minor: true), keyed("g-major", key: "G", minor: false),
                keyed("f-sharp-minor", key: "F#", minor: true)]
for (typed, want) in [("Am", ["a-minor"]), ("C maj", ["c-major"]), ("c", ["c-major"]), ("F#m", ["f-sharp-minor"]), ("Gb", []),
                      ("8B, 9B", ["c-major", "g-major"]), ("8B, 8A", ["c-major", "a-minor"]), ("minor", ["a-minor", "f-sharp-minor"]),
                      ("major", ["c-major", "g-major"]), ("Am, G", ["a-minor", "g-major"])] {
    q = LibraryQuery(); q.columns["key"] = typed
    check(names(q, keyNames) == want, "Key '\(typed)' lists \(want) (got \(names(q, keyNames)))")
}
q = LibraryQuery(); q.columns["key"] = "minor"
check(names(q, [asset("no-key")]).isEmpty, "Key 'minor' never lists a recording with no key")

// Dates, against a fixed 'now' and a fixed time zone so the test does not depend on the day it runs.
var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
func day(_ y: Int, _ m: Int, _ d: Int) -> Date { utc.date(from: DateComponents(year: y, month: m, day: d, hour: 12))! }
let now = day(2026, 11, 24)
func dated(_ name: String, _ date: Date) -> Asset { var a = asset(name); a.locations[0].created = date; return a }
let files = [dated("today", day(2026, 11, 24)), dated("lastweek", day(2026, 11, 20)), dated("march", day(2026, 3, 15)), dated("old", day(2025, 6, 1))]
func filtered(_ text: String) -> [String] {
    guard let f = DateFilter.parse(text, now: now, calendar: utc) else { return ["<unreadable>"] }
    return files.filter { $0.created.map(f.contains) ?? false }.map(\.name)
}
check(filtered("today") == ["today"], "Created 'today'")
check(filtered("7d") == ["today", "lastweek"] && filtered("last 7 days") == ["today", "lastweek"], "Created '7d' and 'last 7 days' reach back a week")
check(filtered("2026-03") == ["march"] && filtered("2026-03-15") == ["march"] && filtered("2026-03-16") == [], "Created by month and by exact day")
check(filtered("2026") == ["today", "lastweek", "march"] && filtered("this year") == ["today", "lastweek", "march"], "Created by year and 'this year'")
check(filtered("2025-01..2025-12") == ["old"] && filtered("2026-03 to 2026-11-20") == ["lastweek", "march"], "Created ranges, with '..' and 'to'")
check(filtered(">=2026-11-01") == ["today", "lastweek"] && filtered("<2026") == ["old"] && filtered("<=2026-03") == ["march", "old"], "Created sides: >=, <, <=")
check(filtered("yesterday") == [] && filtered("2026-02-31") == ["<unreadable>"] && filtered("soon") == ["<unreadable>"],
      "Created 'yesterday' lists nothing here, and an impossible or unknown date is unreadable")
q = LibraryQuery(); q.columns["created"] = "7d"
check(names(q, [asset("undated")]).isEmpty, "a file with no creation date never matches a date filter")

// Problems are reported per box and a bad box filters nothing.
q = LibraryQuery(); q.columns["bpm"] = "fast"; q.columns["created"] = "someday"; q.columns["title"] = "moon"; q.columns["duration"] = "1:00-3:00"
let found = q.problems()
check(Set(found.keys) == ["bpm", "created"] && found["bpm"]?.contains("Not a number") == true && found["created"]?.contains("Not a date") == true,
      "an unreadable BPM and an unreadable date are each reported; Title and Length are fine (\(found.keys.sorted()))")
check(names(q, songs) == ["s1", "s3"], "the two unreadable boxes filter nothing: Title 'moon' alone decides")
check(LibraryQuery().problems().isEmpty, "an empty query has no problems")

// One compiled predicate per change: the same answers as asking row by row, and fast on a large library.
q = LibraryQuery(); q.columns["rating"] = "<5"; q.columns["genre"] = "pop, rock"; q.text = "o"
let predicate = q.predicate()
check(songs.filter(predicate).map(\.name) == songs.filter(q.matches).map(\.name), "the compiled predicate answers like matches(_:)")
func bulkAsset(_ n: Int) -> Asset {
    let genre: String = n % 3 == 0 ? "Pop" : "Rock"
    let score: Double = Double(n % 100) / 10
    let tempo: Double = Double(60 + n % 120)
    return asset("t\(n)", tags: ["TCON": genre], rating: score, bpm: tempo)
}
let thousands: [Asset] = (0..<10_000).map { bulkAsset($0) }
q = LibraryQuery(); q.columns["rating"] = "<5"; q.columns["bpm"] = "100-130"; q.columns["genre"] = "pop, rock"
let started = Date(); let kept = thousands.filter(q.predicate()).count; let spent = Date().timeIntervalSince(started)
check(kept > 0 && spent < 0.25, String(format: "three filters over 10,000 recordings keep %d in %.0f ms (limit 250)", kept, spent * 1000))
print(String(format: "  measured: 10,000 recordings, three filters (score, bpm range, genre list): %.1f ms", spent * 1000))

// Plays
var played = asset("played"); played.plays = 4
check(ColumnValues.text(played, "plays") == "4" && ColumnValues.number(played, "plays") == 4 && ColumnValues.isNumeric("plays"), "the Plays column shows the count and sorts as a number")
q = LibraryQuery(); q.columns["plays"] = "0"; check(names(q, [played, asset("never")]) == ["never"], "Plays '0' lists the recordings never played")
q.columns["plays"] = ">=3"; check(names(q, [played, asset("never")]) == ["played"], "Plays '>=3' lists the often-played")

// MARK: the Created column (a file's creation date, kept per location since the first scan)
var born = asset("born")
born.locations[0].created = Date(timeIntervalSince1970: 1_700_000_000)
var copy = born.locations[0]; copy.path = "/backup/born.mp3"; copy.created = Date(timeIntervalSince1970: 1_600_000_000)
born.locations.append(copy)
check(born.created == Date(timeIntervalSince1970: 1_600_000_000), "with two copies, Created is the earlier date: the original's")
check(ColumnValues.text(born, "created") == Date(timeIntervalSince1970: 1_600_000_000).formatted(date: .numeric, time: .shortened),
      "the Created cell shows the date and time like the Modified cell")
let undated = asset("undated")
check(undated.created == nil && ColumnValues.text(undated, "created") == "\u{2014}", "a file with no creation date shows a dash, not 1970 or 2001")
check(!ColumnValues.isNumeric("created"), "Created filters as text (contains), like Modified")

check(CoverChoice.asset(isPlaying: false, onAir: nil, selected: picked)?.name == "picked", "with nothing loaded the selected recording's cover is shown")
check(CoverChoice.asset(isPlaying: true, onAir: nil, selected: picked)?.name == "picked", "playing with no deck loaded still shows the selection")
check(CoverChoice.asset(isPlaying: false, onAir: nil, selected: nil) == nil, "nothing playing and nothing selected shows no cover")
let shown = [picked, other, onAir]
check(CoverChoice.firstSelected(in: shown, selection: [other.id, onAir.id]) == other.id, "with several rows selected the topmost one in the list is used")
check(CoverChoice.firstSelected(in: shown, selection: []) == nil, "no selection gives no id")
check(CoverChoice.firstSelected(in: [picked], selection: [other.id]) == nil, "a selection filtered out of the list gives no id")
var moved = picked; moved.locations[0].modified = Date(timeIntervalSince1970: 99)
check(CoverChoice.loadKey(picked) != CoverChoice.loadKey(moved) && CoverChoice.loadKey(nil) == "none",
      "a re-tagged file (new date) loads its cover again")

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
