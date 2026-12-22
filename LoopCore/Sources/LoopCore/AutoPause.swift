import Foundation

/// Beslist wanneer de app automatisch pauzeert en hervat. Tijden zijn looptijd (zonder pauzes).
///
/// - Pauze: minder dan 8 m in 10 s, met een verse en nauwkeurige meting **en** een bruikbare snelheid
///   onder 0,8 m/s, al minstens 5 s. Een ontbrekende snelheid is geen bewijs van stilstaan.
/// - De pauze begint op het moment dat je stilviel, niet op het moment dat de app het merkte.
/// - Hervatten: twee metingen na elkaar met een bruikbare snelheid van 1,6 m/s of meer, of duidelijk
///   verder dan de onnauwkeurigheid van de punten.
public struct AutoPause: Sendable {
    static let stillSpeed = 0.8
    static let restartSpeed = 1.6
    static let maxAccuracy = 20.0
    static let window: TimeInterval = 10
    static let minMeters = 8.0
    static let minStill: TimeInterval = 5
    /// Verder dan dit wordt een pauze nooit teruggezet.
    static let maxRewind: TimeInterval = 15

    private var samples: [(t: TimeInterval, d: Double)] = []
    private var last: (fix: GpsFix, t: TimeInterval)?
    private var lastMoving: TimeInterval = 0
    private var pausedAt: GpsFix?
    private var moving = 0
    private var notBefore: TimeInterval = 20

    public init() {}

    /// Een meting tijdens het lopen, met de totale afstand erna.
    public mutating func add(_ fix: GpsFix, elapsed t: TimeInterval, distance: Double) {
        guard fix.hasUsablePosition else { return }
        last = (fix, t)
        samples.append((t, distance))
        if samples.count > 120 { samples.removeFirst(samples.count - 120) }
        if fix.usableSpeed.map({ $0 >= AutoPause.stillSpeed }) ?? true { lastMoving = max(lastMoving, t) }
    }

    /// Sinds wanneer je stilstaat, als er nu gepauzeerd moet worden.
    public func stillSince(now: TimeInterval, distance: Double) -> TimeInterval? {
        guard now >= notBefore, let last, now - last.t < 5, last.fix.accuracy <= AutoPause.maxAccuracy,
              let v = last.fix.usableSpeed, v < AutoPause.stillSpeed,
              now - lastMoving >= AutoPause.minStill,
              let ref = samples.last(where: { $0.t <= now - AutoPause.window }),
              distance - ref.d < AutoPause.minMeters else { return nil }
        return max(lastMoving, now - AutoPause.maxRewind)
    }

    public mutating func paused() {
        pausedAt = last?.fix
        moving = 0
    }

    /// Een meting tijdens de automatische pauze. True = weer vertrokken.
    public mutating func movesAgain(_ fix: GpsFix) -> Bool {
        let fast = fix.usableSpeed.map { $0 >= AutoPause.restartSpeed } ?? false
        let away = fix.hasUsablePosition && (pausedAt.map {
            $0.distance(to: fix) > 15 + $0.accuracy + fix.accuracy
        } ?? false)
        moving = fast || away ? moving + 1 : 0
        return moving >= 2
    }

    /// Verder na eender welke pauze: eerst 15 s niet opnieuw automatisch pauzeren.
    public mutating func resumed(at t: TimeInterval) {
        samples = []
        last = nil
        lastMoving = t
        pausedAt = nil
        moving = 0
        notBefore = max(20, t + 15)
    }
}
