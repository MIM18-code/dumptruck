import SwiftUI
import AppKit

// MARK: - Rules

/// Patch Bay: a grid of cable tiles. Each tile has ports on some of its four
/// sides; turning a tile turns its ports. Link the card reader to every drive
/// with no loose ends. Boards are built as a random tree and then scrambled,
/// so every board has a solution.
struct PatchBoard: Equatable {
    /// Port bits: north, east, south, west.
    static let north: UInt8 = 1, east: UInt8 = 2, south: UInt8 = 4, west: UInt8 = 8
    static let directions: [(bit: UInt8, dr: Int, dc: Int, opposite: UInt8)] = [
        (1, -1, 0, 4), (2, 0, 1, 8), (4, 1, 0, 1), (8, 0, -1, 2)
    ]

    let size: Int
    private(set) var tiles: [UInt8]
    let source: Int

    /// Clockwise quarter turn of a port mask.
    static func turned(_ m: UInt8, clockwise: Bool = true) -> UInt8 {
        clockwise ? ((m << 1) | (m >> 3)) & 0xF : ((m >> 1) | (m << 3)) & 0xF
    }

    static func portCount(_ m: UInt8) -> Int { m.nonzeroBitCount }

    init(size: Int, tiles: [UInt8], source: Int) {
        self.size = size
        self.tiles = tiles
        self.source = source
    }

    /// A random solvable board, already scrambled. Tiles get at most three
    /// ports where the grid allows, so a turn nearly always changes something.
    static func generate<R: RandomNumberGenerator>(size n: Int, using rng: inout R) -> PatchBoard {
        var board = tree(size: n, using: &rng)
        // Scramble with 0-3 quarter turns a tile, and never hand out a board
        // that is already solved.
        repeat {
            for i in 0..<board.tiles.count {
                let turns = Int.random(in: 0...3, using: &rng)
                for _ in 0..<turns { board.tiles[i] = turned(board.tiles[i]) }
            }
        } while board.isSolved
        return board
    }

    /// The solved board: a random spanning tree grown from the card reader,
    /// with at least two drives so a board is never a single cable run.
    static func tree<R: RandomNumberGenerator>(size n: Int, using rng: inout R) -> PatchBoard {
        var board = grow(size: n, using: &rng)
        while board.drives.count < 2 { board = grow(size: n, using: &rng) }
        return board
    }

    private static func grow<R: RandomNumberGenerator>(size n: Int, using rng: inout R) -> PatchBoard {
        let count = n * n
        let source = (n / 2) * n + (n - 1) / 2
        var tiles = [UInt8](repeating: 0, count: count)
        var inTree = [Bool](repeating: false, count: count)
        inTree[source] = true
        var frontier: [(from: Int, to: Int, bit: UInt8, back: UInt8)] = []
        func addEdges(_ i: Int) {
            let r = i / n, c = i % n
            for d in directions {
                let rr = r + d.dr, cc = c + d.dc
                guard rr >= 0, cc >= 0, rr < n, cc < n else { continue }
                frontier.append((i, rr * n + cc, d.bit, d.opposite))
            }
        }
        addEdges(source)
        while !frontier.isEmpty {
            let k = Int.random(in: 0..<frontier.count, using: &rng)
            let e = frontier.remove(at: k)
            guard !inTree[e.to], portCount(tiles[e.from]) < 3 else { continue }
            tiles[e.from] |= e.bit
            tiles[e.to] |= e.back
            inTree[e.to] = true
            addEdges(e.to)
        }
        // A tile can lose every frontier edge to the three-port cap. Hang it
        // on a neighbour already in the tree: first one with room, and as a
        // last resort any neighbour, so every tile is always reachable.
        for cap in [3, 4] {
            var changed = true
            while changed {
                changed = false
                for i in 0..<count where !inTree[i] {
                    let r = i / n, c = i % n
                    for d in directions {
                        let rr = r + d.dr, cc = c + d.dc
                        guard rr >= 0, cc >= 0, rr < n, cc < n else { continue }
                        let j = rr * n + cc
                        if inTree[j], portCount(tiles[j]) < cap {
                            tiles[j] |= d.opposite
                            tiles[i] |= d.bit
                            inTree[i] = true
                            changed = true
                            break
                        }
                    }
                }
            }
        }
        return PatchBoard(size: n, tiles: tiles, source: source)
    }

    mutating func turn(_ i: Int, clockwise: Bool = true) {
        tiles[i] = Self.turned(tiles[i], clockwise: clockwise)
    }

