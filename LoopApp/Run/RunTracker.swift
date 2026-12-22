import Foundation
import CoreLocation
import CoreMotion
import UIKit
import Combine
import ActivityKit
import LoopCore

/// Het echte lopen: GPS, klok, stem, kadans en Live Activity rond de `WorkoutEngine` uit LoopCore.
/// De rekenregels voor afstand en autopauze staan in LoopCore (`DistanceTracker`, `AutoPause`), met tests.
/// Gebouwd op de proof of concept (Diagnose, getest op 18 okt, verwijderd op 20 okt).
final class RunTracker: NSObject, ObservableObject, CLLocationManagerDelegate {
    enum Phase { case countdown, running, finished }

    // Scherm
    @Published private(set) var phase: Phase = .countdown
    @Published private(set) var countdownLeft = 10
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var distance: Double = 0
    @Published private(set) var currentPace: Double?
    @Published private(set) var paused = false
    /// Gepauzeerd door stilstaan (automatisch pauzeren), hervat vanzelf zodra je weer loopt.
    @Published private(set) var autoPaused = false
    @Published private(set) var gpsAccuracy: Double?
    @Published private(set) var authProblem: String?
    @Published private(set) var route: [CLLocationCoordinate2D] = []
    @Published private(set) var cadence: Double?
    /// Klaar om te bewaren na afloop.
    @Published private(set) var result: CompletedRun?

    let workout: PlannedWorkout?
    let planDay: PlanDay?
    private(set) var engine: WorkoutEngine

    var title: String { workout?.title ?? "Vrij lopen" }

    // Intern
    private let manager = CLLocationManager()
    private var bgActivity: CLBackgroundActivitySession?
    private let speaker: Speaker
    private let pedometer = CMPedometer()
    private var startDate: Date?
    private var realStart: Date?
    private var pausedAt: Date?
    private var timer: Timer?
    /// Laatste goede punt van het aftellen, als vertrekpunt.
    private var warmupFix: GpsFix?
    /// Totale afstand: posities, snelheid en pasteller (22 dec, zie LoopCore).
    private var tracker = DistanceTracker()
    /// Tempo "nu": Doppler-snelheid, anders even vasthouden, anders de pasteller (22 okt, zie LoopCore).
    private var livePace = LivePace()
    private var track = RouteTrack()
    private var steps: Int?
    private var activity: Activity<RunActivityAttributes>?
    private var lastActivityUpdate = Date.distantPast

    // Tussentijds bewaren en GPS-logboek (22 dec)
    private let runID = UUID()
    private let recorder: RunRecorder
    private var lastDraft = Date.distantPast

    // Signalen (20 okt)
    private let mode = CueMode.current
    /// Laatst gespeelde aftelseconde, per blok (blokindex × 10 + seconde).
    private var lastCountdownKey: Int?
    /// Wanneer de laatste tempowaarschuwing klonk, om "weer op tempo" te melden.
    private var warnedAt: TimeInterval?
    private var onPaceSince: TimeInterval?

    // Automatisch pauzeren (20 okt, schakelaar in Instellingen)
    private let autoPauseOn = CueSettings.autoPauseEnabled
    private var autoPause = AutoPause()

    init(workout: PlannedWorkout?, planDay: PlanDay?, zones: PaceZones?) {
        self.workout = workout
        self.planDay = planDay
        if let workout, let zones {
            engine = WorkoutEngine(workout: workout, zones: zones, settings: CueSettings.engineSettings)
        } else {
            engine = WorkoutEngine(freeRunWith: CueSettings.engineSettings)
        }
        let voice = Speaker(duck: CueSettings.duckMusic)
        voice.rateFactor = CueSettings.currentRateFactor
        speaker = voice
        recorder = RunRecorder(id: runID, logging: CueSettings.gpsLogEnabled)
        super.init()
        manager.delegate = self
        manager.activityType = .fitness
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
    }

    deinit {
        timer?.invalidate()
    }

    // MARK: - Status voor het scherm

