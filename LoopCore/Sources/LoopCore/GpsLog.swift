import Foundation

/// Optioneel GPS-logboek (versie 0.10): elke meting tijdens een loop als één regel in een CSV,
/// ook de metingen die niet meetelden. Zo kan elke rekenmethode achteraf op dezelfde loop getest worden.
///
/// Het bestand bevat je volledige route: nooit in de (openbare) repo zetten.
public struct GpsLogRow: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case gps, pedometer = "pasteller", event = "gebeurtenis"
    }

    public enum State: String, Sendable {
        case running = "loopt", paused = "pauze", autoPaused = "autopauze"
    }

    public var kind: Kind
    /// Moment van de meting en van aankomst in de app (seconden sinds 1970).
    public var time: TimeInterval
    public var received: TimeInterval
    /// Looptijd zonder pauzes op het moment van de meting.
    public var elapsed: TimeInterval
    public var state: State
    public var background: Bool
    /// Afstand en tempo (s/km) die de app op dat moment toonde.
    public var appDistance: Double
    public var pace: Double?
    public var paceSource: String?

    // GPS
    public var latitude: Double?
    public var longitude: Double?
    public var accuracy: Double?
    public var speed: Double?
    public var speedAccuracy: Double?
    public var decision: String?
    public var added: Double?

    // Pasteller (totalen sinds de start)
    public var stepDistance: Double?
    public var stepPace: Double?
    public var steps: Int?

    /// Tekst bij een gebeurtenis (start, pauze, hervat, stop).
    public var text: String?

    public init(kind: Kind, time: TimeInterval, received: TimeInterval, elapsed: TimeInterval, state: State,
                background: Bool = false, appDistance: Double, pace: Double? = nil, paceSource: String? = nil) {
        self.kind = kind
        self.time = time
        self.received = received
        self.elapsed = elapsed
        self.state = state
        self.background = background
        self.appDistance = appDistance
        self.pace = pace
        self.paceSource = paceSource
    }

    public var fix: GpsFix? {
        guard kind == .gps, let latitude, let longitude, let accuracy, let speed, let speedAccuracy else { return nil }
        return GpsFix(time: time, latitude: latitude, longitude: longitude, accuracy: accuracy,
                      speed: speed, speedAccuracy: speedAccuracy)
    }

    public mutating func set(_ fix: GpsFix, _ update: DistanceTracker.Update) {
        latitude = fix.latitude
        longitude = fix.longitude
        accuracy = fix.accuracy
        speed = fix.speed
        speedAccuracy = fix.speedAccuracy
        decision = update.decision.rawValue
        added = update.added
    }
}

public enum GpsLog {
    static let columns = ["soort", "tijd", "aankomst", "looptijd", "toestand", "scherm", "afstand_app", "tempo_nu",
                          "tempo_bron", "breedte", "lengte", "nauwkeurigheid", "snelheid", "snelheid_nauwkeurigheid",
                          "beslissing", "meters", "pas_afstand", "pas_tempo", "stappen", "tekst"]

    public static let header = columns.joined(separator: ",") + "\n"

    public static func line(_ r: GpsLogRow) -> String {
        func n(_ x: Double?, _ digits: Int) -> String {
            guard let x, x.isFinite else { return "" }
            return String(format: "%.\(digits)f", x)
        }
        let text = (r.text ?? "").replacingOccurrences(of: ",", with: ";").replacingOccurrences(of: "\n", with: " ")
        return [r.kind.rawValue, n(r.time, 3), n(r.received, 3), n(r.elapsed, 2), r.state.rawValue,
                r.background ? "achtergrond" : "voorgrond", n(r.appDistance, 2), n(r.pace, 1), r.paceSource ?? "",
                n(r.latitude, 7), n(r.longitude, 7), n(r.accuracy, 1), n(r.speed, 3), n(r.speedAccuracy, 3),
                r.decision ?? "", n(r.added, 3), n(r.stepDistance, 2), n(r.stepPace, 1),
                r.steps.map(String.init) ?? "", text].joined(separator: ",") + "\n"
    }