    func neighbour(_ i: Int, _ d: (bit: UInt8, dr: Int, dc: Int, opposite: UInt8)) -> Int? {
        let r = i / size + d.dr, c = i % size + d.dc
        guard r >= 0, c >= 0, r < size, c < size else { return nil }
        return r * size + c
    }

    /// Tiles the card reader reaches through matched ports.
    var linked: Set<Int> {
        var seen: Set<Int> = [source]
        var stack = [source]
        while let i = stack.popLast() {
            for d in Self.directions where tiles[i] & d.bit != 0 {
                guard let j = neighbour(i, d), tiles[j] & d.opposite != 0, !seen.contains(j) else { continue }
                seen.insert(j)
                stack.append(j)
            }
        }
        return seen
    }

    /// Ports that point off the board or at a tile with no port facing back.
    func looseEnds(_ i: Int) -> UInt8 {
        var loose: UInt8 = 0
        for d in Self.directions where tiles[i] & d.bit != 0 {
            guard let j = neighbour(i, d), tiles[j] & d.opposite != 0 else { loose |= d.bit; continue }
        }
        return loose
    }

    /// Single-port tiles other than the card reader are drives.
    func isDrive(_ i: Int) -> Bool { i != source && Self.portCount(tiles[i]) == 1 }

    var drives: [Int] { (0..<tiles.count).filter(isDrive) }

    var isSolved: Bool {
        linked.count == tiles.count && (0..<tiles.count).allSatisfy { looseEnds($0) == 0 }
    }
}

enum PatchBayRules {
    static let startSeconds: Double = 75
    static let bonusSeconds: Double = 20
    static let maxSeconds: Double = 120

    /// Board sizes in order: two 4x4, two 5x5, then 6x6 from there on.
    static func size(forBoard index: Int) -> Int {
        switch index {
        case 0, 1: return 4
        case 2, 3: return 5
        default: return 6
        }
    }
}

// MARK: - View

struct PatchBayView: View {
    let paused: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: ArcadeRunPhase = .ready
    @State private var board = PatchBoard.generate(size: 4, using: &PatchBayView.rng)
    @State private var boardIndex = 0
    @State private var cursor = 0
    @State private var hovered: Int? = nil
    /// Quarter-turn tween per tile, in turns still to animate (signed).
    @State private var spin: [Int: Double] = [:]
    @State private var timeLeft: Double = PatchBayRules.startSeconds
    @State private var drivesLinked = 0
    @State private var boardsDone = 0
    @State private var solvedBeat: Double = 0
    @State private var ticker = ArcadeTicker()
    @State private var bestAtStart = 0
    @State private var newBest = false
    @State private var endedAt: Date? = nil
    @FocusState private var focused: Bool

    private static var rng = SystemRandomNumberGenerator()

    var body: some View {
        VStack(spacing: 0) {
            hud
            GeometryReader { geo in
                ZStack {
                    Canvas { ctx, size in draw(ctx, size: size) }
                        .accessibilityHidden(true)
                    input(geo.size)
                    if phase == .ready {
                        ArcadeStartPanel(
                            title: "Patch Bay",
                            goal: "Turn the cable tiles so the card reader in the middle feeds every drive, with no loose ends. Each routed board adds 20 seconds.",
                            controls: [ArcadeKeyHint(keys: ["Click"], text: "turn a tile (Option-click turns back)"),
                                       ArcadeKeyHint(keys: ["←", "→", "↑", "↓"], text: "move"),
                                       ArcadeKeyHint(keys: ["Space"], text: "turn")],
                            start: begin)
                        .disabled(paused)
                    } else if phase == .over {
                        ArcadeResultPanel(title: "Time's up", score: "\(drivesLinked)",
                                          detail: "\(drivesLinked == 1 ? "drive" : "drives") linked on \(boardsDone) \(boardsDone == 1 ? "board" : "boards")",
                                          newBest: newBest,
                                          previousBest: ArcadeGame.patchBay.bestText(bestAtStart),
                                          restart: begin)
                        .disabled(paused)
                    }
                }
            }
        }
        .background(ArcadeInk.ground)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
            guard !paused, phase == .playing else { return .handled }
            hovered = nil
            let n = board.size
            var r = cursor / n, c = cursor % n
            switch press.key {
            case .leftArrow: c = (c + n - 1) % n
            case .rightArrow: c = (c + 1) % n
            case .upArrow: r = (r + n - 1) % n
            default: r = (r + 1) % n
            }
            cursor = r * n + c
            return .handled
        }
        .onKeyPress(keys: [.space, .return], phases: .down) { press in
            guard !paused else { return .handled }
            if phase == .playing {
                turn(cursor, clockwise: !press.modifiers.contains(.shift))
            } else {
                spaceStart()
            }
            return .handled
        }
        .onAppear {
            bestAtStart = ArcadeRecords.best(.patchBay)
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
    }

