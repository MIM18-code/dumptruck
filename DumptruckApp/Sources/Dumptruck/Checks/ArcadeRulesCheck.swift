import Foundation
import CoreGraphics

/// Rules of the Dump Yard games, played without a screen: records, Sync
/// Slate's grading, Drive Packer's lines, Patch Bay's boards and Convoy's
/// cone pairs.
enum ArcadeRulesCheck {

    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError("ArcadeRulesCheck: " + message) }
    }

    /// Repeatable random numbers, so a failure reproduces.
    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    @MainActor
    static func run() {
        records()
        syncSlate()
        drivePacker()
        patchBay()
        convoyPairs()
    }

    @MainActor
    private static func records() {
        let keys = ArcadeGame.allCases.map(\.bestKey)
        require(Set(keys).count == keys.count, "every game keeps its record under its own key")
        // The four older records must survive the new menu.
        require(ArcadeGame.gravelDrop.bestKey == "arcade.gravelDrop.best.v2"
                && ArcadeGame.convoy.bestKey == "arcade.convoy.best"
                && ArcadeGame.scavenger.bestKey == "arcade.scavenger.best"
                && ArcadeGame.checksumPairs.bestKey == "arcade.checksumPairs.best",
                "existing record keys are unchanged")
        require(ArcadeGame.allCases.count == 7, "seven games in the menu")

        let (defaults, suite) = scratchDefaults("arcade-records")
        defer { discardScratchDefaults(defaults, suite: suite) }
        require(!ArcadeRecords.commit(0, for: .convoy, in: defaults), "a zero is never a record")
        require(ArcadeRecords.commit(120, for: .convoy, in: defaults), "a first distance is a record")
        require(!ArcadeRecords.commit(90, for: .convoy, in: defaults), "a shorter run keeps the record")
        require(ArcadeRecords.best(.convoy, in: defaults) == 120, "the longer distance stands")
        require(ArcadeRecords.commit(30, for: .checksumPairs, in: defaults), "a first solve is a record")
        require(ArcadeRecords.commit(18, for: .checksumPairs, in: defaults), "fewer moves beat more")
        require(!ArcadeRecords.commit(18, for: .checksumPairs, in: defaults), "a tie is not a new best")
        require(!ArcadeRecords.commit(25, for: .checksumPairs, in: defaults), "more moves keep the record")
        require(ArcadeRecords.best(.drivePacker, in: defaults) == 0, "games do not share records")
        require(ArcadeGame.patchBay.bestText(0) == nil && ArcadeGame.patchBay.bestText(1) == "1 drive linked",
                "a record reads in the game's own unit")
    }

    private static func syncSlate() {
        typealias R = SyncSlateRules
        require(R.grade(error: 0) == .inSync && R.grade(error: -0.035) == .inSync, "on the mark is in sync")
        require(R.grade(error: 0.05) == .close && R.grade(error: -0.1) == .loose, "near misses grade down")
        require(R.grade(error: 0.13) == .outOfSync && R.grade(error: -0.5) == .outOfSync, "far off is a strike")
        require(R.frames(error: 2.0 / 24) == 2 && R.frames(error: -1.0 / 24) == -1, "late is positive frames")
        require(R.points(.inSync, streak: 0) == 100 && R.points(.inSync, streak: 25) == 200
                && R.points(.loose, streak: 5) == 25, "streak bonus caps at +100 and skips loose takes")
        for t in 0..<40 {
            require(R.sweepSeconds(take: t + 1) <= R.sweepSeconds(take: t) && R.sweepSeconds(take: t) >= 1.05,
                    "the sweep only speeds up, and never past the floor")
            // The earliest mark still leaves a third of a second to react.
            require(R.markRange.lowerBound * R.sweepSeconds(take: t) >= 0.33, "the mark is never a reflex test")
        }

        // A perfect player claps on the mark every take and wraps the reel.
        var rng = SplitMix(state: 7)
        var run = SyncSlateRun(using: &rng)
        var reel = false
        for _ in 0..<40_000 where !run.finished {
            for d in run.decoys {
                require(abs(d - run.mark) >= R.decoyGap, "a decoy never sits on the clap")
            }
            if !run.resolved, run.playhead >= run.mark, run.lastGrade == nil {
                if case let .graded(g, _, _)? = run.clap() { require(g == .inSync, "a clap on the mark is in sync") }
            }
            for e in run.advance(1.0 / 240, using: &rng) where e == .reelDone { reel = true }
        }
        require(reel && run.grades.count == R.takesPerReel && run.strikes == 0, "twenty clean takes wrap the reel")
        require(run.score >= R.takesPerReel * 100, "a clean reel scores at least 100 a take")

        // A player who never claps strikes out after three takes.
        var idle = SyncSlateRun(using: &rng)
        var out = false
        for _ in 0..<5000 where !idle.finished {
            for e in idle.advance(1.0 / 60, using: &rng) where e == .outOfStrikes { out = true }
        }
        require(out && idle.grades == [.noClap, .noClap, .noClap] && idle.score == 0,
                "three silent takes end the day")
        // A clap during the lead-in is ignored, not a strike.
        var early = SyncSlateRun(using: &rng)
        require(early.clap() == nil && early.strikes == 0, "a clap before the playhead moves is ignored")
    }

    private static func drivePacker() {
        require(PackerBoard.shapes.allSatisfy { s in
            s.cells.map(\.0).min() == 0 && s.cells.map(\.1).min() == 0
                && s.cells.allSatisfy { $0.0 < PackerBoard.size && $0.1 < PackerBoard.size }
        }, "every block is anchored at its top-left and fits the drive")
        let single = PackerBoard.piece(0, kind: .video)
        let four = PackerBoard.piece(5, kind: .audio)       // four across
        var board = PackerBoard()
        require(board.fits(four, row: 0, col: 4) && !board.fits(four, row: 0, col: 5), "blocks stay on the drive")
        require(board.place(four, row: 0, col: 0)?.lines == 0, "a part row clears nothing")
        require(!board.fits(single, row: 0, col: 2), "a used cell is taken")
        let done = board.place(four, row: 0, col: 4)
        require(done?.rows == [0] && done?.points == PackerBoard.points(cells: 4, lines: 1)
                && board.used == 0, "a full row offloads and frees its cells")

        // A row and a column completed by one block clear 15 cells, once each.
        var cross = PackerBoard()
        for c in 1..<8 { _ = cross.place(single, row: 0, col: c) }
        for r in 1..<8 { _ = cross.place(single, row: r, col: 0) }
        let both = cross.place(single, row: 0, col: 0)
        require(both?.lines == 2 && both?.cleared.count == 15 && cross.used == 0,
                "a crossing row and column clear together")
        require(PackerBoard.points(cells: 1, lines: 2) > 2 * PackerBoard.points(cells: 1, lines: 1),
                "two lines at once pay more than two apart")

        // A checkerboard has no room for any two-cell block.
        var full = PackerBoard()
        for r in 0..<8 { for c in 0..<8 where (r + c) % 2 == 0 { _ = full.place(single, row: r, col: c) } }
        require(!full.fitsAnywhere(PackerBoard.piece(1, kind: .still)) && full.fitsAnywhere(single),
                "the end test finds no room for a block that cannot fit")
        var rng = SplitMix(state: 11)
        for _ in 0..<200 {
            let p = PackerBoard.randomPiece(using: &rng)
            require(!p.cells.isEmpty && p.kind != .drive, "a dealt block is a clip")
        }
    }

    private static func patchBay() {
        require(PatchBoard.turned(PatchBoard.north) == PatchBoard.east
                && PatchBoard.turned(PatchBoard.west) == PatchBoard.north
                && PatchBoard.turned(PatchBoard.east, clockwise: false) == PatchBoard.north,
                "a quarter turn moves every port one side over")
        for m in UInt8(0)...15 {
            var t = m
            for _ in 0..<4 { t = PatchBoard.turned(t) }
            require(t == m && PatchBoard.turned(PatchBoard.turned(m), clockwise: false) == m,
                    "four turns come back round, and a turn back undoes a turn")
        }
        var rng = SplitMix(state: 3)
        for index in 0..<8 {
            let n = PatchBayRules.size(forBoard: index)
            for _ in 0..<60 {
                let tree = PatchBoard.tree(size: n, using: &rng)
                require(tree.isSolved, "the built tree is a solution: every tile reached, no loose ends")
                require(tree.drives.count >= 2, "a board has at least two drives to link")
                var board = tree
                // Scramble by hand from the known solution, as generate does.
                for i in 0..<board.tiles.count { for _ in 0..<Int.random(in: 0...3, using: &rng) { board.turn(i) } }
                for i in 0..<board.tiles.count {
                    require(PatchBoard.portCount(board.tiles[i]) == PatchBoard.portCount(tree.tiles[i]),
                            "scrambling only turns tiles")
                }
                let dealt = PatchBoard.generate(size: n, using: &rng)
                require(!dealt.isSolved && dealt.tiles.count == n * n, "a dealt board is never already solved")
            }
        }
        require(PatchBayRules.size(forBoard: 0) == 4 && PatchBayRules.size(forBoard: 9) == 6, "boards grow to 6 by 6")
    }

    private static func convoyPairs() {
        // Seconds a jump launched at `v` stays above cone height (28 less the
        // 4 pt grace), at 60 fps.
        func timeAbove(_ v: CGFloat) -> CGFloat {
            var lift: CGFloat = 0, vel = v, above: CGFloat = 0
            let dt: CGFloat = 1.0 / 60
            for _ in 0..<120 {
                (lift, vel) = ConvoyTuning.jumpStep(lift: lift, velocity: vel, dt: dt)
                if lift >= 24 { above += dt }
                if lift <= 0 { break }
            }
            return above
        }
        let full = timeAbove(ConvoyTuning.jumpVelocity)
        let tap = timeAbove(ConvoyTuning.minJumpVelocity)
        for speed in [ConvoyTuning.baseSpeed, 400, ConvoyTuning.maxSpeed] {
            let span = ConvoyTuning.pairSpacing(speed: speed) + 22 + 2 * ConvoyTuning.hitHalfWidth
            require(full * speed >= span + 20, "a held jump clears a cone pair at \(speed) pt/s with room to spare")
            require(tap * speed < span, "a tap alone does not clear a cone pair at \(speed) pt/s")
        }
    }
}
