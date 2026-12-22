import XCTest
@testable import LoopCore

final class GpsLogTests: XCTestCase {
    private let v = Track.speed

    private func row(_ t: Double, y: Double = 0, app: Double, accuracy: Double = 6,
                     state: GpsLogRow.State = .running) -> GpsLogRow {
        var r = GpsLogRow(kind: .gps, time: t, received: t + 0.2, elapsed: t, state: state, appDistance: app)
        r.set(Track.fix(t, x: v * t, y: y, accuracy: accuracy), .init(decision: .position, added: v))
        return r
    }

    private func event(_ t: Double, _ text: String, app: Double = 0, state: GpsLogRow.State = .running) -> GpsLogRow {
        var r = GpsLogRow(kind: .event, time: t, received: t, elapsed: t, state: state, appDistance: app)
        r.text = text
        return r
    }

    func testRoundTrip() {
        var gps = row(12.5, app: 34.72)
        gps.pace = 361.5
        gps.paceSource = "gps"
        gps.background = true
        gps.latitude = 51.2194475
        gps.speed = 2.778
        gps.added = 2.5
        gps.longitude = 0
        var steps = GpsLogRow(kind: .pedometer, time: 13, received: 15, elapsed: 13, state: .autoPaused, appDistance: 35)
        steps.stepDistance = 36.2
        steps.steps = 31
        let rows = [event(0, "start"), gps, steps]
        XCTAssertEqual(GpsLog.parse(GpsLog.header + rows.map(GpsLog.line).joined()), rows)
    }

    func testBrokenLastLineIsSkipped() {
        let csv = GpsLog.header + GpsLog.line(row(1, app: 2)) + "gps,2.000,2.2"
        XCTAssertEqual(GpsLog.parse(csv).count, 1)
        XCTAssertEqual(GpsLog.header.split(separator: ",").count, GpsLog.line(event(0, "a, b")).split(separator: ",", omittingEmptySubsequences: false).count)
    }

    /// De sprong van 60 m: snelheid blijft juist, posities en de oude regels lopen op.
    func testComparisonShowsJump() {
        let rows = [event(0, "start")] + (1...600).map { t in
            row(Double(t), y: (100..<120).contains(t) ? 60 : 0, app: v * Double(t), accuracy: 12)
        }
        let c = DistanceComparison(rows: rows)
        XCTAssertEqual(c.total.app, 600 * v, accuracy: 0.1)
        XCTAssertEqual(c.total.speed, 600 * v, accuracy: 0.1)
        XCTAssertGreaterThan(c.total.positions, 600 * v + 100)
        XCTAssertGreaterThan(c.total.previous, 600 * v + 70)
        XCTAssertFalse(c.hasPedometer)
        XCTAssertEqual(c.perKm.count, 2)
        XCTAssertEqual(c.perKm[0].app, 1000, accuracy: 4)
        XCTAssertGreaterThan(c.perKm[0].positions, 1100)
        XCTAssertEqual(c.perKm[1].positions, c.perKm[1].app, accuracy: 4)
    }

    func testComparisonPauseAndGap() {
        var rows = [event(0, "start")] + (1...100).map { row(Double($0), app: v * Double($0)) }
        rows += [event(100, "pauze", app: v * 100, state: .paused)]
        rows += (101...200).map { row(Double($0), app: v * 100, state: .paused) }
        rows += [event(200, "hervat", app: v * 100)]
        rows += (201...220).map { row(Double($0), app: v * Double($0 - 100)) }
        rows += (251...300).map { row(Double($0), app: v * Double($0 - 100)) }
        let c = DistanceComparison(rows: rows)
        XCTAssertEqual(c.total.app, 200 * v, accuracy: 0.1)
        XCTAssertEqual(c.total.positions, 198 * v, accuracy: 1)
        XCTAssertEqual(c.speedGapSeconds, 31, accuracy: 0.1)
        XCTAssertEqual(c.total.speed, 169 * v, accuracy: 1)
    }

    func testStoreLogsAndActiveRun() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LoopCoreTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try RunStore(directory: dir)

        let run = CompletedRun(date: Date(timeIntervalSince1970: 1_800_000_000), distance: 5_000, duration: 1_800)
        XCTAssertNil(store.activeRun())
        try store.saveActiveRun(run)
        XCTAssertEqual(store.activeRun(), run)
        XCTAssertTrue(try store.summaries().isEmpty, "telt nog niet als loop")
        store.deleteActiveRun()
        XCTAssertNil(store.activeRun())

        try store.save(run)
        _ = try store.createGpsLog(id: run.id)
        XCTAssertTrue(store.hasGpsLog(id: run.id))
        try store.deleteRun(id: run.id)
        XCTAssertFalse(store.hasGpsLog(id: run.id))

        for _ in 0..<13 { _ = try store.createGpsLog(id: UUID()) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.gpsLogsDirectory.path).count,
                       RunStore.keepGpsLogs)
    }
}