    var currentLabel: String {
        if engine.isFreeRun { return "VRIJ LOPEN" }
        return engine.currentStep.map { displayLabel($0) } ?? "KLAAR"
    }

    var nextText: String? {
        guard let next = engine.nextStep else { return nil }
        return "Daarna: \(displayLabel(next).lowercased()) · \(lengthText(next.step.length))"
    }

    /// Label van een blok, met het type in plaats van "SNEL" (bv. "INTERVAL · 3 VAN 5").
    func displayLabel(_ s: EngineStep) -> String {
        let base = engine.label(for: s)
        guard s.kind == .work, base.hasPrefix("SNEL"), let type = workout?.type,
              [.interval, .fartlek, .tempo, .progression].contains(type) else { return base }
        return type.label + String(base.dropFirst(4))
    }

    /// Rustig blok (inlopen, uitlopen, herstel, rustig): andere kleur en andere tempometer.
    func isEasy(_ s: EngineStep) -> Bool {
        s.isEasy || s.kind == .warmup || s.kind == .cooldown || s.kind == .recovery
    }

    /// Kleur van een blok als hex.
    func hex(for s: EngineStep?) -> UInt32 {
        guard let s else { return engine.isFreeRun ? 0xFF7A1A : (workout?.type.hex ?? 0xFF7A1A) }
        return isEasy(s) ? 0x4CC38A : (workout?.type.hex ?? 0xFF7A1A)
    }

    // MARK: - Cijfers voor het loopscherm

    /// Gemiddeld tempo in het huidige blok.
    var blockPace: Double? {
        Format.pace(duration: elapsed - engine.stepStartElapsed, distance: distance - engine.stepStartDistance)
    }

    /// Gemiddeld tempo van de hele loop.
    var averagePace: Double? { Format.pace(duration: elapsed, distance: distance) }

    /// Het lopende (nog niet volle) kilometerstuk.
    var currentKm: (number: Int, distance: Double, pace: Double?) {
        let d = engine.splits.reduce(0.0) { $0 + $1.distance }
        let t = engine.splits.reduce(0.0) { $0 + $1.duration }
        return (engine.splits.count + 1, max(0, distance - d), Format.pace(duration: elapsed - t, distance: distance - d))
    }

    /// Tijdrit over een vaste afstand: voor (negatief) of achter op schema, doeltijd en verwachte eindtijd.
    var schedule: (offset: TimeInterval, goal: TimeInterval, projected: TimeInterval)? {
        guard engine.workoutType == .test, let s = engine.currentStep, s.kind == .work,
              case .distance(let len) = s.step.length else { return nil }
        let d = distance - engine.stepStartDistance
        let t = elapsed - engine.stepStartElapsed
        let goal = s.targetPace * len / 1000
        let projected = d >= 100 ? t / d * len : goal
        return (t - s.targetPace * d / 1000, goal, projected)
    }

    /// Eén stuk van de overzichtsbalk.
    struct Segment: Identifiable {
        let id: Int
        let weight: Double
        let hex: UInt32
        let done: Bool
        let current: Bool
        /// Hoe ver dit blok gevorderd is (0 tot 1), op afstand of tijd naargelang het blok.
        let progress: Double
    }

    /// Alle blokken van de workout, breedte naar geschatte duur.
    var overview: [Segment] {
        engine.steps.enumerated().map { i, s in
            let w: Double
            switch s.step.length {
            case .time(let t): w = t
            case .distance(let m): w = m / 1000 * s.targetPace
            }
            let done = i < engine.currentIndex || engine.isFinished
            let current = i == engine.currentIndex && !engine.isFinished
            return Segment(id: i, weight: max(w, 1), hex: hex(for: s), done: done, current: current,
                           progress: done ? 1 : (current ? stepProgress : 0))
        }
    }

