import SwiftUI
import AppKit

// MARK: - Rules

/// One clip block: cells relative to its top-left corner.
struct PackerPiece: Equatable {
    struct Cell: Hashable { let r: Int; let c: Int }
    let cells: [Cell]
    let kind: ArcadeMedia
    let name: String

    var rows: Int { (cells.map(\.r).max() ?? 0) + 1 }
    var cols: Int { (cells.map(\.c).max() ?? 0) + 1 }
}

/// Drive Packer: fit clip blocks onto an 8 x 8 drive. A full row or column
/// offloads and frees its cells. The shift lasts 90 seconds; the run also
/// ends when none of the three blocks on hand fits anywhere.
struct PackerBoard: Equatable {
    static let size = 8
    static let shiftSeconds: Double = 90

    /// Shapes with the names VoiceOver reads.
    static let shapes: [(name: String, cells: [(Int, Int)], weight: Int)] = [
        ("single block", [(0, 0)], 2),
        ("two across", [(0, 0), (0, 1)], 3),
        ("two down", [(0, 0), (1, 0)], 3),
        ("three across", [(0, 0), (0, 1), (0, 2)], 3),
        ("three down", [(0, 0), (1, 0), (2, 0)], 3),
        ("four across", [(0, 0), (0, 1), (0, 2), (0, 3)], 2),
        ("four down", [(0, 0), (1, 0), (2, 0), (3, 0)], 2),
        ("square", [(0, 0), (0, 1), (1, 0), (1, 1)], 3),
        ("corner, open up right", [(0, 0), (1, 0), (1, 1)], 2),
        ("corner, open down right", [(0, 0), (0, 1), (1, 0)], 2),
        ("corner, open down left", [(0, 0), (0, 1), (1, 1)], 2),
        ("corner, open up left", [(0, 1), (1, 0), (1, 1)], 2),
        ("slab across", [(0, 0), (0, 1), (0, 2), (1, 0), (1, 1), (1, 2)], 1),
        ("slab down", [(0, 0), (0, 1), (1, 0), (1, 1), (2, 0), (2, 1)], 1),
        ("big corner", [(0, 0), (1, 0), (2, 0), (2, 1), (2, 2)], 1),
        ("big corner, flipped", [(0, 0), (0, 1), (0, 2), (1, 2), (2, 2)], 1)
    ]

    static func piece(_ index: Int, kind: ArcadeMedia) -> PackerPiece {
        let s = shapes[index]
        return PackerPiece(cells: s.cells.map { PackerPiece.Cell(r: $0.0, c: $0.1) }, kind: kind, name: s.name)
    }

    static func randomPiece<R: RandomNumberGenerator>(using rng: inout R) -> PackerPiece {
        let total = shapes.reduce(0) { $0 + $1.weight }
        var roll = Int.random(in: 0..<total, using: &rng)
        var index = 0
        for (i, s) in shapes.enumerated() {
            if roll < s.weight { index = i; break }
            roll -= s.weight
        }
        let kinds: [ArcadeMedia] = [.video, .audio, .still, .card]
        return piece(index, kind: kinds.randomElement(using: &rng) ?? .video)
    }

    /// Points for one placement: a point a cell, plus lines cleared at once,
    /// which pay more together than apart.
    static func points(cells: Int, lines: Int) -> Int {
        cells + 12 * lines * (lines + 1)
    }

    /// Row-major cells; nil is free space.
    private(set) var cells: [ArcadeMedia?] = Array(repeating: nil, count: PackerBoard.size * PackerBoard.size)

    subscript(r: Int, c: Int) -> ArcadeMedia? { cells[r * Self.size + c] }

    var used: Int { cells.lazy.filter { $0 != nil }.count }

    func fits(_ p: PackerPiece, row: Int, col: Int) -> Bool {
        for cell in p.cells {
            let r = row + cell.r, c = col + cell.c
            guard r >= 0, c >= 0, r < Self.size, c < Self.size, self[r, c] == nil else { return false }
        }
        return true
    }

