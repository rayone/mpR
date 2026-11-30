import Foundation

var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }
func near(_ a: Double, _ b: Double, _ eps: Double = 1e-9) -> Bool { abs(a - b) <= eps }

let perth = TimeZone(identifier: "Australia/Perth")!
var cal = Calendar(identifier: .gregorian); cal.timeZone = perth
let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 23, minute: 40))!

// Clock policy: Perth 23:40.
check(ClockPolicy.resolve(.duration(seconds: 4800), now: now).seconds == 4800, "1 hr 20 mins = 4800 s")
let dl = ClockPolicy.nextOccurrence(hour: 0, minute: 30, after: now, timeZone: perth)!
check(near(dl.date.timeIntervalSince(now), 3000), "until 00:30 = 3000 s across midnight")
check(ClockPolicy.resolve(.deadline(instant: dl.date, timeZoneID: perth.identifier), now: now).seconds == 3000, "deadline rule resolves to 3000 s")
check(ClockPolicy.resolve(.earliest(seconds: 4800, instant: dl.date, timeZoneID: perth.identifier), now: now).seconds == 3000, "whichever first picks 3000")
check(ClockPolicy.resolve(.earliest(seconds: 1200, instant: dl.date, timeZoneID: perth.identifier), now: now).seconds == 1200, "whichever first picks 1200")
let past = ClockPolicy.resolve(.deadline(instant: now.addingTimeInterval(-60), timeZoneID: perth.identifier), now: now)
check(past.seconds == 0, "expired deadline leaves 0 s")
// Pause semantics.
check(ClockPolicy.remaining(.duration(seconds: 4800), audibleElapsed: 600, now: now.addingTimeInterval(1800)) == 4200, "duration ignores pause time")
check(near(ClockPolicy.remaining(.deadline(instant: dl.date, timeZoneID: "x"), audibleElapsed: 600, now: now.addingTimeInterval(1800)), 1200), "deadline consumes pause time")
// DST: Sydney clocks go forward 2026-10-04 02:00 -> 03:00; 02:30 does not exist. Ends 2026-04-05 03:00 -> 02:00; 02:30 repeats.
let syd = TimeZone(identifier: "Australia/Sydney")!
var sc = Calendar(identifier: .gregorian); sc.timeZone = syd
let beforeGap = sc.date(from: DateComponents(year: 2026, month: 10, day: 4, hour: 0, minute: 10))!
let gap = ClockPolicy.nextOccurrence(hour: 2, minute: 30, after: beforeGap, timeZone: syd)
check(gap?.warning?.contains("does not exist") == true, "nonexistent local time is flagged: \(gap?.warning ?? "nil")")
let beforeRepeat = sc.date(from: DateComponents(year: 2026, month: 4, day: 5, hour: 0, minute: 10))!
let rep = ClockPolicy.nextOccurrence(hour: 2, minute: 30, after: beforeRepeat, timeZone: syd)
check(rep?.warning?.contains("twice") == true, "repeated local time is flagged: \(rep?.warning ?? "nil")")

// Cue window: 24 s outro, 8 s intro -> 8 s overlap starting 16 s into the outro.
let o1 = CueWindow.overlap(outroSeconds: 24, introSeconds: 8)!
check(o1.length == 8 && o1.outgoingOffset == 16 && o1.incomingOffset == 0, "24 s outro / 8 s intro: 8 s overlap at +16 s")
let o2 = CueWindow.overlap(outroSeconds: 8, introSeconds: 24)!
check(o2.length == 8 && o2.outgoingOffset == 0 && o2.incomingOffset == 0, "8 s outro / 24 s intro: start alignment")
check(CueWindow.overlap(outroSeconds: 0, introSeconds: 8) == nil, "missing span has no overlap")
check(!CueSet(introStart: 10, introEnd: 5).isValid, "reversed intro pair is invalid")

// Timing fixture from the spec: 5,520,000 frames at 48 kHz.
let fixture = """
{"version":1,"outputRateHz":48000,"endFrame":5520000,
"assets":[{"id":"a","path":"Music/a.mp3","revision":"fixture-a","sourceRateHz":48000},{"id":"b","path":"Music/b.mp3","revision":"fixture-b","sourceRateHz":48000}],
"entries":[{"id":"e1","asset":"a","sourceFrames":[0,2880000],"outputFrames":[0,2880000],"rate":[[0,1.0]]},
{"id":"e2","asset":"b","sourceFrames":[0,2880000],"outputFrames":[2640000,5520000],"rate":[[0,1.0]]}],
"transitions":[{"from":"e1","to":"e2","outputFrames":[2640000,2880000],"curve":"equalPowerV1"}],"masterEffects":[]}
"""
let plan = try! JSONDecoder().decode(MixPlan.self, from: Data(fixture.utf8))
check((try? PlanMath.validate(plan, portable: true)) != nil, "spec fixture validates")
check(plan.endFrame == 5_520_000 && plan.endFrame == Int64(115 * 48000), "fixture ends at 5,520,000 frames (115 s)")
let e2 = plan.entries[1]
check(PlanMath.sourceFramesConsumed(e2, sourceRate: 48000, outputRate: 48000) == 2_880_000, "unity rate consumes all source frames")
let ep = PlanMath.equalPower(0.5)
check(near(ep.out, ep.inc, 1e-12) && near(ep.out * ep.out + ep.inc * ep.inc, 1), "equalPowerV1 is equal-power at midpoint")
check(PlanMath.equalPower(0).out == 1 && near(PlanMath.equalPower(1).inc, 1), "equalPowerV1 endpoints")

// Rejections.
func bad(_ edit: (inout MixPlan) -> Void) -> Bool { var p = plan; edit(&p); return (try? PlanMath.validate(p, portable: true)) == nil }
check(bad { $0.version = 2 }, "unknown major version rejected")
check(bad { $0.assets[0].path = "/tmp/example/a.mp3" }, "absolute path rejected")
check(bad { $0.assets[0].path = "../a.mp3" }, "traversal rejected")
check(bad { $0.entries[0].sourceFrames = [10, 5] }, "reversed range rejected")
check(bad { $0.entries[0].rate = [[0, 1], [0, 1.1]] }, "non-increasing rate offsets rejected")
check(bad { $0.transitions[0].from = "zz" }, "dangling transition reference rejected")
check(bad { $0.endFrame = 5_519_999 }, "endFrame mismatch rejected")

// Session arithmetic: 190, 205, 185, 200 with three 20 s overlaps = 720 s.
check(PlanMath.audibleSeconds(excerpts: [190, 205, 185, 200], overlaps: [20, 20, 20]) == 720, "12-minute example is 720 s")
// Rate envelope: 1.0 -> 1.1 linearly over 100 output frames at 100 Hz consumes 105 source frames.
let ramp = MixPlan.Entry(id: "r", asset: "a", sourceFrames: [0, 105], outputFrames: [0, 100], rate: [[0, 1.0], [100, 1.1]])
check(PlanMath.sourceFramesConsumed(ramp, sourceRate: 100, outputRate: 100) == 105, "linear rate envelope integrates exactly")
check(near(PlanMath.interpolate([[0, 0], [10, 1]], at: 5, default: 1), 0.5) && PlanMath.interpolate([[0, 0], [10, 1]], at: 99, default: 1) == 1, "interpolate holds endpoint")

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
