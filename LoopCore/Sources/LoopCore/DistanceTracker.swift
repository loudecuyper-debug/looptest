import Foundation

/// Eén GPS-meting, los van CoreLocation. Tijden zijn seconden op eender welke klok, zolang ze overal dezelfde is.
public struct GpsFix: Equatable, Sendable {
    public var time: TimeInterval
    public var latitude: Double
    public var longitude: Double
    /// Nauwkeurigheid van de positie in meter, negatief = ongeldig.
    public var accuracy: Double
    /// Snelheid in m/s, negatief = geen.
    public var speed: Double
    /// Nauwkeurigheid van de snelheid in m/s, negatief = ongeldig.
    public var speedAccuracy: Double

    public init(time: TimeInterval, latitude: Double, longitude: Double, accuracy: Double,
                speed: Double, speedAccuracy: Double) {
        self.time = time
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
        self.speed = speed
        self.speedAccuracy = speedAccuracy
    }

    /// De snelheid, als ze bruikbaar is (zelfde grens als `LivePace`).
    public var usableSpeed: Double? {
        LivePace.isUsable(speed: speed, speedAccuracy: speedAccuracy) ? speed : nil
    }

    public var hasUsablePosition: Bool {
        accuracy >= 0 && accuracy <= DistanceTracker.maxAccuracy
    }

    func distance(to other: GpsFix) -> Double {
        RouteGeometry.distance(latitude, longitude, other.latitude, other.longitude)
    }
}

/// De totale afstand tijdens het lopen (versie 0.10, 22 dec 2026).
///
/// Bij goed signaal telt de afstand tussen twee posities, zoals voorheen. Waar posities niet te
/// vertrouwen zijn, springt iets anders in:
/// - **zwak signaal** (±15 m of slechter, voor of na het stuk): snelheid × tijd;
/// - **sprong** die niet bij de snelheid past: snelheid × tijd, en het nieuwe punt wordt het vertrekpunt.
///   Haalt de positie enkel een achterstand in, dan telt ze wel mee;
/// - **geen bruikbare positie**: snelheid × tijd, en na 5 s zonder meting de pasteller;
/// - **gat zonder iets**: de rechte lijn tussen de punten ervoor en erna.
///
/// `accountedUntil` zegt tot welk moment de afstand bijgewerkt is. Elk moment telt maar één keer.
public struct DistanceTracker: Sendable {
    /// Wat er met een meting gebeurde (komt in het GPS-logboek).
    public enum Decision: String, CaseIterable, Sendable {
        /// Afstand tussen twee posities.
        case position = "positie"
        /// Eerste bruikbare punt: enkel een vertrekpunt.
        case anchor = "vertrekpunt"
        /// Snelheid × tijd, omdat de positie te zwak is.
        case speed = "snelheid"
        /// Verspringende positie, vervangen door snelheid × tijd.
        case jump = "sprong"
        /// Stuk na een gat, via pasteller of rechte lijn.
        case gap = "gat"
        /// Geen bruikbare positie en geen bruikbare snelheid.
        case unusable = "onbruikbaar"
        /// Moment dat al meegeteld is, of van voor de start of het hervatten.
        case outdated = "te oud"
        case paused = "pauze"
    }

    public struct Update: Equatable, Sendable {
        public var decision: Decision
        public var added: Double
    }

    /// Slechtere posities worden niet gebruikt.
    public static let maxAccuracy = 30.0
    /// Slechter dan dit is zwak: dan telt de snelheid in plaats van de positie.
    public static let weakAccuracy = 15.0
    /// Langer zonder meting is een gat.
    public static let gapSeconds: TimeInterval = 5
    /// Sneller loopt niemand hier (29 km/u): grens als er geen snelheid of pasteller is.
    public static let maxRunSpeed = 8.0
    /// Speling voor gewone ruis voor een stuk als sprong telt.
    static let jumpSlack = 5.0
    static let maxBacklog = 100.0