    // MARK: HUD

    private var hud: some View {
        ArcadeHUDBar {
            ArcadeStat(label: "Drives", value: "\(drivesLinked)", tint: Semantics.successText,
                       spoken: "\(drivesLinked) linked")
            ArcadeStat(label: "Board", value: "\(boardIndex + 1)",
                       spoken: "\(boardIndex + 1), \(board.size) by \(board.size)")
            ArcadeStat(label: "This board", value: "\(linkedDrives)/\(board.drives.count)",
                       spoken: "\(linkedDrives) of \(board.drives.count) drives linked")
        } trailing: {
            ArcadeStat(label: "Clock", value: clockText,
                       tint: timeLeft < 15 && phase == .playing ? Semantics.dangerText : .primary,
                       spoken: "\(Int(timeLeft.rounded(.up))) seconds")
            ArcadeStat(label: "Best", value: bestAtStart > 0 ? "\(bestAtStart)" : "–", tint: .secondary)
        }
    }

    private var linkedDrives: Int {
        let lit = board.linked
        return board.drives.filter { lit.contains($0) && board.looseEnds($0) == 0 }.count
    }

    private var clockText: String {
        let s = Int(timeLeft.rounded(.up))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Layout

    private func grid(_ size: CGSize) -> (origin: CGPoint, cell: CGFloat) {
        let n = CGFloat(board.size)
        let side = min(size.width - 40, size.height - 36)
        let cell = floor(side / n)
        let total = cell * n
        return (CGPoint(x: (size.width - total) / 2, y: (size.height - total) / 2), cell)
    }

    private func tile(at p: CGPoint, size: CGSize) -> Int? {
        let g = grid(size)
        let c = Int((p.x - g.origin.x) / g.cell), r = Int((p.y - g.origin.y) / g.cell)
        guard p.x >= g.origin.x, p.y >= g.origin.y, r < board.size, c < board.size else { return nil }
        return r * board.size + c
    }

    private func input(_ size: CGSize) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { location in
                guard !paused, phase == .playing, let i = tile(at: location, size: size) else { return }
                focused = true
                cursor = i
                turn(i, clockwise: !NSEvent.modifierFlags.contains(.option))
            }
            .onContinuousHover { h in
                if case let .active(p) = h, phase == .playing { hovered = tile(at: p, size: size) } else { hovered = nil }
            }
            .accessibilityElement()
            .accessibilityLabel("Patch bay")
            .accessibilityValue(accessibilitySummary)
            .accessibilityAction(named: "Turn tile") { turn(cursor) }
            .accessibilityAction(named: "Turn tile back") { turn(cursor, clockwise: false) }
            .accessibilityAction(named: "Next tile") { cursor = (cursor + 1) % board.tiles.count }
            .accessibilityAction(named: "Previous tile") { cursor = (cursor + board.tiles.count - 1) % board.tiles.count }
    }

    private var accessibilitySummary: String {
        guard phase == .playing else { return "" }
        let n = board.size
        let lit = board.linked.contains(cursor)
        let ports = PatchBoard.directions.enumerated()
            .filter { board.tiles[cursor] & $0.element.bit != 0 }
            .map { ["north", "east", "south", "west"][$0.offset] }
            .joined(separator: ", ")
        let what = cursor == board.source ? "card reader" : (board.isDrive(cursor) ? "drive" : "cable")
        return "Row \(cursor / n + 1), column \(cursor % n + 1), \(what), ports \(ports), \(lit ? "linked" : "not linked"). "
            + "\(linkedDrives) of \(board.drives.count) drives linked."
    }

    // MARK: Drawing