    func fitsAnywhere(_ p: PackerPiece) -> Bool {
        for r in 0..<Self.size { for c in 0..<Self.size where fits(p, row: r, col: c) { return true } }
        return false
    }

    struct Placement: Equatable {
        let rows: [Int]
        let cols: [Int]
        let cleared: [PackerPiece.Cell]
        let points: Int
        var lines: Int { rows.count + cols.count }
    }

    /// Places the piece and clears full lines. Nil if it does not fit.
    mutating func place(_ p: PackerPiece, row: Int, col: Int) -> Placement? {
        guard fits(p, row: row, col: col) else { return nil }
        for cell in p.cells { cells[(row + cell.r) * Self.size + col + cell.c] = p.kind }
        let fullRows = (0..<Self.size).filter { r in (0..<Self.size).allSatisfy { self[r, $0] != nil } }
        let fullCols = (0..<Self.size).filter { c in (0..<Self.size).allSatisfy { self[$0, c] != nil } }
        var cleared = Set<PackerPiece.Cell>()
        for r in fullRows { for c in 0..<Self.size { cleared.insert(.init(r: r, c: c)) } }
        for c in fullCols { for r in 0..<Self.size { cleared.insert(.init(r: r, c: c)) } }
        for cell in cleared { cells[cell.r * Self.size + cell.c] = nil }
        let lines = fullRows.count + fullCols.count
        return Placement(rows: fullRows, cols: fullCols,
                         cleared: cleared.sorted { ($0.r, $0.c) < ($1.r, $1.c) },
                         points: Self.points(cells: p.cells.count, lines: lines))
    }
}

// MARK: - View

private struct PackerLayout {
    let board: CGRect
    let cell: CGFloat
    let tray: [CGRect]

    init(size: CGSize) {
        let pad: CGFloat = 18
        let side = max(120, min(size.height - pad * 2, size.width * 0.62 - pad))
        cell = floor(side / CGFloat(PackerBoard.size))
        let boardSide = cell * CGFloat(PackerBoard.size)
        let trayW = max(90, size.width - boardSide - pad * 3)
        let total = boardSide + pad + trayW
        let x0 = max(pad, (size.width - total) / 2)
        let b = CGRect(x: x0, y: (size.height - boardSide) / 2, width: boardSide, height: boardSide)
        board = b
        let slotH = (boardSide - 2 * 10) / 3
        tray = (0..<3).map { i in
            CGRect(x: b.maxX + pad, y: b.minY + CGFloat(i) * (slotH + 10), width: trayW, height: slotH)
        }
    }

    func cellRect(_ r: Int, _ c: Int) -> CGRect {
        CGRect(x: board.minX + CGFloat(c) * cell, y: board.minY + CGFloat(r) * cell, width: cell, height: cell)
    }

    /// The board cell under a point, or nil outside the board.
    func cell(at p: CGPoint) -> (Int, Int)? {
        guard board.contains(p) else { return nil }
        return (Int((p.y - board.minY) / cell), Int((p.x - board.minX) / cell))
    }

    /// Top-left cell for a piece centred on a point (may be off the board).
    func origin(for p: PackerPiece, centredAt pt: CGPoint) -> (Int, Int) {
        let x = pt.x - CGFloat(p.cols) * cell / 2 - board.minX
        let y = pt.y - CGFloat(p.rows) * cell / 2 - board.minY
        return (Int((y / cell).rounded()), Int((x / cell).rounded()))
    }
}

private struct PackerFlash {
    let cell: PackerPiece.Cell
    let kind: ArcadeMedia
    var life: Double
}

struct DrivePackerView: View {
    let paused: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: ArcadeRunPhase = .ready
    @State private var board = PackerBoard()
    @State private var tray: [PackerPiece?] = []
    @State private var selected = 0
    @State private var cursor = (r: 3, c: 3)
    /// Mouse ghost: the pointer while a piece is held or hovered.
    @State private var pointer: CGPoint? = nil
    @State private var dragging = false
    @State private var score = 0
    @State private var lines = 0
    @State private var timeLeft: Double = PackerBoard.shiftSeconds
    @State private var flashes: [PackerFlash] = []
    @State private var refused: Double = 0
    @State private var fieldSize: CGSize = .zero
    @State private var ticker = ArcadeTicker()
    @State private var bestAtStart = 0
    @State private var newBest = false
    @State private var endReason = ""
    @State private var endedAt: Date? = nil
    @FocusState private var focused: Bool

