import XCTest
@testable import LoopCore

/// Een loper die rechtdoor loopt aan 6:00 per km, met GPS-metingen die je per seconde kan verstoren.
enum Track {
    static let speed = 1000.0 / 360
    static let mPerLat = RouteGeometry.earthRadius * .pi / 180

    /// `x` = meters vooruit, `y` = meters opzij.
    static func fix(_ t: Double, x: Double, y: Double = 0, accuracy: Double = 6,
                    speed: Double = Track.speed, speedAccuracy: Double = 0.4) -> GpsFix {
        GpsFix(time: t, latitude: x / mPerLat, longitude: y / mPerLat, accuracy: accuracy,
               speed: speed, speedAccuracy: speedAccuracy)
    }

    /// Eén meting per seconde. `change` past de meting aan, of geeft nil als er geen binnenkomt.
    static func run(seconds: Int, tracker: DistanceTracker? = nil, pedometer: Bool = false,
                    change: (Int, GpsFix) -> GpsFix? = { _, f in f }) -> DistanceTracker {
        var d = tracker ?? {
            var n = DistanceTracker()
            n.start(at: 0, from: fix(0, x: 0))
            return n
        }()
        for t in 1...seconds {
            if let f = change(t, fix(Double(t), x: speed * Double(t))) { _ = d.add(f) }
            if pedometer, t % 3 == 0 { d.addPedometer(total: speed * Double(t), at: Double(t)) }
        }
        return d
    }
}

/// De afstand bij slecht signaal, gaten en pauzes (22 dec 2026).
final class DistanceTrackerTests: XCTestCase {
    private let v = Track.speed

    func testGoodSignal() {
        XCTAssertEqual(Track.run(seconds: 200).distance, 200 * v, accuracy: 0.5)
    }

    /// 60 m opzij terwijl iOS ±12 m meldt. Versie 0.9: 647 m.
    func testJumpIsNotCountedLater() {
        let d = Track.run(seconds: 200) { t, f in
            (100..<120).contains(t) ? Track.fix(f.time, x: self.v * f.time, y: 60, accuracy: 12) : f
        }
        XCTAssertEqual(d.distance, 200 * v, accuracy: 3)
    }

    /// Zwak signaal, 25 m opzij, en terug naar goed signaal. Versie 0.9: 575 m.
    func testWeakSignalAndRecovery() {
        let d = Track.run(seconds: 200) { t, f in
            (100..<120).contains(t) ? Track.fix(f.time, x: self.v * f.time, y: 25, accuracy: 25) : f
        }
        XCTAssertEqual(d.distance, 200 * v, accuracy: 3)
    }

    /// Posities die blijven hangen en daarna inhalen: de meters mogen niet verdwijnen.
    func testLaggingPositionsMayCatchUp() {
        let d = Track.run(seconds: 200) { t, f in
            (100..<112).contains(t) ? Track.fix(f.time, x: self.v * 99) : f
        }
        XCTAssertEqual(d.distance, 200 * v, accuracy: 3)
    }

    func testBadStartPointIsNotUsed() {
        var d = DistanceTracker()
        d.start(at: 0, from: Track.fix(0, x: 0, y: 30, accuracy: 28))
        XCTAssertEqual(Track.run(seconds: 100, tracker: d).distance, 100 * v, accuracy: 1)

        d = DistanceTracker()
        d.start(at: 0, from: Track.fix(-60, x: 0, y: 30))
        XCTAssertEqual(Track.run(seconds: 100, tracker: d).distance, 100 * v, accuracy: 1, "punt van een minuut oud")
    }

    /// Geen bruikbare positie, wel snelheid: de afstand loopt door, ook in een bocht.
    func testSpeedCarriesOnWithoutPosition() {
        var halfway = 0.0
        var d = DistanceTracker()
        d.start(at: 0, from: Track.fix(0, x: 0))
        for t in 1...200 {
            let corner = v * 100
            let x = min(v * Double(t), corner), y = max(0, v * Double(t) - corner)
            _ = d.add(Track.fix(Double(t), x: x, y: y, accuracy: (70..<130).contains(t) ? 60 : 6))
            if t == 100 { halfway = d.distance }
        }
        XCTAssertEqual(halfway, 100 * v, accuracy: 1)
        XCTAssertEqual(d.distance, 200 * v, accuracy: 1)
    }

