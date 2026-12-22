import SwiftUI
import AppKit

// Hand-drawn sprites for the Dump Yard, in the logo's style: flat fills, one
// ink outline, a cream detail. Everything here draws into a GraphicsContext
// so a whole playfield is one Canvas. Hazards are always spiky or crossed
// shapes, never rounded ones, so they never rest on color alone.

/// Media pieces the games pass around.
enum ArcadeMedia: Int, CaseIterable {
    case video, audio, still, card, drive

    var color: Color {
        switch self {
        case .video: return ArcadeInk.video
        case .audio: return ArcadeInk.audio
        case .still: return ArcadeInk.still
        case .card: return ArcadeInk.amber
        case .drive: return ArcadeInk.proxy
        }
    }

    var spoken: String {
        switch self {
        case .video: return "video clip"
        case .audio: return "audio file"
        case .still: return "still"
        case .card: return "card"
        case .drive: return "drive"
        }
    }
}

enum ArcadeArt {

    // MARK: Logo truck

    static let logo: NSImage? = {
        guard let url = Bundle.main.url(forResource: "logo", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()

    /// The logo raster drawn `.fit` into `rect`, optionally mirrored. Falls
    /// back to a simple drawn truck when the bundle has no logo.png.
    static func logoTruck(_ ctx: GraphicsContext, in rect: CGRect, mirrored: Bool = false) {
        var c = ctx
        if mirrored {
            c.translateBy(x: rect.midX, y: 0)
            c.scaleBy(x: -1, y: 1)
            c.translateBy(x: -rect.midX, y: 0)
        }
        let side = min(rect.width, rect.height)
        let square = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        if let logo {
            c.draw(Image(nsImage: logo).interpolation(.high), in: square)
        } else {
            sideTruck(c, in: square)
        }
    }

    /// A plain side-view truck in the logo's unit square (cab on the LEFT,
    /// like the logo), for builds without the raster.
    static func sideTruck(_ ctx: GraphicsContext, in r: CGRect) {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        var bed = Path()
        bed.move(to: p(0.42, 0.29)); bed.addLine(to: p(0.93, 0.42))
        bed.addLine(to: p(0.93, 0.58)); bed.addLine(to: p(0.42, 0.58)); bed.closeSubpath()
        var cab = Path()
        cab.move(to: p(0.13, 0.70)); cab.addLine(to: p(0.13, 0.51)); cab.addLine(to: p(0.25, 0.49))
        cab.addLine(to: p(0.26, 0.35)); cab.addLine(to: p(0.40, 0.34)); cab.addLine(to: p(0.41, 0.70))
        cab.closeSubpath()
        let chassis = Path(CGRect(x: p(0.12, 0.58).x, y: p(0, 0.58).y, width: 0.83 * r.width, height: 0.07 * r.height))
        for shape in [chassis, bed, cab] { ctx.inked(shape, ArcadeInk.amber, line: r.width * 0.015) }
        for c in [p(0.29, 0.64), p(0.73, 0.63)] {
            let rr = 0.115 * r.width
            ctx.inked(Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)),
                      ArcadeInk.tyre, line: r.width * 0.015)
            let hub = 0.04 * r.width
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - hub, y: c.y - hub, width: hub * 2, height: hub * 2)),
                     with: .color(ArcadeInk.cream))
        }
    }

    // MARK: Media pieces

    /// A media piece centred on `c`, `s` points across.
    static func media(_ ctx: GraphicsContext, _ kind: ArcadeMedia, at c: CGPoint, size s: CGFloat) {
        switch kind {
        case .video: videoClip(ctx, at: c, size: s)
        case .audio: audioClip(ctx, at: c, size: s)
        case .still: stillFrame(ctx, at: c, size: s)
        case .card: sdCard(ctx, at: c, size: s)
        case .drive: driveBrick(ctx, at: c, size: s)
        }
    }

    /// A film frame: teal body, sprocket holes top and bottom, cream gate.
    static func videoClip(_ ctx: GraphicsContext, at c: CGPoint, size s: CGFloat) {
        let body = CGRect(x: c.x - s / 2, y: c.y - s * 0.40, width: s, height: s * 0.80)
        ctx.inked(Path(roundedRect: body, cornerRadius: s * 0.12), ArcadeInk.video, line: max(1, s * 0.06))
        let gate = body.insetBy(dx: s * 0.18, dy: s * 0.20)
        ctx.fill(Path(roundedRect: gate, cornerRadius: s * 0.05), with: .color(ArcadeInk.cream))
        // A play wedge in the gate.
        var tri = Path()
        tri.move(to: CGPoint(x: gate.midX - gate.width * 0.18, y: gate.midY - gate.height * 0.28))
        tri.addLine(to: CGPoint(x: gate.midX + gate.width * 0.24, y: gate.midY))
        tri.addLine(to: CGPoint(x: gate.midX - gate.width * 0.18, y: gate.midY + gate.height * 0.28))
        tri.closeSubpath()
        ctx.fill(tri, with: .color(ArcadeInk.ink))
        let hole = s * 0.09
        for i in 0..<4 {
            let x = body.minX + s * 0.14 + CGFloat(i) * (body.width - s * 0.28) / 3 - hole / 2
            for y in [body.minY + s * 0.055, body.maxY - s * 0.055 - hole] {
                ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: hole, height: hole), cornerRadius: hole * 0.3),
                         with: .color(ArcadeInk.cream.opacity(0.9)))
            }
        }
    }

    /// A blue tile with a cream waveform.
    static func audioClip(_ ctx: GraphicsContext, at c: CGPoint, size s: CGFloat) {
        let body = CGRect(x: c.x - s * 0.45, y: c.y - s * 0.45, width: s * 0.9, height: s * 0.9)
        ctx.inked(Path(roundedRect: body, cornerRadius: s * 0.22), ArcadeInk.audio, line: max(1, s * 0.06))
        let heights: [CGFloat] = [0.20, 0.42, 0.62, 0.34, 0.52, 0.24]
        let bw = s * 0.07
        let gap = (body.width - s * 0.24 - bw * CGFloat(heights.count)) / CGFloat(heights.count - 1)
        for (i, h) in heights.enumerated() {
            let x = body.minX + s * 0.12 + CGFloat(i) * (bw + gap)
            let hh = h * body.height
            ctx.fill(Path(roundedRect: CGRect(x: x, y: c.y - hh / 2, width: bw, height: hh), cornerRadius: bw / 2),
                     with: .color(ArcadeInk.cream))
        }
    }

    /// An indigo frame with a cream picture: hills and a sun.
    static func stillFrame(_ ctx: GraphicsContext, at c: CGPoint, size s: CGFloat) {
        let body = CGRect(x: c.x - s * 0.47, y: c.y - s * 0.38, width: s * 0.94, height: s * 0.76)
        ctx.inked(Path(roundedRect: body, cornerRadius: s * 0.08), ArcadeInk.still, line: max(1, s * 0.06))
        let pic = body.insetBy(dx: s * 0.11, dy: s * 0.11)
        ctx.fill(Path(roundedRect: pic, cornerRadius: s * 0.04), with: .color(ArcadeInk.cream))
        var hill = Path()
        hill.move(to: CGPoint(x: pic.minX, y: pic.maxY))
        hill.addLine(to: CGPoint(x: pic.minX + pic.width * 0.38, y: pic.minY + pic.height * 0.42))
        hill.addLine(to: CGPoint(x: pic.minX + pic.width * 0.62, y: pic.minY + pic.height * 0.72))
        hill.addLine(to: CGPoint(x: pic.minX + pic.width * 0.78, y: pic.minY + pic.height * 0.55))
        hill.addLine(to: CGPoint(x: pic.maxX, y: pic.maxY))
        hill.closeSubpath()
        ctx.fill(hill, with: .color(ArcadeInk.still.opacity(0.85)))
        let sun = s * 0.11
        ctx.fill(Path(ellipseIn: CGRect(x: pic.maxX - sun * 1.7, y: pic.minY + sun * 0.5, width: sun, height: sun)),
                 with: .color(ArcadeInk.amber))
    }

    /// A memory card: clipped corner, label, gold contacts.
    static func sdCard(_ ctx: GraphicsContext, at c: CGPoint, size s: CGFloat) {
        let w = s * 0.74, h = s * 0.92
        let r = CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)
        var p = Path()
        p.move(to: CGPoint(x: r.minX + w * 0.30, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - s * 0.06, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + s * 0.06), control: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - s * 0.06))
        p.addQuadCurve(to: CGPoint(x: r.maxX - s * 0.06, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + s * 0.06, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - s * 0.06), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + h * 0.24))
        p.closeSubpath()
        ctx.inked(p, ArcadeInk.amber, line: max(1, s * 0.06))
        let label = CGRect(x: r.minX + w * 0.16, y: r.minY + h * 0.42, width: w * 0.68, height: h * 0.40)
        ctx.fill(Path(roundedRect: label, cornerRadius: s * 0.04), with: .color(ArcadeInk.cream))
        ctx.fill(Path(CGRect(x: label.minX + w * 0.08, y: label.midY - s * 0.02, width: label.width * 0.7, height: s * 0.04)),
                 with: .color(ArcadeInk.ink.opacity(0.6)))
        for i in 0..<4 {
            let x = r.minX + w * 0.36 + CGFloat(i) * w * 0.14
            ctx.fill(Path(CGRect(x: x, y: r.minY + h * 0.07, width: w * 0.07, height: h * 0.18)),
                     with: .color(ArcadeInk.ink.opacity(0.75)))
        }
    }

    /// A rugged drive: green brick, bumper corners, an LED.
    static func driveBrick(_ ctx: GraphicsContext, at c: CGPoint, size s: CGFloat) {
        let body = CGRect(x: c.x - s * 0.48, y: c.y - s * 0.34, width: s * 0.96, height: s * 0.68)
        ctx.inked(Path(roundedRect: body, cornerRadius: s * 0.16), ArcadeInk.proxy, line: max(1, s * 0.06))
        let bumper = s * 0.18
        for (x, y) in [(body.minX, body.minY), (body.maxX - bumper, body.minY),
                       (body.minX, body.maxY - bumper), (body.maxX - bumper, body.maxY - bumper)] {
            ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: bumper, height: bumper), cornerRadius: bumper * 0.4),
                     with: .color(ArcadeInk.ink.opacity(0.55)))
        }
        let slot = CGRect(x: body.minX + s * 0.24, y: c.y - s * 0.04, width: s * 0.36, height: s * 0.08)
        ctx.fill(Path(roundedRect: slot, cornerRadius: s * 0.04), with: .color(ArcadeInk.cream))
        let led = s * 0.1
        ctx.fill(Path(ellipseIn: CGRect(x: body.maxX - s * 0.28, y: c.y - led / 2, width: led, height: led)),
                 with: .color(ArcadeInk.cream))
    }

    /// A damaged file: a red jagged burst with a cream crack. Spiky on
    /// purpose, so it never reads like a good piece in grayscale.
    static func glitch(_ ctx: GraphicsContext, at c: CGPoint, size s: CGFloat, spin: CGFloat = 0) {
        var star = Path()
        let points = 9
        for i in 0..<(points * 2) {
            let a = CGFloat(i) / CGFloat(points * 2) * 2 * .pi + spin - .pi / 2
            let jag = i % 2 == 0 ? 0.5 : (0.25 + 0.06 * arcadeNoise(i, 7))
            let pt = CGPoint(x: c.x + cos(a) * s * jag, y: c.y + sin(a) * s * jag)
            if i == 0 { star.move(to: pt) } else { star.addLine(to: pt) }
        }
        star.closeSubpath()
        ctx.inked(star, ArcadeInk.hazard, line: max(1, s * 0.06))
        var crack = Path()
        crack.move(to: CGPoint(x: c.x - s * 0.06, y: c.y - s * 0.22))
        crack.addLine(to: CGPoint(x: c.x + s * 0.08, y: c.y - s * 0.03))
        crack.addLine(to: CGPoint(x: c.x - s * 0.08, y: c.y + s * 0.03))
        crack.addLine(to: CGPoint(x: c.x + s * 0.06, y: c.y + s * 0.22))
        ctx.stroke(crack, with: .color(ArcadeInk.cream),
                   style: StrokeStyle(lineWidth: max(1.2, s * 0.08), lineCap: .round, lineJoin: .round))
    }

    /// A data bug seen from above, facing `heading` (radians, +x is 0).
    static func bug(_ ctx: GraphicsContext, at c: CGPoint, heading: CGFloat, size s: CGFloat, step: CGFloat = 0) {
        var g = ctx
        g.translateBy(x: c.x, y: c.y)
        g.rotate(by: .radians(Double(heading)))
        // Legs: three a side, rowing with `step`.
        let legs = StrokeStyle(lineWidth: max(1, s * 0.08), lineCap: .round)
        for i in -1...1 {
            let x = CGFloat(i) * s * 0.2
            let swing = sin(step + CGFloat(i) * 2) * s * 0.08
            for side in [-1.0, 1.0] as [CGFloat] {
                var leg = Path()
                leg.move(to: CGPoint(x: x, y: side * s * 0.2))
                leg.addLine(to: CGPoint(x: x + swing, y: side * s * 0.46))
                g.stroke(leg, with: .color(ArcadeInk.ink), style: legs)
            }
        }
        let body = CGRect(x: -s * 0.36, y: -s * 0.28, width: s * 0.62, height: s * 0.56)
        g.inked(Path(ellipseIn: body), ArcadeInk.hazard, line: max(1, s * 0.07))
        // A seam and an X, the "corrupt" mark.
        var seam = Path()
        seam.move(to: CGPoint(x: -s * 0.32, y: 0)); seam.addLine(to: CGPoint(x: s * 0.22, y: 0))
        g.stroke(seam, with: .color(ArcadeInk.ink), lineWidth: max(0.8, s * 0.05))
        for (dx, dy) in [(-0.14, -0.13), (-0.14, 0.13)] as [(CGFloat, CGFloat)] {
            let d = s * 0.07
            var x = Path()
            x.move(to: CGPoint(x: s * dx - d, y: s * dy - d)); x.addLine(to: CGPoint(x: s * dx + d, y: s * dy + d))
            x.move(to: CGPoint(x: s * dx - d, y: s * dy + d)); x.addLine(to: CGPoint(x: s * dx + d, y: s * dy - d))
            g.stroke(x, with: .color(ArcadeInk.cream), style: StrokeStyle(lineWidth: max(0.8, s * 0.05), lineCap: .round))
        }
        let head = CGRect(x: s * 0.2, y: -s * 0.17, width: s * 0.3, height: s * 0.34)
        g.inked(Path(ellipseIn: head), ArcadeInk.ink, line: max(0.8, s * 0.05))
        for side in [-1.0, 1.0] as [CGFloat] {
            var ant = Path()
            ant.move(to: CGPoint(x: s * 0.46, y: side * s * 0.08))
            ant.addQuadCurve(to: CGPoint(x: s * 0.62, y: side * s * 0.26), control: CGPoint(x: s * 0.6, y: side * s * 0.06))
            g.stroke(ant, with: .color(ArcadeInk.ink), style: StrokeStyle(lineWidth: max(0.8, s * 0.05), lineCap: .round))
        }
    }

    // MARK: Road and set

    /// A traffic cone standing on `base` (bottom centre), `h` tall.
    static func cone(_ ctx: GraphicsContext, base: CGPoint, height h: CGFloat) {
        let w = h * 0.78
        let foot = CGRect(x: base.x - w / 2, y: base.y - h * 0.12, width: w, height: h * 0.12)
        ctx.inked(Path(roundedRect: foot, cornerRadius: h * 0.03), ArcadeInk.cone, line: 1.3)
        var body = Path()
        body.move(to: CGPoint(x: base.x - w * 0.34, y: foot.minY))
        body.addLine(to: CGPoint(x: base.x - w * 0.08, y: base.y - h))
        body.addLine(to: CGPoint(x: base.x + w * 0.08, y: base.y - h))
        body.addLine(to: CGPoint(x: base.x + w * 0.34, y: foot.minY))
        body.closeSubpath()
        ctx.inked(body, ArcadeInk.cone, line: 1.3)
        var band = Path()
        let y0 = base.y - h * 0.62, y1 = base.y - h * 0.44
        func xAt(_ y: CGFloat, _ side: CGFloat) -> CGFloat {
            let t = (foot.minY - y) / (foot.minY - (base.y - h))
            return base.x + side * (w * 0.34 - t * (w * 0.26))
        }
        band.move(to: CGPoint(x: xAt(y0, -1), y: y0)); band.addLine(to: CGPoint(x: xAt(y0, 1), y: y0))
        band.addLine(to: CGPoint(x: xAt(y1, 1), y: y1)); band.addLine(to: CGPoint(x: xAt(y1, -1), y: y1))
        band.closeSubpath()
        ctx.fill(band, with: .color(ArcadeInk.cream))
    }

    /// A pothole in the road surface at `c`.
    static func pothole(_ ctx: GraphicsContext, center c: CGPoint, width w: CGFloat, depth d: CGFloat) {
        let rim = CGRect(x: c.x - w / 2, y: c.y - d / 2, width: w, height: d)
        ctx.fill(Path(ellipseIn: rim.insetBy(dx: -2, dy: -1.5)), with: .color(ArcadeInk.mark.opacity(0.45)))
        ctx.fill(Path(ellipseIn: rim), with: .color(ArcadeInk.ink.opacity(0.92)))
        // Broken asphalt chips on the near lip.
        for i in 0..<5 {
            let x = rim.minX + rim.width * (0.12 + 0.19 * CGFloat(i))
            let y = rim.maxY - 1 + arcadeNoise(i, 3) * 2
            ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: 4 + arcadeNoise(i, 4) * 4, height: 2.5), cornerRadius: 1),
                     with: .color(ArcadeInk.mark.opacity(0.8)))
        }
    }

    /// A clapperboard. `open` is 0 (shut) ... 1 (sticks raised ~32 degrees).
    /// How far above `r.minY` the open clapstick reaches, so a caller can
    /// leave room for it.
    static func slateRise(width: CGFloat, height: CGFloat, openDegrees: Double = 32) -> CGFloat {
        let a = openDegrees * .pi / 180
        return width * CGFloat(sin(a)) + height * 0.2 * 0.9 * CGFloat(cos(a))
    }

    static func slate(_ ctx: GraphicsContext, in r: CGRect, open: CGFloat, take: Int? = nil,
                      accent: Color = ArcadeInk.amber, openDegrees: Double = 32) {
        let stickH = r.height * 0.2
        let board = CGRect(x: r.minX, y: r.minY + stickH, width: r.width, height: r.height - stickH)
        let boardPath = Path(roundedRect: board, cornerRadius: r.width * 0.03)
        ctx.inked(boardPath, ArcadeInk.ink, line: 1.5, ink: ArcadeInk.ink)
        // A rim that only shows on a dark ground, where ink on charcoal vanishes.
        ctx.stroke(Path(roundedRect: board.insetBy(dx: -1.5, dy: -1.5), cornerRadius: r.width * 0.03 + 1.5),
                   with: .color(ArcadeInk.mark.opacity(0.3)), lineWidth: 1)
        // Chalk lines on the board.
        let chalk = ArcadeInk.cream.opacity(0.85)
        for f in [0.38, 0.66] as [CGFloat] {
            ctx.fill(Path(CGRect(x: board.minX + 6, y: board.minY + board.height * f, width: board.width - 12, height: 1.2)),
                     with: .color(chalk))
        }
        ctx.fill(Path(CGRect(x: board.midX, y: board.minY + board.height * 0.38, width: 1.2, height: board.height * 0.28)),
                 with: .color(chalk))
        if let take {
            let t = Text("TAKE \(take)")
                .font(.system(size: max(8, board.height * 0.16), weight: .bold, design: .monospaced))
                .foregroundColor(ArcadeInk.cream)
            ctx.draw(t, at: CGPoint(x: board.minX + board.width * 0.75, y: board.minY + board.height * 0.52))
            let s = Text("DT")
                .font(.system(size: max(8, board.height * 0.16), weight: .bold, design: .monospaced))
                .foregroundColor(accent)
            ctx.draw(s, at: CGPoint(x: board.minX + board.width * 0.25, y: board.minY + board.height * 0.52))
        }
        func sticks(_ rect: CGRect, phase: CGFloat) -> Path { Path(roundedRect: rect, cornerRadius: 2) }
        // The lower stick sits on the board; the upper one hinges at the left.
        let lower = CGRect(x: r.minX, y: r.minY + stickH * 0.98 - stickH * 0.9, width: r.width, height: stickH * 0.9)
        stickBand(ctx, lower, flip: false)
        var top = ctx
        let hinge = CGPoint(x: r.minX + 2, y: lower.minY)
        top.translateBy(x: hinge.x, y: hinge.y)
        top.rotate(by: .degrees(-openDegrees * Double(max(0, min(1, open)))))
        top.translateBy(x: -hinge.x, y: -hinge.y)
        let upper = CGRect(x: r.minX, y: lower.minY - stickH * 0.9, width: r.width, height: stickH * 0.9)
        stickBand(top, upper, flip: true)
    }

    private static func stickBand(_ ctx: GraphicsContext, _ r: CGRect, flip: Bool) {
        let path = Path(roundedRect: r, cornerRadius: 2)
        ctx.fill(path, with: .color(ArcadeInk.cream))
        var c = ctx
        c.clip(to: path)
        let stripe = r.height * 1.1
        var x = r.minX - r.height
        var i = 0
        while x < r.maxX + r.height {
            var band = Path()
            let lean = flip ? -r.height : r.height
            band.move(to: CGPoint(x: x, y: r.maxY))
            band.addLine(to: CGPoint(x: x + lean, y: r.minY))
            band.addLine(to: CGPoint(x: x + lean + stripe * 0.5, y: r.minY))
            band.addLine(to: CGPoint(x: x + stripe * 0.5, y: r.maxY))
            band.closeSubpath()
            if i % 2 == 0 { c.fill(band, with: .color(ArcadeInk.ink)) }
            x += stripe * 0.5
            i += 1
        }
        ctx.stroke(path, with: .color(ArcadeInk.ink), lineWidth: 1.3)
    }

    // MARK: Grounds

    /// Warm ground with scattered pebbles, for the yard and the gravel pit.
    static func gravelGround(_ ctx: GraphicsContext, in r: CGRect, count: Int, salt: Int = 1, opacity: Double = 1) {
        // Four tone buckets, so a few fills instead of one per stone.
        var buckets = Array(repeating: Path(), count: 4)
        for i in 0..<count {
            let x = r.minX + arcadeNoise(i, salt) * r.width
            let y = r.minY + arcadeNoise(i, salt + 1) * r.height
            let w = 1.6 + arcadeNoise(i, salt + 2) * 3.2
            let h = w * (0.55 + arcadeNoise(i, salt + 3) * 0.35)
            let tone = min(3, Int(arcadeNoise(i, salt + 4) * 4))
            buckets[tone].addEllipse(in: CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h))
        }
        for (k, path) in buckets.enumerated() {
            let tone = (Double(k) + 0.5) / 4
            ctx.fill(path, with: .color(ArcadeInk.mark.opacity((0.10 + 0.16 * tone) * opacity)))
        }
    }
}
