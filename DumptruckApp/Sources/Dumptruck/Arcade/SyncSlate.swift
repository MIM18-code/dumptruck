import SwiftUI
import AppKit

// MARK: - Rules

/// Sync Slate: a playhead sweeps a take's audio track; clap when it crosses
/// the clap spike. The error is measured in real time and shown in frames at
/// 24 fps. Twenty takes make a reel; three takes out of sync end the day.
enum SyncSlateRules {
    static let takesPerReel = 20
    static let strikesAllowed = 3
    static let fps: Double = 24

    /// Windows in seconds. One frame at 24 fps is 41.7 ms.
    static let inSyncWindow: Double = 0.035
    static let closeWindow: Double = 0.075
    static let looseWindow: Double = 0.120

    enum Grade: Equatable {
        case inSync, close, loose, outOfSync, noClap

        var isStrike: Bool { self == .outOfSync || self == .noClap }

        var word: String {
            switch self {
            case .inSync: return "In sync"
            case .close: return "Close"
            case .loose: return "Loose"
            case .outOfSync: return "Out of sync"
            case .noClap: return "No clap"
            }
        }
    }

    static func grade(error: Double) -> Grade {
        let e = abs(error)
        if e <= inSyncWindow { return .inSync }
        if e <= closeWindow { return .close }
        if e <= looseWindow { return .loose }
        return .outOfSync
    }

    /// Signed frames, rounded: positive is a late clap.
    static func frames(error: Double) -> Int { Int((error * fps).rounded()) }

    static func basePoints(_ g: Grade) -> Int {
        switch g {
        case .inSync: return 100
        case .close: return 60
        case .loose: return 25
        case .outOfSync, .noClap: return 0
        }
    }

    /// A streak of In sync and Close takes adds 10 a take, up to +100.
    static func points(_ g: Grade, streak: Int) -> Int {
        guard g == .inSync || g == .close else { return basePoints(g) }
        return basePoints(g) + 10 * min(streak, 10)
    }

    /// Seconds for the playhead to cross the whole track. Measured against
    /// the track, not in points, so the window size never changes the game.
    static func sweepSeconds(take: Int) -> Double {
        max(1.05, 2.4 - 0.075 * Double(take))
    }

    /// From take 6 the waveform carries smaller decoy spikes; from take 10
    /// the clap mark fades out as the playhead closes in.
    static func decoyCount(take: Int) -> Int { take < 5 ? 0 : (take < 12 ? 1 : 2) }
    static func fadesMark(take: Int) -> Bool { take >= 9 }

    /// Where the mark sits, as a fraction of the track. Never so early that
    /// a player has under a third of a second to see it coming.
    static let markRange: ClosedRange<Double> = 0.34...0.86
    static let decoyGap: Double = 0.10
}

/// One run of Sync Slate, as plain values so the checks can play it.
struct SyncSlateRun {
    enum Event: Equatable {
        case graded(SyncSlateRules.Grade, frames: Int, points: Int)
        case nextTake
        case reelDone
        case outOfStrikes
    }

    private(set) var take = 0                 // 0-based, the take now rolling
    private(set) var strikes = 0
    private(set) var score = 0
    private(set) var streak = 0
    private(set) var grades: [SyncSlateRules.Grade] = []
    private(set) var mark: Double = 0.6
    private(set) var decoys: [Double] = []
    private(set) var clock: Double = 0         // seconds into this take
    private(set) var clappedAt: Double? = nil  // playhead fraction at the clap
    private(set) var lastGrade: SyncSlateRules.Grade? = nil
    private(set) var lastFrames = 0
    private(set) var lastPoints = 0
    /// Seconds left on the result beat after a take is graded.
    private(set) var beat: Double = 0
    private(set) var finished = false

    static let beatSeconds: Double = 0.85
    /// A short lead-in before the playhead moves, so a take never starts
    /// under the player's thumb.
    static let leadIn: Double = 0.35

    var sweep: Double { SyncSlateRules.sweepSeconds(take: take) }
    var playhead: Double { max(0, min(1.06, (clock - Self.leadIn) / sweep)) }
    var resolved: Bool { lastGrade != nil && beat > 0 }

    init<R: RandomNumberGenerator>(using rng: inout R) {
        rollTake(using: &rng)
    }

