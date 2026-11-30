import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
// Experiment (not a pass/fail test): mpR planner on the synthetic trance/ambient fixtures,
// "uplifting trance that tails off into dark ambient pads", 900 s (23:40 -> 23:55), scored on ground truth.
let root = (ProcessInfo.processInfo.environment["MPR_ROOT"] ?? FileManager.default.currentDirectoryPath) + "/experiments/dclap"
guard ["/out/planning_input.json", "/fixtures/ground_truth.json"].allSatisfy({ FileManager.default.fileExists(atPath: root + $0) }) else { print("SKIP: experiment fixtures not present (experiments/dclap/out and fixtures are generated and gitignored)"); exit(0) }
struct Cue: Codable { var frame: Int64; var score: Double; var onDownbeat: Bool; var sectionBoundary: Bool }
struct T: Codable {
    var name: String; var path: String; var revision: String; var sampleRate: Int; var frames: Int64
    var bpm: Double?; var bpmConfident: Bool; var beatStability: Double?; var meter: Int?; var downbeatFrames: [Int]
    var camelot: String?; var keyConfident: Bool; var energy: [Double]; var leading: Double; var trailing: Double; var ending: String
    var signalVibe: [String: Double]; var workerEntry: [Cue]; var workerExit: [Cue]
    var dclapVibe: [String: Double]; var dclapEntry: [Cue]; var dclapExit: [Cue]
}
struct In: Codable { var tracks: [T]; var keywordWeights: [String: [String: Double]] }
let inp = try! JSONDecoder().decode(In.self, from: Data(contentsOf: URL(fileURLWithPath: root + "/out/planning_input.json")))
struct Seg: Decodable { }
let truthRaw = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: root + "/fixtures/ground_truth.json"))) as! [String: [String: Any]]
func label(_ file: String, _ t: Double) -> String {
    let segs = truthRaw[file]!["segments"] as! [[Any]]
    for s in segs { if t >= (s[0] as! NSNumber).doubleValue && t < (s[1] as! NSNumber).doubleValue { return s[2] as! String } }
    return segs.last![2] as! String
}
func cues(_ c: [Cue]) -> [CueCandidate] { c.map { CueCandidate(frame: $0.frame, score: $0.score, onDownbeat: $0.onDownbeat, sectionBoundary: $0.sectionBoundary) } }

enum Config: String { case A = "A mpR as built (signal vibe + worker cues)", B = "B + DCLAP passages (DCLAP vibe + DCLAP cues)" }
func build(_ cfg: Config) -> [PlanningTrack] {
    inp.tracks.map { t in
        var p = PlanningTrack(id: UUID(), revision: t.revision, name: t.name, path: t.path, sampleRate: t.sampleRate, frames: t.frames)
        p.measures.bpm = t.bpm; p.measures.bpmConfident = t.bpmConfident; p.measures.beatStability = t.beatStability; p.measures.meter = t.meter
        // The fixture records only whether the key was confident, not the margins, so a confident key enters as a trusted one.
        p.downbeatFrames = t.downbeatFrames.map(Int64.init); p.measures.camelot = t.camelot; p.keyConfirmed = t.keyConfident
        p.energySeries = t.energy; p.energyHop = 1; p.measures.leadingSilence = t.leading; p.measures.trailingSilence = t.trailing
        p.measures.endingKind = t.ending
        switch cfg {
        case .A: p.vibe = t.signalVibe; p.entryCues = cues(t.workerEntry); p.exitCues = cues(t.workerExit)
        case .B: p.vibe = t.dclapVibe; p.entryCues = cues(t.dclapEntry); p.exitCues = cues(t.dclapExit)
        }
        p.vocalSeries = Array(repeating: 0, count: Int(t.frames) / t.sampleRate)   // instrumental fixtures (known)
        return p
    }
}
func brief(_ cfg: Config, total: Double) -> SessionBrief {
    let tr: [String: Double], am: [String: Double]
    switch cfg {
    case .A: tr = inp.keywordWeights["trance"]!; am = inp.keywordWeights["ambient"]!
    case .B: tr = ["uplifting trance": 1]; am = ["dark ambient pads": 1]
    }
    let mix = { (a: Double) -> [String: Double] in
        var o: [String: Double] = [:]
        for (k, v) in tr { o[k] = v * (1 - a) }
        for (k, v) in am { o[k] = (o[k] ?? 0) + v * a }
        return o
    }
    let st = [Stage(startSeconds: 0, endSeconds: total * 0.35, energyStart: 0.8, energyEnd: 0.8, shape: .hold, vibe: tr),
              Stage(startSeconds: total * 0.35, endSeconds: total * 0.65, energyStart: 0.8, energyEnd: 0.3, shape: .linear, vibe: mix(0.5)),
              Stage(startSeconds: total * 0.65, endSeconds: total, energyStart: 0.25, energyEnd: 0.25, shape: .hold, vibe: am)]
    var b = SessionBrief(originalText: "Play uplifting trance that tails off into dark ambient pads until 00:30.", ending: .duration(seconds: total), stages: st)
    b.vocal = .none; b.transitionStyle = .subtle
    return b
}