    var remaining: StepRemaining? { engine.remaining(elapsed: elapsed, distance: distance) }
    var stepProgress: Double { engine.progress(elapsed: elapsed, distance: distance) }
    var paceStatus: PaceStatus { engine.paceStatus(currentPace) }
    var targetRange: PaceRange? { engine.currentStep?.range }
    var currentStepIsEasy: Bool { engine.currentStep.map { $0.isEasy || $0.kind == .warmup || $0.kind == .cooldown || $0.kind == .recovery } ?? true }
    var canSkip: Bool { phase == .running && !paused && !engine.isFreeRun && engine.currentStep != nil }

    // MARK: - Bediening

    func begin() {
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        bgActivity = CLBackgroundActivitySession()
        manager.startUpdatingLocation()

        phase = .countdown
        countdownLeft = 10
        if mode.usesVoice { speaker.speak("Start over 10 seconden.") }
        startTimer()
        RunControlCenter.handler = { [weak self] control in self?.handle(control) }
        startActivity()
    }

    func pause() {
        pause(auto: false)
    }

    private func pause(auto: Bool) {
        guard phase == .running, !paused else { return }
        elapsed = currentElapsed()
        pausedAt = Date()
        paused = true
        autoPaused = auto
        tracker.pause()
        autoPause.paused()
        recorder.event(auto ? "autopauze" : "pauze", row(.event, at: Date()))
        announce(auto ? "Automatisch gepauzeerd." : "Gepauzeerd.", signal: .pauze)
        updateActivity(force: true)
    }

    func resume() {
        guard phase == .running, paused, let p = pausedAt, let s = startDate else { return }
        startDate = s.addingTimeInterval(Date().timeIntervalSince(p))
        pausedAt = nil
        paused = false
        autoPaused = false
        let now = Date()
        autoPause.resumed(at: currentElapsed())
        tracker.start(at: now.timeIntervalSince1970)   // stuk tijdens de pauze telt niet mee
        livePace.reset()     // tempo opnieuw opbouwen na stilstaan
        recorder.event("hervat", row(.event, at: now))
        announce("Verder.", signal: .hervat)
        update()
        updateActivity(force: true)
    }

    func skip() {
        guard canSkip else { return }
        let now = currentElapsed()
        elapsed = now
        let out = engine.skipStep(elapsed: now, distance: distance)
        apply(out)
        if !out.finished { updateActivity(force: true) }
    }

    /// Te kort om te bewaren: minder dan 100 m en minder dan 3 minuten
    /// (bv. per ongeluk gestart). Een lange loop zonder GPS blijft wel bewaard.
    var tooShortToSave: Bool {
        phase == .running && distance < 100 && currentElapsed() < 180
    }

    /// Stoppen. Tijdens het aftellen en bij een te korte loop wordt er niets bewaard.
    func stop() {
        switch phase {
        case .countdown:
            cancelCountdown()
        case .running where tooShortToSave:
            cancelCountdown()
        case .running:
            let now = currentElapsed()
            elapsed = now
            let out = engine.stop(elapsed: now, distance: distance)
            apply(out)
        case .finished:
            break
        }
    }

    /// Alles afsluiten zonder te bewaren (aftellen geannuleerd of te korte loop).
    func cancelCountdown() {
        timer?.invalidate()
        timer = nil
        stopSensors()
        speaker.stopAll()
        endActivity(immediately: true)
        RunControlCenter.handler = nil
        recorder.discard()
        result = nil
        phase = .finished
    }

    private func handle(_ control: RunControl) {
        switch control {
        case .pause: pause()
        case .resume: resume()
        case .skip: skip()
        case .stop: stop()
        }
    }

