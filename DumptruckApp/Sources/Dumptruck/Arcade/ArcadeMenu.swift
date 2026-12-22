import SwiftUI
import AppKit

/// The game list: one row per game with a drawn thumbnail and its record,
/// and a larger card for the one under the pointer or the keyboard. Static:
/// nothing here animates or ticks.
struct ArcadeMenu: View {
    let play: (ArcadeGame) -> Void
    @Binding var selection: ArcadeGame
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 4) {
                ForEach(ArcadeGame.allCases) { game in
                    ArcadeMenuRow(game: game, selected: game == selection)
                        .contentShape(Rectangle())
                        .onHover { if $0 { selection = game } }
                        .onTapGesture { selection = game; play(game) }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { play(game) }
                }
                Spacer(minLength: 0)
            }
            .frame(width: 236)

            ArcadeMenuDetail(game: selection, play: { play(selection) })
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ArcadeInk.ground)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
            let all = ArcadeGame.allCases
            let i = selection.rawValue + (press.key == .upArrow ? -1 : 1)
            selection = all[(i + all.count) % all.count]
            arcadeAnnounce(selection.title)
            return .handled
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { _ in .handled }
        .onKeyPress(keys: [.space], phases: .down) { _ in play(selection); return .handled }
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

private struct ArcadeMenuRow: View {
    let game: ArcadeGame
    let selected: Bool
    @AppStorage private var best: Int

    init(game: ArcadeGame, selected: Bool) {
        self.game = game
        self.selected = selected
        _best = AppStorage(wrappedValue: 0, game.bestKey)
    }

    var body: some View {
        HStack(spacing: 10) {
            ArcadeThumbnail(game: game)
                .frame(width: 58, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ArcadeInk.mark.opacity(0.3), lineWidth: 1))
            VStack(alignment: .leading, spacing: 1) {
                Text(game.title)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                Text(game.bestText(best).map { "Best \($0)" } ?? game.style)
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
            if selected {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(selected ? ArcadeInk.amber.opacity(0.22) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(selected ? ArcadeInk.amber : Color.clear, lineWidth: 1.5)
        )
        .accessibilityLabel(game.title)
        .accessibilityValue(game.bestText(best).map { "Best \($0)" } ?? "No record yet")
        .accessibilityHint(game.goal)
    }
}

private struct ArcadeMenuDetail: View {
    let game: ArcadeGame
    let play: () -> Void
    @AppStorage private var best: Int

    init(game: ArcadeGame, play: @escaping () -> Void) {
        self.game = game
        self.play = play
        _best = AppStorage(wrappedValue: 0, game.bestKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ArcadeThumbnail(game: game)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ArcadeInk.mark.opacity(0.3), lineWidth: 1))
                .accessibilityHidden(true)
            Text(game.title)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
            Text(game.goal)
                .font(.system(size: 12.5, design: .rounded))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Best")
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(.secondary)
                    Text(game.bestText(best) ?? "No record yet")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                Spacer()
                Button(action: play) {
                    Text("Play").frame(minWidth: 80)
                }
                .buttonStyle(BrandProminentButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(ArcadeInk.groundDeep))
    }
}

// MARK: - Thumbnails

/// A small still of each game, drawn with the same sprites the game uses.
struct ArcadeThumbnail: View {
    let game: ArcadeGame

    var body: some View {
        Canvas { ctx, size in
            // Drawn at a 160 x 90 design size and scaled, so the row and the
            // detail card show the same picture.
            let s = min(size.width / 160, size.height / 90)
            var g = ctx
            g.translateBy(x: (size.width - 160 * s) / 2, y: (size.height - 90 * s) / 2)
            g.scaleBy(x: s, y: s)
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(ArcadeInk.groundDeep))
            Self.paint(g, game)
        }
    }