func run(_ cfg: Config, total: Double) {
    let tracks = build(cfg)
    let res = Planner().plan(tracks: tracks, brief: brief(cfg, total: total), now: Date(timeIntervalSince1970: 0))
    print("\n== \(cfg.rawValue)  requested \(Int(total)) s")
    guard let p = res.plan else { print("  no plan: \(res.diagnostics.infeasible ?? "?")"); return }
    let R = Double(p.outputRateHz)
    var labels: [String] = []
    let sec = Int(Double(p.endFrame) / R)
    for s in 0..<sec {
        let mid = (Double(s) + 0.5) * R
        let act = p.entries.filter { Double($0.outputFrames[0]) <= mid && mid < Double($0.outputFrames[1]) }
        guard let e = act.last else { labels.append("gap"); continue }       // later entry is the incoming deck in an overlap
        let a = p.assets.first { $0.id == e.asset }!; let name = inp.tracks.first { $0.revision == a.revision }!.name
        let rate = e.rate.first?[1] ?? 1
        let srcT = Double(e.sourceFrames[0]) / Double(a.sourceRateHz) + (mid - Double(e.outputFrames[0])) / R * rate
        labels.append(label(name, srcT))
    }
    for (i, e) in p.entries.enumerated() {
        let a = p.assets.first { $0.id == e.asset }!; let name = inp.tracks.first { $0.revision == a.revision }!.name
        let tr = i > 0 ? (p.transitions.first { $0.to == e.id }?.technique ?? "handoff") : "start"
        print(String(format: "  %-30@ src %5.0f-%5.0f s  at %5.0f s  via %@", name as NSString, Double(e.sourceFrames[0]) / Double(a.sourceRateHz), Double(e.sourceFrames[1]) / Double(a.sourceRateHz), Double(e.outputFrames[0]) / R, tr as NSString))
    }
    let n = labels.count
    let early = labels.prefix(n / 4), late = labels.suffix(n / 4)
    let firstNon = labels.firstIndex { $0 != "trance" } ?? n
    var tail = 0; for l in labels.reversed() { if l == "ambient" { tail += 1 } else { break } }
    let f = { (xs: ArraySlice<String>, l: String) in xs.isEmpty ? 0 : Double(xs.filter { $0 == l }.count) / Double(xs.count) }
    print(String(format: "  TRACK CHOICE   trance in first 25%%: %.2f | leaves trance at %.0f%% | ambient in last 25%%: %.2f | sustained ambient tail: %d s",
                 f(early, "trance"), 100 * Double(firstNon) / Double(n), f(late, "ambient"), tail))
    print(String(format: "  DEADLINE       planned %.1f s vs %.0f s requested (error %+.1f s)", res.diagnostics.achievedSeconds, total, res.diagnostics.achievedSeconds - total))
    let techs = Dictionary(grouping: p.transitions.map { $0.technique ?? "?" }, by: { $0 }).mapValues(\.count)
    print("  TRANSITIONS    \(techs)  | energy error \(String(format: "%.3f", res.diagnostics.meanEnergyError)) | unmet: \(res.diagnostics.unmet)")
}
for total in [900.0, 1200.0] { run(.A, total: total); run(.B, total: total) }