    private mutating func rollTake<R: RandomNumberGenerator>(using rng: inout R) {
        clock = 0
        clappedAt = nil
        lastGrade = nil
        beat = 0
        mark = Double.random(in: SyncSlateRules.markRange, using: &rng)
        decoys = []
        var tries = 0
        while decoys.count < SyncSlateRules.decoyCount(take: take), tries < 40 {
            tries += 1
            let d = Double.random(in: 0.12...0.94, using: &rng)
            if abs(d - mark) < SyncSlateRules.decoyGap { continue }
            if decoys.contains(where: { abs($0 - d) < SyncSlateRules.decoyGap }) { continue }
            decoys.append(d)
        }
    }

    /// The player clapped. Ignored during the lead-in beat of a graded take.
    mutating func clap() -> Event? {
        guard !finished, lastGrade == nil, clock >= Self.leadIn else { return nil }
        let error = (playhead - mark) * sweep
        clappedAt = playhead
        return resolve(SyncSlateRules.grade(error: error), error: error)
    }

    private mutating func resolve(_ g: SyncSlateRules.Grade, error: Double) -> Event {
        if g.isStrike {
            strikes += 1
            streak = 0
        } else if g == .inSync || g == .close {
            streak += 1
        } else {
            streak = 0
        }
        let pts = SyncSlateRules.points(g, streak: max(0, streak - 1))
        score += pts
        grades.append(g)
        lastGrade = g
        lastFrames = g == .noClap ? 0 : SyncSlateRules.frames(error: error)
        lastPoints = pts
        beat = Self.beatSeconds
        return .graded(g, frames: lastFrames, points: pts)
    }

    /// Advances the clock. Returns what happened this step.
    mutating func advance<R: RandomNumberGenerator>(_ dt: Double, using rng: inout R) -> [Event] {
        guard !finished else { return [] }
        var events: [Event] = []
        if lastGrade == nil {
            clock += dt
            // The playhead ran past the end of the track with no clap, or
            // so far past the mark that no clap could still count.
            if playhead >= 1.0 || (playhead - mark) * sweep > SyncSlateRules.looseWindow + 0.25 {
                events.append(resolve(.noClap, error: 0))
            }
            return events
        }
        beat -= dt
        guard beat <= 0 else { return events }
        if strikes >= SyncSlateRules.strikesAllowed {
            finished = true
            events.append(.outOfStrikes)
        } else if take + 1 >= SyncSlateRules.takesPerReel {
            finished = true
            take += 1
            events.append(.reelDone)
        } else {
            take += 1
            rollTake(using: &rng)
            events.append(.nextTake)
        }
        return events
    }
}

// MARK: - View

struct SyncSlateView: View {
    let paused: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: ArcadeRunPhase = .ready
    @State private var run = SyncSlateRun(using: &SyncSlateView.rng)
    @State private var ticker = ArcadeTicker()
    @State private var bestAtStart = 0
    @State private var newBest = false
    @State private var endedAt: Date? = nil
    @State private var flash: Double = 0
    @FocusState private var focused: Bool

    private static var rng = SystemRandomNumberGenerator()