    static func paint(_ g: GraphicsContext, _ game: ArcadeGame) {
        let full = CGRect(x: 0, y: 0, width: 160, height: 90)
        switch game {
        case .gravelDrop:
            g.fill(Path(CGRect(x: 0, y: 72, width: 160, height: 18)), with: .color(ArcadeInk.mark.opacity(0.18)))
            ArcadeArt.gravelGround(g, in: CGRect(x: 0, y: 72, width: 160, height: 18), count: 30, salt: 5)
            ArcadeArt.videoClip(g, at: CGPoint(x: 42, y: 22), size: 18)
            ArcadeArt.audioClip(g, at: CGPoint(x: 112, y: 14), size: 16)
            ArcadeArt.stillFrame(g, at: CGPoint(x: 92, y: 44), size: 16)
            ArcadeArt.glitch(g, at: CGPoint(x: 134, y: 40), size: 18)
            ArcadeArt.logoTruck(g, in: CGRect(x: 58, y: 44, width: 56, height: 44))
        case .convoy:
            g.fill(Path(CGRect(x: 0, y: 0, width: 160, height: 66)), with: .color(ArcadeInk.amber.opacity(0.10)))
            for (x, w, h) in [(8.0, 38.0, 26.0), (52.0, 30.0, 34.0), (96.0, 50.0, 22.0)] as [(CGFloat, CGFloat, CGFloat)] {
                g.fill(Path(roundedRect: CGRect(x: x, y: 66 - h, width: w, height: h), cornerRadius: 2),
                       with: .color(ArcadeInk.mark.opacity(0.18)))
            }
            g.fill(Path(CGRect(x: 0, y: 66, width: 160, height: 24)), with: .color(ArcadeInk.ink.opacity(0.75)))
            for x in stride(from: 6.0, to: 160, by: 22) {
                g.fill(Path(CGRect(x: x, y: 77, width: 10, height: 2)), with: .color(ArcadeInk.cream.opacity(0.6)))
            }
            ArcadeArt.cone(g, base: CGPoint(x: 112, y: 67), height: 20)
            ArcadeArt.pothole(g, center: CGPoint(x: 146, y: 70), width: 22, depth: 5)
            ArcadeArt.logoTruck(g, in: CGRect(x: 30, y: 18, width: 58, height: 46), mirrored: true)
        case .scavenger:
            ArcadeArt.gravelGround(g, in: full, count: 40, salt: 9)
            let bay = CGRect(x: 8, y: 52, width: 46, height: 32)
            g.fill(Path(roundedRect: bay, cornerRadius: 5), with: .color(ArcadeInk.amber.opacity(0.18)))
            g.stroke(Path(roundedRect: bay, cornerRadius: 5), with: .color(ArcadeInk.amber), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            ArcadeArt.sdCard(g, at: CGPoint(x: 120, y: 20), size: 14)
            ArcadeArt.videoClip(g, at: CGPoint(x: 140, y: 62), size: 14)
            ArcadeArt.driveBrick(g, at: CGPoint(x: 70, y: 18), size: 14)
            ArcadeArt.bug(g, at: CGPoint(x: 126, y: 44), heading: 2.6, size: 13)
            var t = g
            t.translateBy(x: 86, y: 54)
            t.rotate(by: .radians(-0.5))
            ScavengerRig.paint(t, origin: CGPoint(x: -28, y: -16), load: [.clip, .card, .frame], lift: 0)
        case .syncSlate:
            ArcadeArt.slate(g, in: CGRect(x: 10, y: 8, width: 54, height: 40), open: 0.7)
            let track = CGRect(x: 8, y: 56, width: 144, height: 26)
            g.fill(Path(roundedRect: track, cornerRadius: 4), with: .color(ArcadeInk.ground))
            var wave = Path()
            for i in 0..<36 {
                let x = track.minX + 2 + CGFloat(i) * 4
                let a = 2 + arcadeNoise(i, 4) * 4
                wave.move(to: CGPoint(x: x, y: track.midY - a)); wave.addLine(to: CGPoint(x: x, y: track.midY + a))
            }
            g.stroke(wave, with: .color(ArcadeInk.audio.opacity(0.7)), lineWidth: 1.6)
            var spike = Path()
            spike.move(to: CGPoint(x: 104, y: track.minY + 2)); spike.addLine(to: CGPoint(x: 104, y: track.maxY - 2))
            g.stroke(spike, with: .color(ArcadeInk.amber), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            var head = Path()
            head.move(to: CGPoint(x: 92, y: 50)); head.addLine(to: CGPoint(x: 92, y: 86))
            g.stroke(head, with: .color(ArcadeInk.hazard), lineWidth: 2)
            g.draw(Text("IN SYNC").font(.system(size: 13, weight: .heavy, design: .rounded)).foregroundColor(ArcadeInk.proxy),
                   at: CGPoint(x: 112, y: 28))
        case .checksumPairs:
            for i in 0..<8 {
                let r = CGRect(x: 14 + CGFloat(i % 4) * 34, y: 10 + CGFloat(i / 4) * 38, width: 30, height: 34)
                let face = i == 1 || i == 6
                if face {
                    g.inked(Path(roundedRect: r, cornerRadius: 4), ArcadeInk.cream, line: 1.2)
                    ArcadeArt.videoClip(g, at: CGPoint(x: r.midX, y: r.midY - 4), size: 14)
                    g.draw(Text("a3f9").font(.system(size: 6.5, weight: .medium, design: .monospaced)).foregroundColor(ArcadeInk.ink),
                           at: CGPoint(x: r.midX, y: r.maxY - 6))
                } else {
                    ChecksumCardBack.paint(g, in: r)
                }
            }
        case .drivePacker:
            let board = CGRect(x: 14, y: 8, width: 74, height: 74)
            g.inked(Path(roundedRect: board.insetBy(dx: -3, dy: -3), cornerRadius: 5), ArcadeInk.ink, line: 1)
            let filled: [(Int, Int, ArcadeMedia)] = [(5, 0, .video), (5, 1, .video), (5, 2, .audio), (5, 3, .audio), (5, 4, .still),
                                                     (4, 0, .card), (4, 1, .card), (3, 0, .card), (5, 5, .still), (4, 5, .still)]
            let cs = board.width / 6
            for r in 0..<6 {
                for c in 0..<6 {
                    let cell = CGRect(x: board.minX + CGFloat(c) * cs, y: board.minY + CGFloat(r) * cs, width: cs, height: cs).insetBy(dx: 1, dy: 1)
                    if let f = filled.first(where: { $0.0 == r && $0.1 == c }) {
                        g.fill(Path(roundedRect: cell, cornerRadius: 2), with: .color(f.2.color))
                        g.stroke(Path(roundedRect: cell, cornerRadius: 2), with: .color(ArcadeInk.ink), lineWidth: 0.8)
                    } else {
                        g.fill(Path(roundedRect: cell, cornerRadius: 2), with: .color(Color.white.opacity(0.06)))
                    }
                }
            }
            for (i, (dr, dc)) in [(0, 0), (0, 1), (1, 0), (1, 1)].enumerated() {
                _ = i
                let cell = CGRect(x: 112 + CGFloat(dc) * 14, y: 22 + CGFloat(dr) * 14, width: 14, height: 14).insetBy(dx: 1, dy: 1)
                g.fill(Path(roundedRect: cell, cornerRadius: 2), with: .color(ArcadeInk.audio))
                g.stroke(Path(roundedRect: cell, cornerRadius: 2), with: .color(ArcadeInk.ink), lineWidth: 0.8)
            }
            for (dr, dc) in [(0, 0), (1, 0), (1, 1)] {
                let cell = CGRect(x: 114 + CGFloat(dc) * 14, y: 56 + CGFloat(dr) * 14, width: 14, height: 14).insetBy(dx: 1, dy: 1)
                g.fill(Path(roundedRect: cell, cornerRadius: 2), with: .color(ArcadeInk.still))
                g.stroke(Path(roundedRect: cell, cornerRadius: 2), with: .color(ArcadeInk.ink), lineWidth: 0.8)
            }
        case .patchBay:
            let origin = CGPoint(x: 38, y: 4)
            let cs: CGFloat = 27
            g.inked(Path(roundedRect: CGRect(x: origin.x - 4, y: origin.y - 2, width: cs * 3 + 8, height: cs * 3 + 4), cornerRadius: 6),
                    ArcadeInk.ink, line: 1)
            // N=1 E=2 S=4 W=8
            let masks: [UInt8] = [2 | 4, 8 | 2, 8, 1 | 4, 1 | 2 | 4, 0, 1, 1 | 2, 8]
            let lit: Set<Int> = [0, 1, 2, 3, 4, 6, 7, 8]
            for i in 0..<9 {
                let rect = CGRect(x: origin.x + CGFloat(i % 3) * cs, y: origin.y + CGFloat(i / 3) * cs, width: cs, height: cs).insetBy(dx: 1, dy: 1)
                var t = g
                t.translateBy(x: rect.midX, y: rect.midY)
                for (k, bit) in [UInt8(1), 2, 4, 8].enumerated() where masks[i] & bit != 0 {
                    let a = Double(k) * .pi / 2 - .pi / 2
                    var cable = Path()
                    cable.move(to: .zero)
                    cable.addLine(to: CGPoint(x: CGFloat(cos(a)) * rect.width / 2, y: CGFloat(sin(a)) * rect.width / 2))
                    t.stroke(cable, with: .color(lit.contains(i) ? ArcadeInk.amber : ArcadeInk.cream.opacity(0.4)), lineWidth: 4)
                }
                if i == 4 {
                    t.inked(Path(roundedRect: CGRect(x: -9, y: -9, width: 18, height: 18), cornerRadius: 3), ArcadeInk.amber, line: 1.2)
                } else if [2, 6, 8].contains(i) {
                    t.inked(Path(roundedRect: CGRect(x: -7, y: -7, width: 14, height: 14), cornerRadius: 3), ArcadeInk.proxy, line: 1.2)
                }
            }
        }
    }
}