    public private(set) var distance: Double = 0
    public private(set) var accountedUntil: TimeInterval?

    /// Is er een punt om de volgende positie mee te vergelijken?
    public var hasAnchor: Bool { anchor != nil }

    private var running = false
    /// Laatste betrouwbare vertrekpunt. Nil zodra er sindsdien langs een andere weg bijgeteld is.
    private var anchor: GpsFix?
    private var lastSpeed: (time: TimeInterval, value: Double)?
    /// Hoeveel de posities achterlopen op de snelheid: dat mogen ze later nog inhalen.
    private var backlog: Double = 0
    /// De pasteller telt nu mee, tot er weer een bruikbare GPS-meting is.
    private var onSteps = false
    private var steps: [(time: TimeInterval, total: Double)] = []

    public init() {}

    // MARK: - Bediening

    /// Start, of verder na een pauze. `from` is het laatste punt van het aftellen; het telt enkel als het vers en nauwkeurig is.
    public mutating func start(at time: TimeInterval, from fix: GpsFix? = nil) {
        if steps.isEmpty { steps = [(time, 0)] }
        running = true
        accountedUntil = time
        backlog = 0
        lastSpeed = nil
        anchor = nil
        onSteps = false
        if let fix, fix.accuracy >= 0, fix.accuracy <= DistanceTracker.weakAccuracy, abs(time - fix.time) <= 3 {
            anchor = fix
            anchor?.time = time
        }
    }

    /// Pauze: wat nu nog binnenkomt telt niet mee.
    public mutating func pause() {
        running = false
    }

    // MARK: - Metingen

    public mutating func add(_ fix: GpsFix) -> Update {
        guard running, let from = accountedUntil else { return Update(decision: .paused, added: 0) }
        let dt = fix.time - from
        guard dt > 0 else { return Update(decision: .outdated, added: 0) }
        let speed = averageSpeed(with: fix)

        guard fix.hasUsablePosition else {
            guard let speed, dt <= DistanceTracker.gapSeconds else { return Update(decision: .unusable, added: 0) }
            return bridge(.speed, speed * dt, to: fix, anchor: nil)
        }
        if dt > DistanceTracker.gapSeconds { return closeGap(to: fix, from: from, dt: dt) }

        guard let last = anchor else {
            // Eerste goede positie na de start, een pauze of een stuk zonder posities.
            guard let v = speed ?? fallbackSpeed(at: fix.time) else {
                return bridge(.anchor, 0, to: fix, anchor: fix)
            }
            return bridge(.speed, v * dt, to: fix, anchor: fix)
        }

        let d = last.distance(to: fix)
        let weak = max(last.accuracy, fix.accuracy) > DistanceTracker.weakAccuracy
        if let speed {
            if weak { return bridge(.speed, speed * dt, to: fix, anchor: fix) }
            if d > speed * dt * 1.2 + DistanceTracker.jumpSlack + backlog {
                return bridge(.jump, speed * dt, to: fix, anchor: fix)
            }
            backlog = min(max(backlog + speed * dt - d, 0), DistanceTracker.maxBacklog)
            return count(.position, d, to: fix, anchor: fix)
        }
        // Geen bruikbare snelheid: de positie telt, tenzij ze verder springt dan je kon lopen.
        if let v = fallbackSpeed(at: fix.time) {
            let limit = v * dt * 1.2 + (weak ? 0 : DistanceTracker.jumpSlack + backlog)
            return d > limit ? bridge(.jump, v * dt, to: fix, anchor: fix) : count(.position, d, to: fix, anchor: fix)
        }
        if d > DistanceTracker.maxRunSpeed * dt { return bridge(.jump, 0, to: fix, anchor: fix) }
        return count(.position, d, to: fix, anchor: fix)
    }

