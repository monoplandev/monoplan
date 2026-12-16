#if canImport(AppKit)
import AppKit

/// `MONOPLAN_TIMING=1`: what scrolling a list costs, to stderr, one
/// line per burst of scrolling (written once the scroll has been still
/// for a moment).
///
/// A tick is one move of the scroll position. `render` is the list's
/// own pass inside it (rows out, rows in, each one configured); a
/// `pass` is the whole turn of the main run loop around it, so it also
/// holds what AppKit does afterwards for the rows that pass touched:
/// layout, drawing, the layer commit. A pass over a frame's length is
/// a frame the scroll could not keep.
///
/// `DndTiming.measure` names a piece of work the host wants told apart
/// inside those passes (its view update, a row's layout, its drawing):
/// each is summed over the burst's passes, with how often it ran and
/// the most it took in one pass. What no name accounts for is AppKit's.
public enum DndTiming {
    public static let enabled = DndScrollTiming.enabled

    /// Run `body`, timed under `name` when timing is on. Main thread.
    @inline(__always)
    public static func measure<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        guard enabled else { return try body() }
        let start = CACurrentMediaTime()
        defer { DndScrollTiming.note(name, CACurrentMediaTime() - start) }
        return try body()
    }
}

final class DndScrollTiming {
    static let enabled = ProcessInfo.processInfo.environment["MONOPLAN_TIMING"] != nil
    /// Named work in the run loop turn under way: (calls, ms).
    private static var turn: [String: (Int, Double)] = [:]

    static func note(_ name: String, _ seconds: CFTimeInterval) {
        let had = turn[name] ?? (0, 0)
        turn[name] = (had.0 + 1, had.1 + seconds * 1000)
    }

    /// Named work over the burst's passes: (calls, ms, most in a pass).
    private var named: [String: (Int, Double, Double)] = [:]
    /// How far back from a burst's first tick the lead-in reaches: the
    /// turns that held the key press and what it set off, before the
    /// scroll began to move.
    private static let lead: CFTimeInterval = 0.5
    /// Every recent turn that had no tick in it: when it ended, how
    /// long it ran, its named work.
    private var recent: [(CFTimeInterval, Double, [String: (Int, Double)])] = []
    private var leadPasses: [Double] = []
    private var leadNamed: [String: (Int, Double)] = [:]
    private static let quiet: TimeInterval = 0.4
    private static let frame = 1000.0 / 60

    private var ticks = 0
    private var began: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var renders: [Double] = []
    private var configure = 0.0
    private var mounts = 0
    private var gaps: [Double] = []
    private var passes: [Double] = []
    private var passBegan: CFTimeInterval?
    private var passTicked = false
    private var observer: CFRunLoopObserver?
    private var flush: DispatchWorkItem?

    init() {
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        // Last in the turn, after AppKit's display pass and the layer
        // commit, which are observers of the same moment.
        observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, CFIndex.max) { [weak self] _, activity in
            guard let self else { return }
            let now = CACurrentMediaTime()
            if activity == .afterWaiting {
                self.passBegan = now
                self.passTicked = false
                Self.turn = [:]
            } else if let start = self.passBegan {
                if self.passTicked {
                    self.passes.append((now - start) * 1000)
                    for (name, work) in Self.turn {
                        let had = self.named[name] ?? (0, 0, 0)
                        self.named[name] = (had.0 + work.0, had.1 + work.1, max(had.2, work.1))
                    }
                } else {
                    self.recent.append((now, (now - start) * 1000, Self.turn))
                    self.recent.removeAll { $0.0 < now - Self.lead }
                }
                self.passBegan = nil
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    deinit {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    /// One move of the scroll position: its render took `render`
    /// seconds, `configure` of them in the host's row content, and
    /// mounted `mounts` rows that were not on screen.
    func tick(render: CFTimeInterval, configure: CFTimeInterval, mounts: Int) {
        let now = CACurrentMediaTime()
        if ticks == 0 {
            began = now
            for (ended, ms, work) in recent where ended >= now - Self.lead {
                leadPasses.append(ms)
                for (name, w) in work {
                    let had = leadNamed[name] ?? (0, 0)
                    leadNamed[name] = (had.0 + w.0, had.1 + w.1)
                }
            }
            recent = []
        } else {
            gaps.append((now - last) * 1000)
        }
        last = now
        ticks += 1
        renders.append(render * 1000)
        self.configure += configure * 1000
        self.mounts += mounts
        passTicked = true

        flush?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.report() }
        flush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.quiet, execute: work)
    }

    private func report() {
        guard ticks > 0 else { return }
        let f = { (v: Double) in String(format: "%.1f", v) }
        let sum = { (a: [Double]) in a.reduce(0, +) }
        let avg = { (a: [Double]) in a.isEmpty ? 0 : a.reduce(0, +) / Double(a.count) }
        let over = { (a: [Double]) in a.filter { $0 > Self.frame }.count }
        let renderSum = sum(renders)
        var line = "scroll: \(ticks) ticks in \(f((last - began) * 1000)) ms"
        line += " | render avg \(f(avg(renders))) max \(f(renders.max() ?? 0)) ms"
        line += ", \(renderSum > 0 ? Int(configure / renderSum * 100) : 0)% in configure"
        line += " | rows mounted \(mounts) (\(f(Double(mounts) / Double(ticks))) a tick)"
        line += " | pass avg \(f(avg(passes))) max \(f(passes.max() ?? 0)) ms"
        line += ", \(over(passes)) of \(passes.count) over \(f(Self.frame)) ms"
        line += " | tick gap max \(f(gaps.max() ?? 0)) ms, \(over(gaps)) over \(f(Self.frame)) ms\n"
        line += "  lead-in (\(Int(Self.lead * 1000)) ms before the first tick): busy \(f(sum(leadPasses))) ms"
        line += ", longest turn \(f(leadPasses.max() ?? 0)) ms\n"
        for (name, work) in leadNamed.sorted(by: { $0.value.1 > $1.value.1 }) {
            line += "    \(name): \(f(work.1)) ms in \(work.0) calls\n"
        }
        if let worst = passes.max(), let at = passes.firstIndex(of: worst) {
            line += "  worst pass: \(at + 1) of \(passes.count); passes total \(f(sum(passes))) ms, of which:\n"
        }
        for (name, work) in named.sorted(by: { $0.value.1 > $1.value.1 }) {
            line += "  \(name): \(f(work.1)) ms in \(work.0) calls, most in one pass \(f(work.2)) ms\n"
        }
        FileHandle.standardError.write(Data(line.utf8))

        ticks = 0
        renders = []
        configure = 0
        mounts = 0
        gaps = []
        passes = []
        named = [:]
        leadPasses = []
        leadNamed = [:]
    }
}
#endif
