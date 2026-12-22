import Foundation
import SwiftUI
import ActivityKit
import LoopCore

/// Een melding van de coach die op Vandaag getoond wordt.
/// Sinds 27 okt bewaard tussen app-starts (`coach-messages.json`), tot je ze wegtikt of tot 14 dagen.
struct CoachMessage: Identifiable {
    let id: UUID
    let created: Date
    let event: CoachEvent

    /// Zo lang blijft een melding staan als je ze niet wegtikt.
    static let keepDays = 14

    init(event: CoachEvent) {
        id = UUID()
        created = Date()
        self.event = event
    }

    init(saved: SavedCoachMessage) {
        id = saved.id
        created = saved.created
        event = saved.event
    }

    var saved: SavedCoachMessage { SavedCoachMessage(id: id, created: created, event: event) }

    /// Het voorstel om tempo's aan te passen, als dit er een is.
    var suggestion: LevelSuggestion? {
        if case .levelSuggestion(let s) = event { return s }
        return nil
    }
}

/// Waar je vandaag staat in het plan.
enum PlanMoment: Equatable {
    case notStarted(Date)
    case running(PlanDay)
    case finished
}

enum WorkoutStatus {
    case done, missed, today, upcoming
}

struct AppError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// Houdt het plan, de coach en de gelopen loopjes bij en bewaart alles lokaal.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var coach: Coach?
    @Published private(set) var plan: TrainingPlan?
    @Published private(set) var runs: [RunSummary] = []
    @Published private(set) var records: [PersonalRecord] = []
    @Published private(set) var plannedRoutes: [PlannedRoute] = []
    @Published var messages: [CoachMessage] = [] {
        didSet { saveMessages() }
    }
    @Published var errorText: String?
    /// Een loop die niet opgeslagen raakte omdat de app afgesloten werd (22 dec).
    @Published var recoveredRun: CompletedRun?

    let calendar = PlanCalendar.default
    private let store: RunStore?

    init() {
        let opened = try? RunStore.appDefault()
        store = opened
        if opened == nil {
            errorText = "De opslagmap kon niet geopend worden. Je gegevens worden niet bewaard."
        }
        do {
            coach = try opened?.loadCoach()
            runs = try opened?.summaries() ?? []
            plannedRoutes = try opened?.plannedRoutes() ?? []
        } catch {
            errorText = "Je gegevens konden niet gelezen worden: \(error.localizedDescription)"
        }
        let limit = Date().addingTimeInterval(-Double(CoachMessage.keepDays) * 86_400)
        messages = (opened?.coachMessages() ?? []).filter { $0.created > limit }.map(CoachMessage.init(saved:))
        refreshPlan()
        refreshRecords()
        catchUp()
        recoverRun()
    }

    // MARK: - Plan

    /// Gemiste trainingen noteren en afgelopen weken afsluiten. Bij elke start en elke terugkeer naar de app;
    /// de coach verwerkt elke dag maar één keer.
    func catchUp() {
        guard let coach, let plan else { return }
        let until: PlanDay
        switch moment() {
        case .running(let d): until = d
        case .finished: until = PlanDay(index: plan.weeks.count * 7)
        default: return
        }
        guard (coach.state.processedThrough ?? -1) < until.index - 1 else { return }
        let events = mutateCoach { $0.catchUp(until: until) } ?? []
        push(events)
    }

    func createPlan(_ input: PlanInput) {
        coach = Coach(input: input)
        messages = []
        save()
        refreshPlan()
    }

    /// Waar je op `date` staat in het plan.
    func moment(at date: Date = Date()) -> PlanMoment? {
        guard let plan, let first = plan.weeks.first else { return nil }
        let start = calendar.startOfDay(for: first.startDate)
        let day = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: start, to: day).day ?? 0
        if days < 0 { return .notStarted(start) }
        if days >= plan.weeks.count * 7 { return .finished }
        return .running(PlanDay(index: days))
    }

    /// Dag in het plan voor een datum, nil buiten het plan.
    func planDay(for date: Date) -> PlanDay? {
        if case .running(let d) = moment(at: date) { return d }
        return nil
    }

    var today: PlanDay? { planDay(for: Date()) }

    func week(_ day: PlanDay) -> PlanWeek? {
        guard let plan, day.week >= 0, day.week < plan.weeks.count else { return nil }
        return plan.weeks[day.week]
    }

    func workout(at day: PlanDay) -> PlannedWorkout? {
        week(day)?.workout(on: day.day)
    }

    func date(for day: PlanDay) -> Date? {
        week(day)?.date(for: day.day, calendar: calendar)
    }

    /// Eerstvolgende workout na een dag.
    func nextWorkout(after day: PlanDay) -> (day: PlanDay, workout: PlannedWorkout)? {
        guard let plan else { return nil }
        let last = plan.weeks.count * 7
        var i = day.index + 1
        while i < last {
            let d = PlanDay(index: i)
            if let w = workout(at: d) { return (d, w) }
            i += 1
        }
        return nil
    }

    /// Gelopen loop voor een dag in het plan (enkel als de datum ook in die week valt).
    func run(for day: PlanDay) -> RunSummary? {
        guard let week = week(day) else { return nil }
        let end = calendar.date(byAdding: .day, value: 7, to: week.startDate) ?? week.startDate
        return runs.first { $0.planDay == day && $0.date >= week.startDate && $0.date < end }
    }

    func status(of day: PlanDay) -> WorkoutStatus {
        if run(for: day) != nil { return .done }
        switch moment() {
        case .running(let today):
            if day == today { return .today }
            return day < today ? .missed : .upcoming
        case .finished:
            return .missed
        default:
            return .upcoming
        }
    }

    func progress(of week: PlanWeek) -> WeekProgress {
        Stats.progress(of: week, runs: runs, calendar: calendar)
    }

    /// Niveau (VDOT) dat nu geldt.
    var currentVdot: Double? {
        guard let plan else { return nil }
        switch moment() {
        case .running(let d): return plan.weeks[d.week].vdot
        case .finished: return plan.weeks.last?.vdot
        default: return plan.weeks.first?.vdot
        }
    }

    var isSick: Bool { coach?.state.isSick ?? false }

    // MARK: - Coach

    func addExtraRun(on day: PlanDay) {
        mutateCoach { $0.addExtraRun(day) }
    }

    func removeExtraRun(on day: PlanDay) {
        mutateCoach { $0.removeExtraRun(day) }
    }

    func move(_ day: PlanDay, to target: Weekday) -> Coach.MoveOutcome? {
        mutateCoach { $0.moveWorkout(at: day, to: target, today: today) }
    }

    /// Dagen waar een training naartoe kan: vrij in dezelfde week en niet voorbij.
    /// Ook een gemiste training van deze week zonder loop kan nog naar vandaag of later (27 okt).
    func moveTargets(for day: PlanDay) -> [Weekday] {
        guard let week = week(day), workout(at: day) != nil, run(for: day) == nil else { return [] }
        if coach?.state.results.contains(where: { $0.when == day && $0.status != .skipped }) == true { return [] }
        if case .finished? = moment() { return [] }
        let now = today
        if let now, day.week < now.week { return [] }
        return ExtraRun.freeDays(in: week).filter { d in
            guard let now else { return true }
            return PlanDay(week: day.week, day: d) >= now
        }
    }

    // MARK: - Loopdagen (27 okt)

    /// Wat er gebeurt als je de loopdagen wijzigt: vanaf welke week, en hoe het plan er dan uitziet.
    struct DaysPreview {
        let fromWeek: Int
        let startsToday: Bool
        let plan: TrainingPlan
    }

    /// Loopdagen kunnen enkel gewijzigd worden zolang het plan nog loopt (of nog moet starten).
    var canChangeDays: Bool {
        guard coach != nil else { return false }
        if case .finished? = moment() { return false }
        return true
    }

    /// Loopdagen die nu gelden (of bij de start, als het plan nog niet begonnen is).
    var currentDays: DaySchedule? {
        coach?.days(forWeek: today?.week ?? 0)
    }

    func previewDays(_ days: [Weekday], longRunDay: Weekday, qualityDays: [Weekday]) -> DaysPreview? {
        guard canChangeDays, var copy = coach else { return nil }
        let now = today
        guard let from = copy.changeDays(days, longRunDay: longRunDay, qualityDays: qualityDays, today: now),
              let plan = copy.plan(calendar: calendar) else { return nil }
        return DaysPreview(fromWeek: from, startsToday: now.map { $0.week == from } ?? false, plan: plan)
    }

    @discardableResult
    func changeDays(_ days: [Weekday], longRunDay: Weekday, qualityDays: [Weekday]) -> Int? {
        guard canChangeDays else { return nil }
        let now = today
        return mutateCoach { $0.changeDays(days, longRunDay: longRunDay, qualityDays: qualityDays, today: now) } ?? nil
    }

    func notFeeling(_ reason: NotFeelingReason) {
        guard let today else { return }
        let events = mutateCoach { $0.notFeeling(reason, at: today) } ?? []
        push(events)
    }

    func recovered() {
        guard let today else { return }
        let events = mutateCoach { $0.recovered(at: today) } ?? []
        push(events)
    }

    func accept(_ suggestion: LevelSuggestion, message id: UUID) {
        mutateCoach { $0.accept(suggestion) }
        dismiss(id)
    }

    func dismiss(_ id: UUID) {
        messages.removeAll { $0.id == id }
    }

    /// Niveau zelf aanpassen (Plan of niveautest), vanaf de huidige week.
    func setLevel(_ vdot: Double) {
        let week: Int
        switch moment() {
        case .running(let d): week = d.week
        case .finished: week = max(0, (plan?.weeks.count ?? 1) - 1)
        default: week = 0
        }
        mutateCoach { $0.setLevel(vdot, fromWeek: week) }
    }

    private func saveMessages() {
        try? store?.save(coachMessages: messages.map(\.saved))
    }

    private func push(_ events: [CoachEvent]) {
        messages.append(contentsOf: events.map { CoachMessage(event: $0) })
    }

    @discardableResult
    private func mutateCoach<T>(_ change: (inout Coach) -> T) -> T? {
        guard var c = coach else { return nil }
        let result = change(&c)
        coach = c
        save()
        refreshPlan()
        return result
    }

    private func save() {
        guard let coach, let store else { return }
        do {
            try store.save(coach)
        } catch {
            errorText = "Opslaan mislukt: \(error.localizedDescription)"
        }
    }

    private func refreshPlan() {
        plan = coach?.plan(calendar: calendar)
        rescheduleReminders()
        updateWidget()
    }

    // MARK: - Loopjes

    /// Workout die op een datum gepland staat en nog niet gelopen is.
    func openWorkout(on date: Date) -> (day: PlanDay, workout: PlannedWorkout)? {
        guard let d = planDay(for: date), let w = workout(at: d), run(for: d) == nil else { return nil }
        return (d, w)
    }

    func addManualRun(date: Date, distanceKm: Double, duration: TimeInterval, rpe: Int?,
                      pain: Bool, note: String?, linkToPlan: Bool) {
        guard let store else { return }
        let planned = linkToPlan ? openWorkout(on: date) : nil
        let run = CompletedRun.manual(date: date, planDay: planned?.day, workout: planned?.workout,
                                      distance: distanceKm * 1000, duration: duration,
                                      rpe: rpe, pain: pain, note: note)
        do {
            try store.save(run)
            runs = try store.summaries()
        } catch {
            errorText = "De loop kon niet bewaard worden: \(error.localizedDescription)"
            return
        }
        refreshRecords()
        if let result = run.coachResult {
            let events = mutateCoach { $0.record(result) } ?? []
            push(events)
        }
    }

    /// Geplande training van dezelfde dag waaraan een vrije loop achteraf gekoppeld kan worden.
    /// Ook als die dag al als gemist genoteerd werd en de training daardoor verschoof.
    func linkCandidate(for summary: RunSummary) -> (day: PlanDay, workout: PlannedWorkout)? {
        guard summary.planDay == nil, summary.source != .manual, let coach,
              let day = planDay(for: summary.date), run(for: day) == nil,
              !coach.state.results.contains(where: { $0.when == day && $0.status != .skipped }) else { return nil }
        if let w = workout(at: day) { return (day, w) }
        let skipped = coach.state.results.contains { $0.when == day && $0.status == .skipped }
        guard skipped, let target = coach.state.adjustment(forWeek: day.week).moves[day.day],
              var moved = workout(at: PlanDay(week: day.week, day: target)) else { return nil }
        moved.day = day.day
        return (day, moved)
    }

    /// Koppelt een vrije loop aan de geplande training van die dag; de coach telt hem dan mee.
    /// Geeft de id's van nieuwe meldingen terug.
    @discardableResult
    func linkRun(id: UUID) -> [UUID] {
        guard let store, let summary = runs.first(where: { $0.id == id }),
              let target = linkCandidate(for: summary), var run = loadRun(id: id) else { return [] }
        run.planDay = target.day
        run.workout = target.workout
        do {
            try store.save(run)
            runs = try store.summaries()
        } catch {
            errorText = "Koppelen mislukt: \(error.localizedDescription)"
            return []
        }
        refreshRecords()
        guard let result = run.coachResult else { return [] }
        let events = mutateCoach { $0.recordLinked(result) } ?? []
        let new = events.map { CoachMessage(event: $0) }
        messages.append(contentsOf: new)
        return new.map(\.id)
    }

    /// Volledige loop (route, splits, blokken) van schijf.
    func loadRun(id: UUID) -> CompletedRun? {
        try? store?.loadRun(id: id)
    }

    func deleteRun(id: UUID) {
        guard let store else { return }
        do {
            try store.deleteRun(id: id)
            runs = try store.summaries()
        } catch {
            errorText = "Verwijderen mislukt: \(error.localizedDescription)"
        }
        refreshRecords()
        rescheduleReminders()   // een verwijderde plantraining krijgt opnieuw een melding
    }

    /// Kijkt bij de start van de app of er nog een niet opgeslagen loop staat.
    private func recoverRun() {
        guard let store, let run = store.activeRun() else { return }
        guard !runs.contains(where: { $0.id == run.id }), run.distance >= 100 || run.duration >= 180 else {
            store.deleteActiveRun()
            return
        }
        recoveredRun = run
        // De Live Activity van die loop loopt anders gewoon door.
        Task {
            for activity in Activity<RunActivityAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// Een herstelde loop toch niet bewaren.
    func discardRecoveredRun() {
        if let run = recoveredRun { store?.deleteGpsLog(id: run.id) }
        store?.deleteActiveRun()
        recoveredRun = nil
    }

    // MARK: - GPS-logboek (22 dec)

    /// Het logboek van een loop, nil als het er niet is.
    func gpsLogURL(for id: UUID) -> URL? {
        guard let store, store.hasGpsLog(id: id) else { return nil }
        return store.gpsLogURL(id: id)
    }

    /// Bewaart een gelopen loop en geeft hem aan de coach.
    /// Geeft de id's terug van de nieuwe meldingen, om ze meteen na de loop te tonen.
    @discardableResult
    func saveRun(_ run: CompletedRun) -> [UUID] {
        guard let store else { return [] }
        do {
            try store.save(run)
            runs = try store.summaries()
        } catch {
            errorText = "De loop kon niet bewaard worden: \(error.localizedDescription)"
            return []
        }
        store.deleteActiveRun()   // staat nu tussen de gewone loopjes
        refreshRecords()
        guard let result = run.coachResult else { return [] }
        // Een herstelde loop kan intussen als gemist genoteerd zijn: dat vervalt dan.
        let recovered = recoveredRun?.id == run.id
        let events = mutateCoach { recovered ? $0.recordLinked(result) : $0.record(result) } ?? []
        let new = events.map { CoachMessage(event: $0) }
        messages.append(contentsOf: new)
        return new.map(\.id)
    }

    // MARK: - Routes

    /// Alle loopjes met een GPS-route, nieuwste eerst (leest de routes van schijf).
    func gpsRuns() -> [CompletedRun] {
        ((try? store?.allRuns()) ?? []).filter { $0.route.count > 1 }
    }

    func savePlannedRoute(_ route: PlannedRoute) {
        guard let store else { return }
        do {
            try store.save(route)
            plannedRoutes = try store.plannedRoutes()
        } catch {
            errorText = "De route kon niet bewaard worden: \(error.localizedDescription)"
        }
    }

    func deletePlannedRoute(id: UUID) {
        guard let store else { return }
        do {
            try store.deletePlannedRoute(id: id)
            plannedRoutes = try store.plannedRoutes()
        } catch {
            errorText = "Verwijderen mislukt: \(error.localizedDescription)"
        }
    }

    /// Rustig tempo (s/km) dat nu geldt, voor de geschatte duur van een route.
    var easyPace: Double? {
        currentVdot.map { PaceZones(vdot: $0).easy.target }
    }

    private func refreshRecords() {
        let all = (try? store?.allRuns()) ?? []
        records = Stats.personalRecords(all)
        updateWidget()   // gelopen km en "gelopen" in de widget
    }

    // MARK: - Backup

    var lastBackup: Date? { store?.lastBackupDate() }

    var backupReminder: Bool {
        (try? store?.shouldRemindBackup()) ?? false
    }

    func makeBackup() throws -> Data {
        guard let store else { throw AppError("De opslagmap is niet beschikbaar.") }
        let data = try store.makeBackup()
        objectWillChange.send()
        return data
    }

    func restore(_ data: Data) throws {
        guard let store else { throw AppError("De opslagmap is niet beschikbaar.") }
        try store.restore(from: data)
        coach = try store.loadCoach()
        runs = try store.summaries()
        plannedRoutes = try store.plannedRoutes()
        messages = []
        refreshPlan()
        refreshRecords()
    }
}