    var body: some View {
        VStack(spacing: 0) {
            hud
            ZStack {
                Canvas { ctx, size in draw(ctx, size: size) }
                    .accessibilityHidden(true)
                if phase == .ready {
                    ArcadeStartPanel(
                        title: "Sync Slate",
                        goal: "Clap the slate when the playhead hits the mark. Twenty takes make a reel. Three misses end the day.",
                        controls: [ArcadeKeyHint(keys: ["Space"], text: "clap (or click)")],
                        start: begin)
                    .disabled(paused)
                } else if phase == .over {
                    ArcadeResultPanel(
                        title: run.take >= SyncSlateRules.takesPerReel ? "That's a wrap" : "Out of sync",
                        score: "\(run.score)",
                        detail: summary,
                        newBest: newBest,
                        previousBest: ArcadeGame.syncSlate.bestText(bestAtStart),
                        restart: begin)
                    .disabled(paused)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { clap() }
        }
        .background(ArcadeInk.ground)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.space, .return], phases: .down) { _ in
            guard !paused else { return .handled }
            if phase == .playing { clap() } else { spaceStart() }
            return .handled
        }
        .onKeyPress(keys: [.space, .return], phases: [.repeat, .up]) { _ in .handled }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat, .up]) { _ in .handled }
        .onAppear {
            bestAtStart = ArcadeRecords.best(.syncSlate)
            if !paused, phase == .playing { startLoop() }
            DispatchQueue.main.async { if !paused { focused = true } }
        }
        .onDisappear { ticker.stop() }
        .onChange(of: paused) { _, p in
            if p {
                ticker.stop()
                ArcadeSounds.stopAll()
            } else {
                if phase == .playing { startLoop() }
                DispatchQueue.main.async { focused = true }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sync Slate")
    }

    // MARK: HUD

    private var hud: some View {
        ArcadeHUDBar {
            ArcadeStat(label: "Score", value: "\(run.score)", tint: Semantics.successText)
            ArcadeStat(label: "Take", value: "\(min(run.take + 1, SyncSlateRules.takesPerReel))/\(SyncSlateRules.takesPerReel)",
                       spoken: "\(min(run.take + 1, SyncSlateRules.takesPerReel)) of \(SyncSlateRules.takesPerReel)")
            ArcadeStat(label: "Streak", value: run.streak > 1 ? "×\(run.streak)" : "–",
                       tint: Semantics.runningText, spoken: "\(run.streak)")
            strikesView
        } trailing: {
            ArcadeStat(label: "Best", value: ArcadeGame.syncSlate.bestText(bestAtStart).map { _ in "\(bestAtStart)" } ?? "–",
                       tint: .secondary)
        }
    }

    private var strikesView: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("MISSES")
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .tracking(0.6)
                .foregroundStyle(.secondary)
            Canvas { ctx, size in
                for i in 0..<SyncSlateRules.strikesAllowed {
                    let r = CGRect(x: CGFloat(i) * 16, y: (size.height - 12) / 2, width: 12, height: 12)
                    if i < run.strikes {
                        var x = Path()
                        x.move(to: CGPoint(x: r.minX + 1, y: r.minY + 1)); x.addLine(to: CGPoint(x: r.maxX - 1, y: r.maxY - 1))
                        x.move(to: CGPoint(x: r.minX + 1, y: r.maxY - 1)); x.addLine(to: CGPoint(x: r.maxX - 1, y: r.minY + 1))
                        ctx.stroke(x, with: .color(ArcadeInk.hazard), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                    } else {
                        ctx.stroke(Path(ellipseIn: r.insetBy(dx: 2, dy: 2)), with: .color(Color.secondary.opacity(0.5)), lineWidth: 1.2)
                    }
                }
            }
            .frame(width: CGFloat(SyncSlateRules.strikesAllowed) * 16, height: 15)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Misses")
        .accessibilityValue("\(run.strikes) of \(SyncSlateRules.strikesAllowed)")
    }

    private var summary: String {
        let synced = run.grades.filter { $0 == .inSync }.count
        return "\(run.grades.count) \(run.grades.count == 1 ? "take" : "takes"), \(synced) in sync"
    }

    // MARK: Drawing

    private func draw(_ ctx: GraphicsContext, size: CGSize) {
        let w = size.width, h = size.height
        // Ground: an edit bay desk, warm paper with a faint grid.
        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(ArcadeInk.ground))
        var grid = Path()
        var gx: CGFloat = 0
        while gx < w { grid.move(to: CGPoint(x: gx, y: 0)); grid.addLine(to: CGPoint(x: gx, y: h)); gx += 24 }
        ctx.stroke(grid, with: .color(ArcadeInk.mark.opacity(0.06)), lineWidth: 1)

        let pad: CGFloat = 22
        let trackX = pad, trackW = w - pad * 2
        // The open clapstick swings up above the board, so the slate sits
        // low enough for it to stay inside the field.
        let slateW = min(132, w * 0.3), slateH = min(96, h * 0.25)
        let openDegrees = 24.0
        let rise = ArcadeArt.slateRise(width: slateW, height: slateH, openDegrees: openDegrees)
        let slateRect = CGRect(x: pad, y: 10 + rise, width: slateW, height: slateH)
        let open: CGFloat = run.clappedAt == nil && run.lastGrade == nil ? 1 : 0
        ArcadeArt.slate(ctx, in: slateRect, open: open, take: run.take + 1, openDegrees: openDegrees)

        // Result callout beside the slate.
        if let g = run.lastGrade, phase == .playing {
            let t = 1 - max(0, run.beat) / SyncSlateRun.beatSeconds
            let alpha = t < 0.8 ? 1 : (1 - (t - 0.8) / 0.2)
            let color: Color = g.isStrike ? Semantics.dangerText : (g == .loose ? Semantics.warningText : Semantics.successText)
            let x = slateRect.maxX + 22
            ctx.draw(Text(g.word.uppercased())
                        .font(.system(size: 22, weight: .heavy, design: .rounded))
                        .foregroundColor(color.opacity(alpha)),
                     at: CGPoint(x: x, y: slateRect.midY - 12), anchor: .leading)
            let detail: String
            if g == .noClap {
                detail = "The take ran out"
            } else {
                let f = run.lastFrames
                let frames = f == 0 ? "on the frame" : "\(abs(f)) \(abs(f) == 1 ? "frame" : "frames") \(f > 0 ? "late" : "early")"
                detail = run.lastPoints > 0 ? "\(frames), +\(run.lastPoints)" : frames
            }
            ctx.draw(Text(detail).font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundColor(Color.secondary.opacity(alpha)),
                     at: CGPoint(x: x, y: slateRect.midY + 14), anchor: .leading)
        } else if phase == .playing {
            ctx.draw(Text(timecode).font(.system(size: 20, weight: .semibold, design: .monospaced))
                        .foregroundColor(.primary.opacity(0.75)),
                     at: CGPoint(x: slateRect.maxX + 22, y: slateRect.midY), anchor: .leading)
        }

        // Tracks.
        let picY = slateRect.maxY + 28
        let picH: CGFloat = 34
        let audY = picY + picH + 10
        let audH = max(60, min(110, h - audY - 54))
        drawPictureTrack(ctx, CGRect(x: trackX, y: picY, width: trackW, height: picH))
        drawAudioTrack(ctx, CGRect(x: trackX, y: audY, width: trackW, height: audH))

        // Playhead across both tracks.
        if phase == .playing {
            let px = trackX + CGFloat(min(1, run.playhead)) * trackW
            var line = Path()
            line.move(to: CGPoint(x: px, y: picY - 10)); line.addLine(to: CGPoint(x: px, y: audY + audH + 4))
            ctx.stroke(line, with: .color(ArcadeInk.hazard), lineWidth: 2)
            var cap = Path()
            cap.move(to: CGPoint(x: px - 7, y: picY - 18)); cap.addLine(to: CGPoint(x: px + 7, y: picY - 18))
            cap.addLine(to: CGPoint(x: px + 7, y: picY - 12)); cap.addLine(to: CGPoint(x: px, y: picY - 6))
            cap.addLine(to: CGPoint(x: px - 7, y: picY - 12)); cap.closeSubpath()
            ctx.inked(cap, ArcadeInk.hazard, line: 1.2)
            if let at = run.clappedAt {
                // Where the clap landed, held through the result beat.
                let cx = trackX + CGFloat(min(1, at)) * trackW
                var tick = Path()
                tick.move(to: CGPoint(x: cx, y: audY - 2)); tick.addLine(to: CGPoint(x: cx, y: audY + audH + 2))
                ctx.stroke(tick, with: .color(ArcadeInk.ink.opacity(0.8)), style: StrokeStyle(lineWidth: 2, dash: [3, 2]))
            }
        }

        // Reel strip: one cell per take, with a shape per grade.
        let stripY = h - 26
        let cell = min(18, (trackW - CGFloat(SyncSlateRules.takesPerReel - 1) * 4) / CGFloat(SyncSlateRules.takesPerReel))
        let stripW = cell * CGFloat(SyncSlateRules.takesPerReel) + 4 * CGFloat(SyncSlateRules.takesPerReel - 1)
        var x = (w - stripW) / 2
        for i in 0..<SyncSlateRules.takesPerReel {
            let r = CGRect(x: x, y: stripY - cell / 2, width: cell, height: cell)
            if i < run.grades.count {
                gradeGlyph(ctx, run.grades[i], in: r)
            } else {
                ctx.stroke(Path(roundedRect: r.insetBy(dx: 1, dy: 1), cornerRadius: 3),
                           with: .color(ArcadeInk.mark.opacity(i == run.take && phase == .playing ? 0.8 : 0.3)),
                           lineWidth: i == run.take && phase == .playing ? 1.6 : 1)
            }
            x += cell + 4
        }

        if flash > 0, !reduceMotion {
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(ArcadeInk.cream.opacity(flash * 0.25)))
        }
    }

    private func gradeGlyph(_ ctx: GraphicsContext, _ g: SyncSlateRules.Grade, in r: CGRect) {
        let box = Path(roundedRect: r, cornerRadius: 3)
        switch g {
        case .inSync:
            ctx.fill(box, with: .color(ArcadeInk.proxy))
            var check = Path()
            check.move(to: CGPoint(x: r.minX + r.width * 0.25, y: r.midY))
            check.addLine(to: CGPoint(x: r.minX + r.width * 0.44, y: r.maxY - r.height * 0.26))
            check.addLine(to: CGPoint(x: r.maxX - r.width * 0.22, y: r.minY + r.height * 0.26))
            ctx.stroke(check, with: .color(ArcadeInk.cream), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
        case .close:
            ctx.fill(box, with: .color(ArcadeInk.proxy.opacity(0.55)))
            ctx.fill(Path(ellipseIn: r.insetBy(dx: r.width * 0.3, dy: r.height * 0.3)), with: .color(ArcadeInk.cream))
        case .loose:
            ctx.stroke(box, with: .color(ArcadeInk.mark.opacity(0.8)), lineWidth: 1.4)
            ctx.fill(Path(CGRect(x: r.minX + r.width * 0.25, y: r.midY - 1, width: r.width * 0.5, height: 2)),
                     with: .color(ArcadeInk.mark))
        case .outOfSync, .noClap:
            ctx.fill(box, with: .color(ArcadeInk.hazard.opacity(0.9)))
            var x = Path()
            let i = r.insetBy(dx: r.width * 0.28, dy: r.height * 0.28)
            x.move(to: CGPoint(x: i.minX, y: i.minY)); x.addLine(to: CGPoint(x: i.maxX, y: i.maxY))
            x.move(to: CGPoint(x: i.minX, y: i.maxY)); x.addLine(to: CGPoint(x: i.maxX, y: i.minY))
            ctx.stroke(x, with: .color(ArcadeInk.cream), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
        }
    }

    private func drawPictureTrack(_ ctx: GraphicsContext, _ r: CGRect) {
        ctx.fill(Path(roundedRect: r, cornerRadius: 5), with: .color(ArcadeInk.ink.opacity(0.88)))
        // Shows only on the dark ground, where the film base would vanish.
        ctx.stroke(Path(roundedRect: r, cornerRadius: 5), with: .color(ArcadeInk.mark.opacity(0.3)), lineWidth: 1)
        let frames = max(8, Int(r.width / 30))
        let fw = r.width / CGFloat(frames)
        let markFrame = Int(run.mark * Double(frames))
        for i in 0..<frames {
            let fr = CGRect(x: r.minX + CGFloat(i) * fw + 2, y: r.minY + 7, width: fw - 4, height: r.height - 14)
            let isClap = i == markFrame && markVisible > 0
            ctx.fill(Path(roundedRect: fr, cornerRadius: 2),
                     with: .color(isClap ? ArcadeInk.amber.opacity(markVisible) : ArcadeInk.video.opacity(0.32 + 0.12 * Double(arcadeNoise(i, run.take)))))
            if isClap {
                ArcadeArt.slate(ctx, in: fr.insetBy(dx: fr.width * 0.18, dy: 2), open: 0)
            }
        }
        for y in [r.minY + 2.5, r.maxY - 4.5] {
            var x = r.minX + 4
            while x < r.maxX - 4 {
                ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: 3.5, height: 2), cornerRadius: 0.5),
                         with: .color(ArcadeInk.cream.opacity(0.55)))
                x += 7
            }
        }
    }

    /// 1 while the mark is shown; fades to 0 near the playhead on late takes.
    private var markVisible: Double {
        guard SyncSlateRules.fadesMark(take: run.take), run.lastGrade == nil, phase == .playing else { return 1 }
        let gap = run.mark - run.playhead
        return max(0, min(1, (gap - 0.06) / 0.16))
    }

    private func drawAudioTrack(_ ctx: GraphicsContext, _ r: CGRect) {
        ctx.fill(Path(roundedRect: r, cornerRadius: 6), with: .color(ArcadeInk.groundDeep))
        ctx.stroke(Path(roundedRect: r, cornerRadius: 6), with: .color(ArcadeInk.mark.opacity(0.35)), lineWidth: 1)
        let mid = r.midY
        var centre = Path()
        centre.move(to: CGPoint(x: r.minX + 4, y: mid)); centre.addLine(to: CGPoint(x: r.maxX - 4, y: mid))
        ctx.stroke(centre, with: .color(ArcadeInk.mark.opacity(0.25)), lineWidth: 1)

        let bars = Int(r.width / 4)
        let markX = r.minX + CGFloat(run.mark) * r.width
        var wave = Path()
        for i in 0..<bars {
            let x = r.minX + CGFloat(i) * 4 + 2
            // Room tone: low noise, the same each time for this take.
            var amp = 0.06 + 0.10 * arcadeNoise(i, 11 + run.take)
            for d in run.decoys {
                let dx = abs(Double(x - r.minX) / Double(r.width) - d)
                amp += 0.42 * max(0, 1 - dx * 40)
            }
            let half = CGFloat(amp) * r.height / 2
            wave.move(to: CGPoint(x: x, y: mid - half)); wave.addLine(to: CGPoint(x: x, y: mid + half))
        }
        ctx.stroke(wave, with: .color(ArcadeInk.audio.opacity(0.7)), style: StrokeStyle(lineWidth: 2, lineCap: .round))

        // The clap: a tall amber spike with a marker on the track edge.
        let v = markVisible
        if v > 0 {
            var spike = Path()
            for k in -3...3 {
                let x = markX + CGFloat(k) * 4
                let amp = (k == 0 ? 0.92 : 0.92 * pow(0.55, Double(abs(k)))) * Double(r.height) / 2
                spike.move(to: CGPoint(x: x, y: mid - CGFloat(amp))); spike.addLine(to: CGPoint(x: x, y: mid + CGFloat(amp)))
            }
            ctx.stroke(spike, with: .color(ArcadeInk.amber.opacity(v)), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
            var flag = Path()
            flag.move(to: CGPoint(x: markX, y: r.maxY + 2))
            flag.addLine(to: CGPoint(x: markX - 6, y: r.maxY + 11))
            flag.addLine(to: CGPoint(x: markX + 6, y: r.maxY + 11))
            flag.closeSubpath()
            ctx.inked(flag, ArcadeInk.amber.opacity(v), line: 1.1, ink: ArcadeInk.ink.opacity(v))
        }
    }

    private var timecode: String {
        let total = Double(run.take) * 7 + max(0, run.clock - SyncSlateRun.leadIn)
        let frames = Int(total * SyncSlateRules.fps)
        return String(format: "01:%02d:%02d:%02d", (frames / 1440) % 60, (frames / 24) % 60, frames % 24)
    }

    // MARK: Loop

    private func begin() {
        guard !paused, phase != .playing else { return }
        run = SyncSlateRun(using: &Self.rng)
        bestAtStart = ArcadeRecords.best(.syncSlate)
        newBest = false
        endedAt = nil
        phase = .playing
        focused = true
        startLoop()
    }

    private func spaceStart() {
        // A clap still being mashed as the day ended must not wipe the
        // result before it can be read.
        if let e = endedAt, Date().timeIntervalSince(e) < 0.7 { return }
        begin()
    }

    private func startLoop() {
        guard !paused else { return }
        ticker.run(hz: 60) { dt in step(dt) }
    }

    private func clap() {
        guard !paused, phase == .playing else { return }
        guard let event = run.clap() else { return }
        handle(event)
    }

    private func step(_ dt: Double) {
        if flash > 0 { flash = max(0, flash - dt * 4) }
        guard phase == .playing else {
            ticker.stop()
            return
        }
        for event in run.advance(dt, using: &Self.rng) { handle(event) }
    }

    private func handle(_ event: SyncSlateRun.Event) {
        switch event {
        case let .graded(g, _, _):
            switch g {
            case .inSync:
                ArcadeSounds.match.play(volume: 0.35)
                Haptics.alignment()
                if !reduceMotion { flash = 1 }
            case .close:
                ArcadeSounds.flip.play(volume: 0.35)
            case .loose:
                ArcadeSounds.flip.play(volume: 0.22)
            case .outOfSync, .noClap:
                ArcadeSounds.bad.play(volume: 0.35)
                Haptics.level()
            }
            if ArcadeRecords.commit(run.score, for: .syncSlate) { newBest = run.score > bestAtStart }
            arcadeAnnounce(g.word + (g == .noClap ? "" : ", \(abs(run.lastFrames)) \(abs(run.lastFrames) == 1 ? "frame" : "frames")"))
        case .nextTake:
            break
        case .reelDone, .outOfStrikes:
            phase = .over
            endedAt = Date()
            ticker.stop()
            newBest = run.score > bestAtStart && run.score > 0
            if event == .reelDone { ArcadeSounds.catchGood.play(volume: 0.45) } else { ArcadeSounds.gameOver.play() }
            arcadeAnnounce((event == .reelDone ? "That's a wrap. " : "Out of sync. ")
                           + "\(run.score) points." + (newBest ? " New best." : ""))
        }
    }
}