    private static var rng = SystemRandomNumberGenerator()

    private var piece: PackerPiece? { tray.indices.contains(selected) ? tray[selected] : nil }

    var body: some View {
        VStack(spacing: 0) {
            hud
            GeometryReader { geo in
                ZStack {
                    Canvas { ctx, size in draw(ctx, size: size) }
                        .accessibilityHidden(true)
                    field(geo.size)
                    if phase == .ready {
                        ArcadeStartPanel(
                            title: "Drive Packer",
                            goal: "Fit clip blocks onto the drive. A full row or column offloads and frees its space. The run ends after 90 seconds, or when none of your blocks fit.",
                            controls: [ArcadeKeyHint(keys: ["Drag"], text: "move a block onto the drive"),
                                       ArcadeKeyHint(keys: ["1", "2", "3"], text: "pick a block"),
                                       ArcadeKeyHint(keys: ["←", "→", "↑", "↓"], text: "move it"),
                                       ArcadeKeyHint(keys: ["Space"], text: "place it")],
                            start: begin)
                        .disabled(paused)
                    } else if phase == .over {
                        ArcadeResultPanel(title: endReason, score: "\(score)",
                                          detail: "\(lines) \(lines == 1 ? "line" : "lines") offloaded",
                                          newBest: newBest,
                                          previousBest: ArcadeGame.drivePacker.bestText(bestAtStart),
                                          restart: begin)
                        .disabled(paused)
                    }
                }
                .onAppear { fieldSize = geo.size }
                .onChange(of: geo.size) { _, s in fieldSize = s }
            }
        }
        .background(ArcadeInk.ground)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
            guard !paused, phase == .playing else { return .handled }
            pointer = nil
            switch press.key {
            case .leftArrow: moveCursor(0, -1)
            case .rightArrow: moveCursor(0, 1)
            case .upArrow: moveCursor(-1, 0)
            default: moveCursor(1, 0)
            }
            return .handled
        }
        .onKeyPress(keys: [.space, .return], phases: .down) { _ in
            guard !paused else { return .handled }
            if phase == .playing { placeAtCursor() } else { spaceStart() }
            return .handled
        }
        .onKeyPress(keys: [KeyEquivalent("1"), KeyEquivalent("2"), KeyEquivalent("3"), .tab], phases: .down) { press in
            // Off the board, Tab must still reach the buttons over it.
            guard !paused, phase == .playing else { return press.key == .tab ? .ignored : .handled }
            if press.key == .tab {
                selectNext()
            } else if let n = Int(String(press.characters)), tray.indices.contains(n - 1), tray[n - 1] != nil {
                select(n - 1)
            }
            return .handled
        }
        .onAppear {
            bestAtStart = ArcadeRecords.best(.drivePacker)
            if !paused, phase == .playing { startLoop() }
            DispatchQueue.main.async { if !paused { focused = true } }
        }
        .onDisappear { ticker.stop() }
        .onChange(of: paused) { _, p in
            dragging = false
            pointer = nil
            if p {
                ticker.stop()
                ArcadeSounds.stopAll()
            } else {
                if phase == .playing || !flashes.isEmpty { startLoop() }
                DispatchQueue.main.async { focused = true }
            }
        }
    }

    // MARK: HUD

    private var hud: some View {
        ArcadeHUDBar {
            ArcadeStat(label: "Score", value: "\(score)", tint: Semantics.successText)
            ArcadeStat(label: "Offloaded", value: "\(lines)", spoken: "\(lines) lines")
            ArcadeStat(label: "Used", value: "\(board.used)/64", spoken: "\(board.used) of 64 cells")
        } trailing: {
            ArcadeStat(label: "Clock", value: clockText,
                       tint: timeLeft < 15 && phase == .playing ? Semantics.dangerText : .primary,
                       spoken: "\(Int(timeLeft.rounded(.up))) seconds")
            ArcadeStat(label: "Best", value: bestAtStart > 0 ? "\(bestAtStart)" : "–", tint: .secondary)
        }
    }

    private var clockText: String {
        let s = Int(timeLeft.rounded(.up))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Input surface

    private func field(_ size: CGSize) -> some View {
        let layout = PackerLayout(size: size)
        return Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard !paused, phase == .playing else { return }
                        focused = true
                        if !dragging {
                            dragging = true
                            if let i = layout.tray.firstIndex(where: { $0.contains(v.startLocation) }), tray[i] != nil {
                                select(i)
                            }
                        }
                        pointer = v.location
                    }
                    .onEnded { v in
                        defer { dragging = false }
                        guard !paused, phase == .playing, let p = piece else { return }
                        // A drop (or a click) on the board places the block
                        // where the ghost shows it.
                        guard layout.board.insetBy(dx: -layout.cell, dy: -layout.cell).contains(v.location),
                              !layout.tray.contains(where: { $0.contains(v.location) }) else { return }
                        let o = layout.origin(for: p, centredAt: v.location)
                        cursor = (o.0, o.1)
                        place(at: o.0, o.1)
                    }
            )
            .onContinuousHover { h in
                guard !dragging else { return }
                if case let .active(p) = h, phase == .playing, !paused { pointer = p } else if !dragging { pointer = nil }
            }
            .accessibilityElement()
            .accessibilityLabel("Drive")
            .accessibilityValue(accessibilitySummary)
            .accessibilityAction(named: "Place block") { placeAtCursor() }
            .accessibilityAction(named: "Next block") { selectNext() }
            .accessibilityAction(named: "Move left") { moveCursor(0, -1) }
            .accessibilityAction(named: "Move right") { moveCursor(0, 1) }
            .accessibilityAction(named: "Move up") { moveCursor(-1, 0) }
            .accessibilityAction(named: "Move down") { moveCursor(1, 0) }
    }

    private var accessibilitySummary: String {
        guard phase == .playing, let p = piece else { return "\(board.used) of 64 cells used" }
        return "\(board.used) of 64 cells used. Holding \(p.name). Row \(cursor.r + 1), column \(cursor.c + 1)"
            + (board.fits(p, row: cursor.r, col: cursor.c) ? ", fits" : ", does not fit")
    }

    // MARK: Drawing

    private func draw(_ ctx: GraphicsContext, size: CGSize) {
        let L = PackerLayout(size: size)
        ArcadeArt.gravelGround(ctx, in: CGRect(origin: .zero, size: size), count: 50, salt: 21, opacity: 0.6)

        // The drive: a dark enclosure with a bay per cell.
        let shell = L.board.insetBy(dx: -8, dy: -8)
        ctx.inked(Path(roundedRect: shell, cornerRadius: 12), ArcadeInk.ink, line: 1.5)
        // A rim that only shows on the dark ground.
        ctx.stroke(Path(roundedRect: shell.insetBy(dx: -1.5, dy: -1.5), cornerRadius: 13.5),
                   with: .color(ArcadeInk.mark.opacity(0.3)), lineWidth: 1)
        ctx.fill(Path(roundedRect: CGRect(x: shell.minX + 10, y: shell.minY + 2.5, width: shell.width - 20, height: 2),
                      cornerRadius: 1), with: .color(Color.white.opacity(0.10)))
        for r in 0..<PackerBoard.size {
            for c in 0..<PackerBoard.size {
                let rect = L.cellRect(r, c).insetBy(dx: 1.5, dy: 1.5)
                if let kind = board[r, c] {
                    block(ctx, kind, in: rect)
                } else {
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(Color.white.opacity(0.05)))
                    ctx.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(Color.white.opacity(0.08)), lineWidth: 1)
                }
            }
        }

        // Lines just offloaded: the cells lift away in cream.
        for f in flashes {
            let rect = L.cellRect(f.cell.r, f.cell.c)
            let grow = reduceMotion ? 0 : (1 - f.life) * rect.width * 0.25
            ctx.fill(Path(roundedRect: rect.insetBy(dx: 1.5 - grow, dy: 1.5 - grow), cornerRadius: 4),
                     with: .color(ArcadeInk.cream.opacity(f.life * 0.9)))
        }

        // Ghost of the held block.
        if phase == .playing, let p = piece {
            let o: (Int, Int)
            if let pt = pointer, L.board.insetBy(dx: -L.cell, dy: -L.cell).contains(pt) {
                o = L.origin(for: p, centredAt: pt)
            } else if pointer == nil || !dragging {
                o = (cursor.r, cursor.c)
            } else {
                o = (-99, -99)
            }
            if o.0 > -99 {
                let ok = board.fits(p, row: o.0, col: o.1)
                for cell in p.cells {
                    let r = o.0 + cell.r, c = o.1 + cell.c
                    guard r >= 0, c >= 0, r < PackerBoard.size, c < PackerBoard.size else { continue }
                    let rect = L.cellRect(r, c).insetBy(dx: 2, dy: 2)
                    if ok {
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(p.kind.color.opacity(0.45)))
                        ctx.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(ArcadeInk.cream), lineWidth: 1.5)
                    } else {
                        // Does not fit: a dashed red outline and a hatch, not just a tint.
                        ctx.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(ArcadeInk.hazard),
                                   style: StrokeStyle(lineWidth: 1.6, dash: [3, 2.5]))
                        var hatch = Path()
                        hatch.move(to: CGPoint(x: rect.minX + 3, y: rect.maxY - 3))
                        hatch.addLine(to: CGPoint(x: rect.maxX - 3, y: rect.minY + 3))
                        ctx.stroke(hatch, with: .color(ArcadeInk.hazard.opacity(0.8)), lineWidth: 1.4)
                    }
                }
            }
        }

        // The tray: three blocks on hand.
        for (i, slot) in L.tray.enumerated() {
            let isSel = i == selected && phase == .playing
            let shape = Path(roundedRect: slot, cornerRadius: 10)
            ctx.fill(shape, with: .color(ArcadeInk.groundDeep))
            ctx.stroke(shape, with: .color(isSel ? ArcadeInk.amber : ArcadeInk.mark.opacity(0.3)), lineWidth: isSel ? 2.5 : 1)
            ctx.draw(Text("\(i + 1)").font(.system(size: 10, weight: .bold, design: .rounded)).foregroundColor(.secondary),
                     at: CGPoint(x: slot.minX + 11, y: slot.minY + 11))
            guard tray.indices.contains(i), let p = tray[i] else {
                // Placed: the slot waits for the next three, which come
                // once all three are on the drive.
                let inner = Path(roundedRect: slot.insetBy(dx: 14, dy: 14), cornerRadius: 6)
                ctx.stroke(inner, with: .color(ArcadeInk.mark.opacity(0.22)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                if phase == .playing {
                    ctx.draw(Text("Placed").font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundColor(ArcadeInk.mark.opacity(0.7)),
                             at: CGPoint(x: slot.midX, y: slot.midY))
                }
                continue
            }
            let fitsSomewhere = board.fitsAnywhere(p)
            let s = min(L.cell * 0.62, (slot.width - 24) / CGFloat(p.cols), (slot.height - 18) / CGFloat(p.rows))
            let ox = slot.midX - CGFloat(p.cols) * s / 2, oy = slot.midY - CGFloat(p.rows) * s / 2
            var g = ctx
            if !fitsSomewhere { g.opacity = 0.35 }
            if dragging && isSel, pointer != nil { g.opacity = 0.25 }
            for cell in p.cells {
                block(g, p.kind, in: CGRect(x: ox + CGFloat(cell.c) * s, y: oy + CGFloat(cell.r) * s, width: s, height: s).insetBy(dx: 1, dy: 1))
            }
            if !fitsSomewhere {
                ctx.draw(Text("no room").font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundColor(.secondary),
                         at: CGPoint(x: slot.midX, y: slot.maxY - 9))
            }
        }

        // A block that follows the pointer while it is dragged off the tray.
        if dragging, let p = piece, let pt = pointer, !L.board.insetBy(dx: -L.cell, dy: -L.cell).contains(pt) {
            let s = L.cell * 0.8
            for cell in p.cells {
                block(ctx, p.kind, in: CGRect(x: pt.x - CGFloat(p.cols) * s / 2 + CGFloat(cell.c) * s,
                                              y: pt.y - CGFloat(p.rows) * s / 2 + CGFloat(cell.r) * s, width: s, height: s).insetBy(dx: 1, dy: 1))
            }
        }

        // Shift clock as a bar along the drive's lower edge.
        if phase != .ready {
            let frac = max(0, min(1, timeLeft / PackerBoard.shiftSeconds))
            let bar = CGRect(x: L.board.minX, y: L.board.maxY + 12, width: L.board.width, height: 4)
            ctx.fill(Path(roundedRect: bar, cornerRadius: 2), with: .color(ArcadeInk.mark.opacity(0.2)))
            ctx.fill(Path(roundedRect: CGRect(x: bar.minX, y: bar.minY, width: bar.width * frac, height: bar.height), cornerRadius: 2),
                     with: .color(timeLeft < 15 ? ArcadeInk.hazard : ArcadeInk.amber))
        }

        if refused > 0 {
            ctx.stroke(Path(roundedRect: L.board.insetBy(dx: -8, dy: -8), cornerRadius: 12),
                       with: .color(ArcadeInk.hazard.opacity(refused)), lineWidth: 3)
        }
    }

    /// One clip cell: media color, bevel, and a type mark so it never rests
    /// on color alone.
    private func block(_ ctx: GraphicsContext, _ kind: ArcadeMedia, in r: CGRect) {
        let path = Path(roundedRect: r, cornerRadius: max(2, r.width * 0.12))
        ctx.fill(path, with: .color(kind.color))
        ctx.fill(Path(roundedRect: CGRect(x: r.minX + 2, y: r.minY + 2, width: r.width - 4, height: r.height * 0.22),
                      cornerRadius: 2), with: .color(Color.white.opacity(0.22)))
        ctx.stroke(path, with: .color(ArcadeInk.ink), lineWidth: 1.2)
        let m = r.width * 0.16
        let c = CGPoint(x: r.midX, y: r.midY + r.height * 0.05)
        switch kind {
        case .video:
            var tri = Path()
            tri.move(to: CGPoint(x: c.x - m * 0.8, y: c.y - m)); tri.addLine(to: CGPoint(x: c.x + m, y: c.y))
            tri.addLine(to: CGPoint(x: c.x - m * 0.8, y: c.y + m)); tri.closeSubpath()
            ctx.fill(tri, with: .color(ArcadeInk.cream))
        case .audio:
            for (i, k) in [0.6, 1.2, 0.8].enumerated() {
                let x = c.x + CGFloat(i - 1) * m * 0.9
                ctx.fill(Path(roundedRect: CGRect(x: x - m * 0.22, y: c.y - m * CGFloat(k), width: m * 0.44, height: m * 2 * CGFloat(k)),
                              cornerRadius: m * 0.22), with: .color(ArcadeInk.cream))
            }
        case .still:
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - m, y: c.y - m, width: m * 2, height: m * 2)), with: .color(ArcadeInk.cream))
        case .card, .drive:
            ctx.fill(Path(CGRect(x: c.x - m, y: c.y - m * 0.3, width: m * 2, height: m * 0.6)), with: .color(ArcadeInk.ink.opacity(0.7)))
        }
    }

    // MARK: Play

    private func begin() {
        guard !paused, phase != .playing else { return }
        board = PackerBoard()
        tray = (0..<3).map { _ in PackerBoard.randomPiece(using: &Self.rng) }
        selected = 0
        cursor = (3, 3)
        score = 0
        lines = 0
        timeLeft = PackerBoard.shiftSeconds
        flashes = []
        refused = 0
        newBest = false
        endedAt = nil
        bestAtStart = ArcadeRecords.best(.drivePacker)
        phase = .playing
        focused = true
        startLoop()
    }

    private func spaceStart() {
        if let e = endedAt, Date().timeIntervalSince(e) < 0.7 { return }
        begin()
    }

    private func select(_ i: Int) {
        guard tray.indices.contains(i), tray[i] != nil else { return }
        if selected != i { ArcadeSounds.flip.play(volume: 0.18) }
        selected = i
        clampCursor()
    }

    private func selectNext() {
        for step in 1...3 {
            let i = (selected + step) % 3
            if tray[i] != nil { select(i); return }
        }
    }

    private func moveCursor(_ dr: Int, _ dc: Int) {
        guard phase == .playing else { return }
        cursor = (cursor.r + dr, cursor.c + dc)
        clampCursor()
    }

    private func clampCursor() {
        guard let p = piece else { return }
        cursor = (max(0, min(PackerBoard.size - p.rows, cursor.r)), max(0, min(PackerBoard.size - p.cols, cursor.c)))
    }

    private func placeAtCursor() {
        guard !paused, phase == .playing else { return }
        place(at: cursor.r, cursor.c)
    }

    private func place(at r: Int, _ c: Int) {
        guard let p = piece else { return }
        guard let result = board.place(p, row: r, col: c) else {
            refused = 1
            Haptics.level()
            ArcadeSounds.bad.play(volume: 0.18)
            startLoop()
            return
        }
        tray[selected] = nil
        score += result.points
        lines += result.lines
        ArcadeRecords.commit(score, for: .drivePacker)
        if result.lines > 0 {
            for cell in result.cleared { flashes.append(PackerFlash(cell: cell, kind: p.kind, life: 1)) }
            ArcadeSounds.match.play(volume: min(0.6, 0.3 + 0.1 * Float(result.lines)))
            Haptics.alignment()
            arcadeAnnounce("\(result.lines) \(result.lines == 1 ? "line" : "lines") offloaded. Score \(score).")
        } else {
            ArcadeSounds.catchGood.play(volume: 0.22)
        }
        if tray.allSatisfy({ $0 == nil }) {
            tray = (0..<3).map { _ in PackerBoard.randomPiece(using: &Self.rng) }
        }
        if let next = tray.indices.first(where: { tray[$0] != nil && board.fitsAnywhere(tray[$0]!) })
            ?? tray.indices.first(where: { tray[$0] != nil }) {
            selected = next
        }
        clampCursor()
        if !tray.compactMap({ $0 }).contains(where: { board.fitsAnywhere($0) }) {
            end("Drive full")
        }
        startLoop()
    }

    private func end(_ reason: String) {
        phase = .over
        endReason = reason
        endedAt = Date()
        newBest = score > bestAtStart && score > 0
        ArcadeRecords.commit(score, for: .drivePacker)
        ArcadeSounds.gameOver.play()
        arcadeAnnounce("\(reason). \(score) points." + (newBest ? " New best." : ""))
    }

    // MARK: Loop

    /// 20 Hz for the clock, 60 Hz only while a line is lifting away.
    private func startLoop() {
        guard !paused else { return }
        let busy = !flashes.isEmpty || refused > 0
        guard phase == .playing || busy else { ticker.stop(); return }
        ticker.run(hz: busy ? 60 : 20) { dt in step(dt) }
    }

    private func step(_ dt: Double) {
        if !flashes.isEmpty {
            for i in flashes.indices { flashes[i].life -= dt * 2.6 }
            flashes.removeAll { $0.life <= 0 }
        }
        if refused > 0 { refused = max(0, refused - dt * 3) }
        if phase == .playing {
            timeLeft -= dt
            if timeLeft <= 0 {
                timeLeft = 0
                end("Shift over")
            }
        }
        startLoop()
    }
}