    /// Totale afstand van de pasteller sinds de start. Telt enkel mee als er al langer dan 5 s niets anders is.
    /// Geeft de bijgetelde meters terug.
    @discardableResult
    public mutating func addPedometer(total: Double, at time: TimeInterval) -> Double {
        guard total.isFinite, let last = steps.last ?? Optional((time: time, total: 0)),
              time > last.time, total >= last.total else { return 0 }
        steps.append((time, total))
        if steps.count > 1_000 { steps.removeFirst(steps.count - 1_000) }
        guard running, let from = accountedUntil,
              time - from > (onSteps ? 0 : DistanceTracker.gapSeconds),
              let added = pedometerDistance(from: from, to: time) else { return 0 }
        distance += added
        accountedUntil = time
        anchor = nil
        backlog = 0
        onSteps = true
        return added
    }

    // MARK: - Intern

    private mutating func count(_ decision: Decision, _ d: Double, to fix: GpsFix, anchor new: GpsFix?) -> Update {
        distance += d
        accountedUntil = fix.time
        onSteps = false
        anchor = new
        if let v = fix.usableSpeed { lastSpeed = (fix.time, v) }
        return Update(decision: decision, added: d)
    }

    /// Zoals `count`, maar niet op posities gebaseerd: een oude achterstand vervalt.
    private mutating func bridge(_ decision: Decision, _ d: Double, to fix: GpsFix, anchor new: GpsFix?) -> Update {
        backlog = 0
        return count(decision, d, to: fix, anchor: new)
    }

    private mutating func closeGap(to fix: GpsFix, from: TimeInterval, dt: TimeInterval) -> Update {
        // De rechte lijn is het minimum, op de onnauwkeurigheid van beide punten na.
        let straight = anchor.map { (d: $0.distance(to: fix), slack: $0.accuracy + fix.accuracy) }
        let possible = DistanceTracker.maxRunSpeed * dt
        if let walked = pedometerDistance(from: from, to: fix.time) {
            let minimum = straight.map { $0.d - $0.slack } ?? 0
            return bridge(.gap, minimum <= possible ? max(walked, minimum) : walked, to: fix, anchor: fix)
        }
        guard let straight else { return bridge(.anchor, 0, to: fix, anchor: fix) }
        return bridge(.gap, min(straight.d, possible), to: fix, anchor: fix)
    }

    /// Gemiddelde van de vorige en de nieuwe snelheid, nil zonder bruikbare nieuwe.
    private func averageSpeed(with fix: GpsFix) -> Double? {
        guard let new = fix.usableSpeed else { return nil }
        guard let last = lastSpeed, fix.time - last.time <= DistanceTracker.gapSeconds else { return new }
        return (last.value + new) / 2
    }

    /// Snelheid als de GPS er geen geeft: pasteller van de laatste seconden, anders de laatste GPS-snelheid (max 10 s oud).
    private func fallbackSpeed(at time: TimeInterval) -> Double? {
        if let last = steps.last, time - last.time <= 6,
           let first = steps.last(where: { $0.time <= last.time - 5 }), last.time - first.time <= 20 {
            return (last.total - first.total) / (last.time - first.time)
        }
        guard let last = lastSpeed, time - last.time <= 10 else { return nil }
        return last.value
    }

    /// Meters volgens de pasteller tussen twee momenten. Nil als hij het einde (op 10 s na) niet dekt.
    private func pedometerDistance(from a: TimeInterval, to b: TimeInterval) -> Double? {
        guard steps.count > 1, let first = steps.first, let last = steps.last, a >= first.time, a < last.time else { return nil }
        if b <= last.time { return max(0, total(at: b) - total(at: a)) }
        guard b - last.time <= 10 else { return nil }
        let known = max(0, last.total - total(at: a))
        return known + known / (last.time - a) * (b - last.time)
    }

    private func total(at time: TimeInterval) -> Double {
        guard let i = steps.lastIndex(where: { $0.time <= time }) else { return steps.first?.total ?? 0 }
        guard i + 1 < steps.count else { return steps[i].total }
        let (a, b) = (steps[i], steps[i + 1])
        return a.total + (time - a.time) / (b.time - a.time) * (b.total - a.total)
    }
}