    // MARK: - Klok

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        switch phase {
        case .countdown:
            countdownLeft -= 1
            if countdownLeft == 3, mode.usesVoice { speaker.speak("3, 2, 1") }
            if (1...3).contains(countdownLeft), mode.usesSignals { speaker.play(.aftel) }
            if countdownLeft <= 0 { beginRunning() }
        case .running:
            if !paused { update() }
        case .finished:
            break
        }
    }

    private func beginRunning() {
        let now = Date()
        startDate = now
        realStart = now
        phase = .running
        livePace.reset()
        tracker.start(at: now.timeIntervalSince1970, from: warmupFix)
        if let fix = warmupFix, tracker.hasAnchor { record(fix, at: 0) }
        recorder.start()
        recorder.event("start", row(.event, at: now))
        engine.start().forEach { handle($0) }
        startPedometer(from: now)
        update()
        updateActivity(force: true)
    }

    private func currentElapsed() -> TimeInterval {
        guard let s = startDate else { return 0 }
        return (pausedAt ?? Date()).timeIntervalSince(s)
    }

    /// Looptijd op het moment van een meting (sinds 1970).
    private func elapsed(at time: TimeInterval) -> TimeInterval {
        guard let s = startDate else { return 0 }
        return max(0, time - s.timeIntervalSince1970)
    }

    /// `since`: tot wanneer de afstand al bijgewerkt was, zodat km-tijden kloppen na een GPS-gat.
    private func update(since: TimeInterval? = nil) {
        guard phase == .running, !paused else { return }
        let now = currentElapsed()
        elapsed = now
        currentPace = livePace.pace(at: now)
        let out = engine.update(elapsed: now, distance: distance, pace: currentPace,
                                since: since.map { elapsed(at: $0) })
        apply(out)
        if !out.finished {
            checkCountdownSignal(now)
            checkBackOnPace(now)
            checkAutoPause(now)
            updateActivity(force: !out.finishedBlocks.isEmpty)
            saveDraft()
        }
    }

    /// Elke 30 s de stand op schijf, zodat de loop niet weg is als iOS de app afsluit.
    private func saveDraft() {
        let now = Date()
        guard now.timeIntervalSince(lastDraft) >= 30, !tooShortToSave else { return }
        lastDraft = now
        var copy = engine
        let t = currentElapsed()
        _ = copy.stop(elapsed: t, distance: distance)
        recorder.saveDraft(makeRun(copy, duration: t))
    }

    private func makeRun(_ engine: WorkoutEngine, duration: TimeInterval) -> CompletedRun {
        let avgCadence: Double? = {
            guard let steps, duration > 60 else { return nil }
            return Double(steps) / duration * 60
        }()
        var run = engine.completedRun(date: realStart ?? Date(), planDay: planDay, workout: workout,
                                      distance: distance, duration: duration, route: track,
                                      cadence: avgCadence)
        run.id = runID
        return run
    }

    private func apply(_ out: EngineUpdate) {
        out.cues.forEach { handle($0) }
        if out.finished { finish() }
        objectWillChange.send()
    }

    // MARK: - Stem en signalen

    /// Zin en/of signaal, volgens de keuze in Instellingen. Bij "beide" eerst het signaal.
    private func announce(_ text: String?, signal: RunSignal?) {
        var delay: TimeInterval = 0
        if mode.usesSignals, let signal { delay = min(speaker.play(signal), 1.2) }
        if mode.usesVoice, let text { speaker.speak(text, delay: delay) }
    }

    private func handle(_ cue: Cue) {
        var signal: RunSignal?
        switch cue.kind {
        case .start:
            signal = .snel
        case .step:
            // De engine staat al op het nieuwe blok.
            signal = engine.currentStep.map { isEasy($0) ? RunSignal.herstel : RunSignal.snel }
            warnedAt = nil
            onPaceSince = nil
        case .countdown:
            signal = nil   // het aftellen met signalen gebeurt op de laatste 3 seconden
        case .pace:
            signal = cue.text.hasPrefix("Iets sneller") ? .sneller : .rustiger
            warnedAt = elapsed
            onPaceSince = nil
        case .onPace:
            signal = .optempo
        case .split:
            signal = .km
        case .finish:
            signal = .klaar
        }
        announce(cue.text, signal: signal)
    }

    /// Drie aftelsignalen op de laatste 3 seconden voor een snel blok (enkel bij tijdsblokken).
    private func checkCountdownSignal(_ now: TimeInterval) {
        guard mode.usesSignals, engine.settings.countdown, let next = engine.nextStep, !isEasy(next),
              case .time(let left)? = engine.remaining(elapsed: now, distance: distance) else { return }
        let sec = Int(left.rounded(.up))
        guard (1...3).contains(sec) else { return }
        let key = engine.currentIndex * 10 + sec
        guard key != lastCountdownKey else { return }
        lastCountdownKey = key
        speaker.play(.aftel)
    }

    // MARK: - Automatisch pauzeren

    /// Mag in vrij lopen, inlopen, uitlopen en rustige blokken (ook de lange loop).
    /// Niet in snelle blokken of herstel: daar sta je soms bewust stil en moet de klok doorlopen.
    private var autoPauseAllowed: Bool {
        guard autoPauseOn, phase == .running, !paused else { return false }
        if engine.isFreeRun { return true }
        guard let s = engine.currentStep else { return false }
        return s.kind == .warmup || s.kind == .cooldown || (s.kind == .steady && s.isEasy)
    }

    /// Stilstaan (regels in `AutoPause`, LoopCore). De klok gaat terug naar het moment waarop je stilviel.
    private func checkAutoPause(_ now: TimeInterval) {
        guard autoPauseAllowed, let since = autoPause.stillSince(now: now, distance: distance) else { return }
        let stopped = engine.rewind(to: since)
        startDate = startDate?.addingTimeInterval(max(0, now - stopped))
        track.clampTimes(to: stopped)
        pause(auto: true)
    }

    /// Na een tempowaarschuwing: één melding zodra je 8 s aan een stuk weer in je zone loopt.
    private func checkBackOnPace(_ now: TimeInterval) {
        guard let warned = warnedAt else { return }
        if now - warned > 120 {
            warnedAt = nil
            onPaceSince = nil
            return
        }
        guard paceStatus == .onPace else {
            onPaceSince = nil
            return
        }
        let since = onPaceSince ?? now
        onPaceSince = since
        if now - since >= 8 {
            warnedAt = nil
            onPaceSince = nil
            announce("Weer op tempo.", signal: .optempo)
        }
    }

    private func finish() {
        timer?.invalidate()
        timer = nil
        recorder.event("stop", row(.event, at: Date()))
        stopSensors()
        paused = false
        pausedAt = nil
        let run = makeRun(engine, duration: elapsed)
        recorder.finish(run)   // blijft op schijf tot je op Opslaan tikt
        result = run
        phase = .finished
        endActivity(immediately: false)
        RunControlCenter.handler = nil
    }

    private func stopSensors() {
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        bgActivity?.invalidate()
        bgActivity = nil
        pedometer.stopUpdates()
    }

    // MARK: - Kadans

    private func startPedometer(from date: Date) {
        guard CMPedometer.isStepCountingAvailable() else { return }
        pedometer.startUpdates(from: date) { [weak self] data, _ in
            guard let data else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.steps = data.numberOfSteps.intValue
                if let c = data.currentCadence?.doubleValue { self.cadence = c * 60 }
                self.addSteps(data)
                // Tempo van de pasteller (seconden per meter): terugval als de GPS-snelheid wegvalt.
                if self.phase == .running, !self.paused, let p = data.currentPace?.doubleValue, p > 0 {
                    self.livePace.addPedometer(paceSecondsPerKm: p * 1000, at: self.elapsed(at: data.endDate.timeIntervalSince1970))
                }
            }
        }
    }

    /// Afstand van de pasteller: telt enkel mee als de GPS wegvalt.
    private func addSteps(_ data: CMPedometerData) {
        guard phase == .running else { return }
        let time = data.endDate.timeIntervalSince1970
        if let total = data.distance?.doubleValue {
            let before = tracker.accountedUntil
            if tracker.addPedometer(total: total, at: time) > 0 {
                distance = tracker.distance
                update(since: before)
            }
        }
        var r = row(.pedometer, at: data.endDate)
        r.stepDistance = data.distance?.doubleValue
        r.stepPace = data.currentPace.map { $0.doubleValue * 1000 }
        r.steps = data.numberOfSteps.intValue
        recorder.log(r)
    }

    // MARK: - GPS

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .denied, .restricted:
            authProblem = "Locatietoegang staat uit. Zet hem aan via Instellingen › Runner › Locatie."
        default:
            authProblem = nil
        }
        if manager.accuracyAuthorization == .reducedAccuracy {
            authProblem = "Zet 'Exacte locatie' aan via Instellingen › Runner › Locatie."
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let before = paused ? nil : tracker.accountedUntil   // net hervat: niet verder terug dan de pauze
        for loc in locations { handle(loc) }
        if phase == .running && !paused { update(since: before) }
    }

    private func handle(_ loc: CLLocation) {
        guard phase != .finished else { return }
        gpsAccuracy = loc.horizontalAccuracy
        let fix = GpsFix(time: loc.timestamp.timeIntervalSince1970,
                         latitude: loc.coordinate.latitude, longitude: loc.coordinate.longitude,
                         accuracy: loc.horizontalAccuracy, speed: loc.speed, speedAccuracy: loc.speedAccuracy)
        guard phase == .running else {   // tijdens het aftellen enkel opwarmen
            if fix.hasUsablePosition { warmupFix = fix }
            return
        }
        // Tijd = moment van de meting, want op de achtergrond komen metingen soms in groepjes binnen.
        let t = elapsed(at: fix.time)
        // Tempo nu: de Doppler-snelheid, ook als de positie minder nauwkeurig is (LivePace kijkt
        // zelf naar speedAccuracy).
        if !paused, abs(loc.timestamp.timeIntervalSinceNow) < 10 {
            livePace.addGPS(speed: loc.speed, speedAccuracy: loc.speedAccuracy, at: t)
        }

        let out = tracker.add(fix)
        distance = tracker.distance
        var r = row(.gps, at: loc.timestamp)
        r.set(fix, out)
        recorder.log(r)

        if paused {
            if autoPaused, autoPause.movesAgain(fix) { resume() }
            return
        }
        // Ook een punt dat te laat kwam voor de afstand hoort nog in de route.
        guard fix.hasUsablePosition, t > (track.times.last ?? 0) else { return }
        record(fix, at: t)
        autoPause.add(fix, elapsed: t, distance: distance)
    }

    private func record(_ fix: GpsFix, at t: TimeInterval) {
        route.append(CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude))
        track.append(latitude: fix.latitude, longitude: fix.longitude, time: t)
    }

    /// Een regel voor het GPS-logboek met de huidige stand van de app.
    private func row(_ kind: GpsLogRow.Kind, at time: Date) -> GpsLogRow {
        GpsLogRow(kind: kind, time: time.timeIntervalSince1970, received: Date().timeIntervalSince1970,
                  elapsed: paused ? currentElapsed() : elapsed(at: time.timeIntervalSince1970),
                  state: paused ? (autoPaused ? .autoPaused : .paused) : .running,
                  background: UIApplication.shared.applicationState == .background,
                  appDistance: distance, pace: currentPace, paceSource: livePace.source?.rawValue)
    }

    // MARK: - Live Activity

    private func startActivity() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        activity = try? Activity.request(
            attributes: RunActivityAttributes(workoutName: title),
            content: ActivityContent(state: activityState(), staleDate: nil),
            pushType: nil)
    }

    private func updateActivity(force: Bool = false) {
        guard let activity else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastActivityUpdate) >= 5 else { return }
        lastActivityUpdate = now
        let content = ActivityContent(state: activityState(), staleDate: nil)
        Task { await activity.update(content) }
    }

    private func endActivity(immediately: Bool) {
        guard let activity else { return }
        self.activity = nil
        let content = ActivityContent(state: activityState(), staleDate: nil)
        let policy: ActivityUIDismissalPolicy = immediately ? .immediate : .after(Date().addingTimeInterval(15 * 60))
        Task { await activity.end(content, dismissalPolicy: policy) }
    }

    private func activityState() -> RunActivityAttributes.ContentState {
        let now = Date()
        let run = phase == .finished ? elapsed : currentElapsed()
        var title = currentLabel
        var blockEnd: Date? = nil
        var blockStart: Date? = nil
        var runStart = startDate ?? now
        var remainingText: String? = nil
        var progress: Double? = nil
        var color = hex(for: engine.currentStep)

        switch engine.remaining(elapsed: run, distance: distance) {
        case .time(let left)?:
            remainingText = Format.clock(left)
            if !paused, phase == .running, case .time(let dur)? = engine.currentStep?.step.length {
                let end = now.addingTimeInterval(left)
                blockEnd = end
                blockStart = end.addingTimeInterval(-dur)
            }
            progress = engine.progress(elapsed: run, distance: distance)
        case .distance(let left)?:
            remainingText = left >= 1000 ? Format.km(left) : "\(Int(left.rounded())) m"
            progress = engine.progress(elapsed: run, distance: distance)
        case nil:
            break
        }
        var next = nextText
        if phase == .countdown {
            title = "START OVER"
            blockEnd = now.addingTimeInterval(TimeInterval(max(countdownLeft, 0)))
            blockStart = nil
            runStart = blockEnd ?? now
            next = engine.steps.first.map { "Eerst: " + displayLabel($0).lowercased() }
            color = hex(for: engine.steps.first)
            progress = nil
        }

        // Tempo en doel
        let status: Int
        switch paceStatus {
        case .onPace: status = 1
        case .tooFast: status = 2
        case .tooSlow: status = 3
        case .unknown: status = 0
        }
        var target: String? = nil
        if let r = targetRange, !engine.isFreeRun, phase == .running {
            if currentStepIsEasy {
                target = "rustig · trager dan \(TimeText.clock(r.fast))"
            } else {
                let word = ["", "op tempo", "te snel", "te traag"][status]
                target = (word.isEmpty ? "" : word + " · ") + "doel \(TimeText.range(r))"
            }
        }

        // Korte regel rechtsboven
        var info: String? = nil
        if phase == .finished {
            info = workout?.title ?? "Vrije loop"
        } else if paused {
            info = engine.isFreeRun ? "\(Format.km(distance)) gelopen"
                : [currentLabel.lowercased(), remainingText.map { "nog \($0)" }].compactMap { $0 }.joined(separator: " · ")
        } else if engine.isFreeRun, let last = engine.splits.last, let p = last.pace {
            info = "km \(engine.splits.count + 1) · vorige \(TimeText.clock(p))"
        }

        // Samenvatting op het einde
        var summaryLabel = "GEM. TEMPO"
        var summaryValue = averagePace.map { TimeText.clock($0) }
        let work = engine.blocks.filter { $0.kind == .work }
        let workDistance = work.reduce(0.0) { $0 + $1.distance }
        if workDistance >= 100 {
            summaryLabel = "SNELLE BLOKKEN"
            summaryValue = TimeText.clock(work.reduce(0.0) { $0 + $1.duration } / workDistance * 1000)
        }

        return RunActivityAttributes.ContentState(
            blockTitle: title,
            nextTitle: next,
            blockEnd: blockEnd,
            blockRemainingText: remainingText,
            runStart: runStart,
            elapsedText: Format.clock(run),
            distanceText: Format.km(distance),
            paceText: Format.paceShort(currentPace),
            paused: paused,
            finished: phase == .finished,
            canSkip: canSkip,
            isFreeRun: engine.isFreeRun,
            isCountdown: phase == .countdown,
            blockColor: color,
            blockStart: blockStart,
            progress: progress,
            paceValue: currentPace.map { TimeText.clock($0) },
            paceStatus: engine.isFreeRun ? 0 : status,
            targetText: target,
            infoText: info,
            summaryLabel: summaryLabel,
            summaryValue: summaryValue)
    }

    private func lengthText(_ length: StepLength) -> String {
        switch length {
        case .distance(let m): return TimeText.distance(m)
        case .time(let s): return Format.clock(s)
        }
    }
}