    private func draw(_ ctx: GraphicsContext, size: CGSize) {
        let g = grid(size)
        let n = board.size
        let lit = board.linked
        let solvedGlow = solvedBeat > 0
        // The rack panel behind the tiles.
        let panel = CGRect(x: g.origin.x - 10, y: g.origin.y - 10,
                           width: g.cell * CGFloat(n) + 20, height: g.cell * CGFloat(n) + 20)
        ctx.inked(Path(roundedRect: panel, cornerRadius: 12), ArcadeInk.ink, line: 1.5)
        // A rim that only shows on the dark ground.
        ctx.stroke(Path(roundedRect: panel.insetBy(dx: -1.5, dy: -1.5), cornerRadius: 13.5),
                   with: .color(ArcadeInk.mark.opacity(0.3)), lineWidth: 1)
        for (x, y) in [(panel.minX + 6, panel.minY + 6), (panel.maxX - 6, panel.minY + 6),
                       (panel.minX + 6, panel.maxY - 6), (panel.maxX - 6, panel.maxY - 6)] {
            ctx.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5)), with: .color(Color.white.opacity(0.25)))
        }
        for i in 0..<board.tiles.count {
            let r = i / n, c = i % n
            let rect = CGRect(x: g.origin.x + CGFloat(c) * g.cell, y: g.origin.y + CGFloat(r) * g.cell,
                              width: g.cell, height: g.cell).insetBy(dx: 2, dy: 2)
            let isLit = lit.contains(i)
            let focus = phase == .playing && (i == cursor || i == hovered)
            ctx.fill(Path(roundedRect: rect, cornerRadius: 6),
                     with: .color(Color.white.opacity(isLit ? 0.09 : 0.04)))
            if focus {
                ctx.stroke(Path(roundedRect: rect.insetBy(dx: 1, dy: 1), cornerRadius: 6),
                           with: .color(i == cursor ? ArcadeInk.amber : ArcadeInk.cream.opacity(0.5)),
                           lineWidth: i == cursor ? 2 : 1.2)
            }
            drawTile(ctx, i, in: rect, lit: isLit, glow: solvedGlow)
        }
        if solvedGlow {
            let alpha = min(1, solvedBeat / 0.4)
            ctx.draw(Text("ROUTED").font(.system(size: 28, weight: .heavy, design: .rounded))
                        .foregroundColor(ArcadeInk.cream.opacity(alpha)),
                     at: CGPoint(x: panel.midX, y: panel.midY))
        }
    }

    private func drawTile(_ ctx: GraphicsContext, _ i: Int, in rect: CGRect, lit: Bool, glow: Bool) {
        var g = ctx
        let angle = reduceMotion ? 0 : -(spin[i] ?? 0) * 90
        g.translateBy(x: rect.midX, y: rect.midY)
        g.rotate(by: .degrees(angle))
        let half = rect.width / 2
        let mask = board.tiles[i]
        let loose = lit ? board.looseEnds(i) : 0
        let wide = max(3, rect.width * 0.14)
        // Cables: lit ones are solid amber with a bright core; dark ones are
        // hollow, so linked versus not never rests on color alone.
        for (k, d) in PatchBoard.directions.enumerated() where mask & d.bit != 0 {
            let a = Double(k) * .pi / 2 - .pi / 2
            let end = CGPoint(x: CGFloat(cos(a)) * half, y: CGFloat(sin(a)) * half)
            var cable = Path()
            cable.move(to: .zero)
            cable.addLine(to: end)
            if lit {
                g.stroke(cable, with: .color(ArcadeInk.ink), style: StrokeStyle(lineWidth: wide + 3, lineCap: .butt))
                g.stroke(cable, with: .color(ArcadeInk.amber), style: StrokeStyle(lineWidth: wide, lineCap: .butt))
                g.stroke(cable, with: .color(ArcadeInk.cream.opacity(glow ? 0.95 : 0.6)), style: StrokeStyle(lineWidth: wide * 0.3, lineCap: .butt))
                if loose & d.bit != 0 {
                    // A loose end: a frayed red tip.
                    let tip = CGRect(x: end.x * 0.82 - wide * 0.6, y: end.y * 0.82 - wide * 0.6, width: wide * 1.2, height: wide * 1.2)
                    g.fill(Path(ellipseIn: tip), with: .color(ArcadeInk.hazard))
                }
            } else {
                g.stroke(cable, with: .color(ArcadeInk.cream.opacity(0.5)), style: StrokeStyle(lineWidth: wide, lineCap: .butt))
                g.stroke(cable, with: .color(ArcadeInk.ink), style: StrokeStyle(lineWidth: wide - 3, lineCap: .butt))
            }
        }
        let hub = rect.width * (i == board.source ? 0.62 : (board.isDrive(i) ? 0.52 : 0.22))
        let hubRect = CGRect(x: -hub / 2, y: -hub / 2, width: hub, height: hub)
        g.rotate(by: .degrees(-angle))   // icons stay upright
        if i == board.source {
            // The card reader: an amber box with a card slot and a card in it.
            g.inked(Path(roundedRect: hubRect, cornerRadius: hub * 0.2), ArcadeInk.amber, line: 1.6)
            ArcadeArt.sdCard(g, at: CGPoint(x: 0, y: -hub * 0.08), size: hub * 0.62)
            g.fill(Path(roundedRect: CGRect(x: -hub * 0.34, y: hub * 0.24, width: hub * 0.68, height: hub * 0.08), cornerRadius: 2),
                   with: .color(ArcadeInk.ink))
        } else if board.isDrive(i) {
            let ok = lit && board.looseEnds(i) == 0
            g.inked(Path(roundedRect: hubRect, cornerRadius: hub * 0.22), ok ? ArcadeInk.proxy : ArcadeInk.tyre, line: 1.5)
            let led = hub * 0.26
            let ledRect = CGRect(x: hub * 0.12, y: -led / 2, width: led, height: led)
            if ok {
                g.fill(Path(ellipseIn: ledRect), with: .color(ArcadeInk.cream))
                var check = Path()
                check.move(to: CGPoint(x: -hub * 0.32, y: 0))
                check.addLine(to: CGPoint(x: -hub * 0.18, y: hub * 0.14))
                check.addLine(to: CGPoint(x: 0, y: -hub * 0.14))
                g.stroke(check, with: .color(ArcadeInk.cream), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            } else {
                g.stroke(Path(ellipseIn: ledRect), with: .color(ArcadeInk.cream.opacity(0.6)), lineWidth: 1.2)
                g.fill(Path(roundedRect: CGRect(x: -hub * 0.32, y: -hub * 0.05, width: hub * 0.3, height: hub * 0.1), cornerRadius: 1),
                       with: .color(ArcadeInk.cream.opacity(0.5)))
            }
        } else {
            g.fill(Path(ellipseIn: hubRect), with: .color(lit ? ArcadeInk.amber : ArcadeInk.tyre))
            g.stroke(Path(ellipseIn: hubRect), with: .color(ArcadeInk.ink), lineWidth: 1.4)
        }
    }

    // MARK: Play

    private func begin() {
        guard !paused, phase != .playing else { return }
        boardIndex = 0
        board = PatchBoard.generate(size: PatchBayRules.size(forBoard: 0), using: &Self.rng)
        cursor = board.source
        spin = [:]
        timeLeft = PatchBayRules.startSeconds
        drivesLinked = 0
        boardsDone = 0
        solvedBeat = 0
        newBest = false
        endedAt = nil
        bestAtStart = ArcadeRecords.best(.patchBay)
        phase = .playing
        focused = true
        startLoop()
    }

    private func spaceStart() {
        if let e = endedAt, Date().timeIntervalSince(e) < 0.7 { return }
        begin()
    }

    private func turn(_ i: Int, clockwise: Bool = true) {
        guard !paused, phase == .playing, solvedBeat == 0, board.tiles.indices.contains(i) else { return }
        board.turn(i, clockwise: clockwise)
        if !reduceMotion { spin[i, default: 0] += clockwise ? 1 : -1 }
        ArcadeSounds.flip.play(volume: 0.16)
        if board.isSolved {
            let drives = board.drives.count
            drivesLinked += drives
            boardsDone += 1
            timeLeft = min(PatchBayRules.maxSeconds, timeLeft + PatchBayRules.bonusSeconds)
            solvedBeat = 1.1
            ArcadeRecords.commit(drivesLinked, for: .patchBay)
            ArcadeSounds.match.play(volume: 0.45)
            Haptics.alignment()
            arcadeAnnounce("Board routed. \(drives) drives linked, 20 seconds added.")
        }
        startLoop()
    }

    private func startLoop() {
        guard !paused, phase == .playing else { ticker.stop(); return }
        let busy = !spin.isEmpty || solvedBeat > 0
        ticker.run(hz: busy ? 60 : 10) { dt in step(dt) }
    }

    private func step(_ dt: Double) {
        guard phase == .playing else { ticker.stop(); return }
        if !spin.isEmpty {
            for (k, v) in spin {
                let next = v > 0 ? max(0, v - dt * 8) : min(0, v + dt * 8)
                spin[k] = next == 0 ? nil : next
            }
        }
        if solvedBeat > 0 {
            solvedBeat -= dt
            if solvedBeat <= 0 {
                solvedBeat = 0
                boardIndex += 1
                board = PatchBoard.generate(size: PatchBayRules.size(forBoard: boardIndex), using: &Self.rng)
                cursor = board.source
                spin = [:]
            }
        } else {
            timeLeft -= dt
            if timeLeft <= 0 {
                timeLeft = 0
                phase = .over
                endedAt = Date()
                newBest = drivesLinked > bestAtStart && drivesLinked > 0
                ArcadeSounds.gameOver.play()
                arcadeAnnounce("Time's up. \(drivesLinked) drives linked." + (newBest ? " New best." : ""))
                ticker.stop()
                return
            }
        }
        startLoop()
    }
}