    /// Leest een logboek. Een onvolledige laatste regel (app afgesloten tijdens het schrijven) valt weg.
    public static func parse(_ csv: String) -> [GpsLogRow] {
        csv.split(whereSeparator: \.isNewline).dropFirst().compactMap { line in
            let f = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard f.count == columns.count, let kind = GpsLogRow.Kind(rawValue: f[0]), let time = Double(f[1]),
                  let received = Double(f[2]), let elapsed = Double(f[3]), let state = GpsLogRow.State(rawValue: f[4]),
                  let distance = Double(f[6]) else { return nil }
            var r = GpsLogRow(kind: kind, time: time, received: received, elapsed: elapsed, state: state,
                              background: f[5] == "achtergrond", appDistance: distance, pace: Double(f[7]),
                              paceSource: f[8].isEmpty ? nil : f[8])
            r.latitude = Double(f[9])
            r.longitude = Double(f[10])
            r.accuracy = Double(f[11])
            r.speed = Double(f[12])
            r.speedAccuracy = Double(f[13])
            r.decision = f[14].isEmpty ? nil : f[14]
            r.added = Double(f[15])
            r.stepDistance = Double(f[16])
            r.stepPace = Double(f[17])
            r.steps = Int(f[18])
            r.text = f[19].isEmpty ? nil : f[19]
            return r
        }
    }
}

/// Dezelfde loop, op vijf manieren gemeten.
public struct DistanceComparison: Equatable, Sendable {
    public struct Distances: Equatable, Sendable {
        /// Wat de app telde.
        public var app = 0.0
        /// De regels van versie 0.9 en ouder.
        public var previous = 0.0
        /// Alle bruikbare posities opgeteld, zonder controle.
        public var positions = 0.0
        /// Snelheid × tijd, zonder stukken langer dan 5 s.
        public var speed = 0.0
        /// De pasteller.
        public var pedometer = 0.0
    }

    public private(set) var total = Distances()
    /// Per kilometer van de app (de laatste kan korter zijn).
    public private(set) var perKm: [Distances] = []
    /// Seconden zonder bruikbare snelheid: die ontbreken in `speed`.
    public private(set) var speedGapSeconds: TimeInterval = 0
    public private(set) var hasPedometer = false

    public init(rows: [GpsLogRow]) {
        var previous: GpsFix?, position: GpsFix?, speed: GpsFix?, steps: Double?
        var lastTime: TimeInterval?

        for r in rows {
            var add = Distances()
            add.app = max(0, r.appDistance - total.app)

            guard r.state == .running else {
                // Tijdens een pauze telt niets, en erna begint alles opnieuw.
                previous = nil
                position = nil
                speed = nil
                lastTime = nil
                if let s = r.stepDistance { steps = s }
                apply(add)
                continue
            }
            if r.kind == .event, lastTime == nil { lastTime = r.time }

            if let s = r.stepDistance {
                hasPedometer = true
                add.pedometer = max(0, s - (steps ?? 0))
                steps = s
            }
            if let fix = r.fix {
                if fix.hasUsablePosition {
                    if let p = position, fix.time > p.time { add.positions = p.distance(to: fix) }
                    if position.map({ fix.time > $0.time }) ?? true { position = fix }

                    if let p = previous {
                        var d = p.distance(to: fix)
                        let dt = max(fix.time - p.time, 0.5)
                        if d / dt < 12 {
                            if fix.accuracy > 15, dt <= 5, let v = fix.usableSpeed { d = min(d, v * dt * 1.2) }
                            add.previous = d
                            previous = fix
                        }
                    } else {
                        previous = fix
                    }
                }
                if let v = fix.usableSpeed, fix.time > (lastTime ?? -.infinity) {
                    let dt = lastTime.map { fix.time - $0 } ?? 0
                    if dt <= DistanceTracker.gapSeconds {
                        add.speed = ((speed?.speed ?? v) + v) / 2 * dt
                    } else {
                        speedGapSeconds += dt
                    }
                    speed = fix
                    lastTime = fix.time
                }
            }
            apply(add)
        }
        if perKm.last == Distances() { perKm.removeLast() }
    }

    private mutating func apply(_ a: Distances) {
        let km = Int(total.app / 1000)
        while perKm.count <= km { perKm.append(Distances()) }
        for path in [\Distances.app, \.previous, \.positions, \.speed, \.pedometer] {
            total[keyPath: path] += a[keyPath: path]
            perKm[km][keyPath: path] += a[keyPath: path]
        }
    }
}