    /// Helemaal geen GPS: na 5 s neemt de pasteller over, en niets telt dubbel.
    func testPedometerFillsGap() {
        let live = Track.run(seconds: 150, pedometer: true) { t, f in t >= 100 ? nil : f }
        XCTAssertEqual(live.distance, 150 * v, accuracy: 1, "loopt door tijdens het gat")
        let d = Track.run(seconds: 200, pedometer: true) { t, f in (100..<160).contains(t) ? nil : f }
        XCTAssertEqual(d.distance, 200 * v, accuracy: 2)
    }

    func testPedometerIgnoredWithGoodGps() {
        var d = DistanceTracker()
        d.start(at: 0, from: Track.fix(0, x: 0))
        for t in 1...100 {
            _ = d.add(Track.fix(Double(t), x: v * Double(t)))
            XCTAssertEqual(d.addPedometer(total: 5 * Double(t), at: Double(t)), 0)
        }
        XCTAssertEqual(d.distance, 100 * v, accuracy: 0.5)
    }

    /// Zonder pasteller en zonder snelheid blijft de rechte lijn over, met een grens.
    func testGapWithoutAnything() {
        let d = Track.run(seconds: 200) { t, f in (100..<160).contains(t) ? nil : f }
        XCTAssertEqual(d.distance, 200 * v, accuracy: 1)
        let far = Track.run(seconds: 110) { t, f in
            t < 100 ? f : (t == 110 ? Track.fix(110, x: 5_000) : nil)
        }
        XCTAssertLessThanOrEqual(far.distance, 99 * v + 11 * DistanceTracker.maxRunSpeed + 0.1)
    }

    /// Een groepje dat te laat binnenkomt telt gewoon mee, op de tijd van de metingen zelf.
    func testOldOrDoubleFixesCountOnce() {
        var d = Track.run(seconds: 100)
        let before = d.distance
        XCTAssertEqual(d.add(Track.fix(90, x: 0)).decision, .outdated)
        XCTAssertEqual(d.add(Track.fix(100, x: v * 100)).decision, .outdated)
        XCTAssertEqual(d.distance, before)
    }

    func testPauseDoesNotCount() {
        var d = Track.run(seconds: 100)
        d.pause()
        XCTAssertEqual(d.add(Track.fix(110, x: v * 110)).decision, .paused)
        // 200 m verder gewandeld en daar hervat.
        d.start(at: 300)
        XCTAssertEqual(d.add(Track.fix(299, x: v * 100 + 199)).decision, .outdated)
        for t in 1...50 { _ = d.add(Track.fix(300 + Double(t), x: v * 100 + 200 + v * Double(t))) }
        XCTAssertEqual(d.distance, 150 * v, accuracy: 1)
    }

    /// Stappen tijdens een pauze tellen niet mee als de GPS erna wegblijft.
    func testPedometerStepsDuringPause() {
        var d = Track.run(seconds: 99, pedometer: true)
        let total = v * 99
        d.pause()
        d.addPedometer(total: total + 200, at: 299)
        d.start(at: 300)
        for t in stride(from: 303.0, through: 330, by: 3) { d.addPedometer(total: total + 200 + v * (t - 300), at: t) }
        XCTAssertEqual(d.distance, 129 * v, accuracy: 3)
    }

    func testWithoutSpeedPositionsStillCount() {
        let d = Track.run(seconds: 200) { t, f in
            Track.fix(f.time, x: self.v * f.time, y: t == 100 ? 80 : 0, speed: -1, speedAccuracy: -1)
        }
        XCTAssertEqual(d.distance, 200 * v, accuracy: 6)
    }
}

final class AutoPauseTests: XCTestCase {
    private let v = Track.speed

    /// Loopt tot 100 s; daarna bepaalt `after` de meting. Geeft het moment van de pauze en vanaf wanneer ze telt.
    private func pause(after: (Double) -> GpsFix) -> (at: Int, since: TimeInterval)? {
        var a = AutoPause()
        var d = 0.0
        for t in 1...160 {
            let time = Double(t)
            if t <= 100 { d += v }
            a.add(t <= 100 ? Track.fix(time, x: v * time) : after(time), elapsed: time, distance: d)
            if let s = a.stillSince(now: time, distance: d) { return (t, s) }
        }
        return nil
    }

    func testPauseStartsWhenYouStopped() throws {
        let p = try XCTUnwrap(pause { Track.fix($0, x: 100 * self.v, speed: 0) })
        XCTAssertLessThanOrEqual(p.at, 110)
        XCTAssertEqual(p.since, 100, accuracy: 1)
    }

    /// Versie 0.9 pauzeerde hier na 8 s, terwijl je gewoon liep.
    func testMissingSpeedIsNotStandingStill() {
        XCTAssertNil(pause { Track.fix($0, x: 100 * self.v, accuracy: 15, speed: -1, speedAccuracy: -1) })
        XCTAssertNil(pause { Track.fix($0, x: 100 * self.v, accuracy: 15) })
    }

    func testResume() {
        var a = AutoPause()
        a.add(Track.fix(0, x: 0), elapsed: 0, distance: 0)
        a.paused()
        // Verschuiving bij zwak signaal en een onbetrouwbare snelheid: blijven staan.
        for t in 1...10 {
            XCTAssertFalse(a.movesAgain(Track.fix(Double(t), x: 25, accuracy: 28, speed: 3, speedAccuracy: 4)))
        }
        XCTAssertFalse(a.movesAgain(Track.fix(11, x: 2)))
        XCTAssertTrue(a.movesAgain(Track.fix(12, x: 5)))
    }

    func testResumeOnDistanceAlone() {
        var a = AutoPause()
        a.add(Track.fix(0, x: 0), elapsed: 0, distance: 0)
        a.paused()
        XCTAssertFalse(a.movesAgain(Track.fix(20, x: 40, speed: -1)))
        XCTAssertTrue(a.movesAgain(Track.fix(21, x: 41, speed: -1)))
    }

    func testNoNewPauseRightAfterResume() {
        var a = AutoPause()
        a.resumed(at: 100)
        for t in 101...114 {
            a.add(Track.fix(Double(t), x: 0, speed: 0), elapsed: Double(t), distance: 0)
            XCTAssertNil(a.stillSince(now: Double(t), distance: 0))
        }
    }
}

/// Tijden per kilometer en blok rond een GPS-gat, en de klok terugzetten.
final class EngineGapTests: XCTestCase {
    func testKmTimeAfterGap() throws {
        var e = WorkoutEngine(freeRunWith: EngineSettings())
        _ = e.start()
        for t in 1...330 { _ = e.update(elapsed: Double(t), distance: Track.speed * Double(t), pace: 360) }
        for t in 331...389 { _ = e.update(elapsed: Double(t), distance: Track.speed * 330, pace: nil) }
        _ = e.update(elapsed: 390, distance: Track.speed * 390, pace: 360, since: 330)
        XCTAssertEqual(try XCTUnwrap(e.splits.first).duration, 360, accuracy: 0.5)
    }

    func testRewindStaysInsideBlockAndKm() {
        var e = WorkoutEngine(freeRunWith: EngineSettings())
        _ = e.start()
        for t in 1...365 { _ = e.update(elapsed: Double(t), distance: Track.speed * Double(t), pace: 360) }
        XCTAssertEqual(e.rewind(to: 363), 363, accuracy: 0.001)
        XCTAssertEqual(e.rewind(to: 350), 360, accuracy: 0.01, "niet voor het begin van de lopende km")
        XCTAssertEqual(e.rewind(to: 400), 360, accuracy: 0.01, "nooit vooruit")
    }
}
