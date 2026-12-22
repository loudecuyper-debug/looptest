import SwiftUI
import LoopCore

/// GPS-logboek van een loop: dezelfde afstand op vijf manieren gemeten, en de CSV delen.
struct GpsLogCard: View {
    let url: URL
    let date: Date

    @State private var comparison: DistanceComparison?
    /// Kopie met een leesbare naam, om te delen.
    @State private var shareURL: URL?
    @State private var showKm = false

    var body: some View {
        Card(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("GPS-logboek")
                if let c = comparison {
                    ForEach(methods(c)) { row($0, app: c.total.app, of: c.total) }
                    if c.speedGapSeconds >= 1 {
                        note("Snelheid mist \(TimeText.clock(c.speedGapSeconds)) zonder meting.")
                    }
                    if c.perKm.count > 1 {
                        Button(showKm ? "Verberg per kilometer" : "Toon per kilometer") { showKm.toggle() }
                            .font(.system(size: 14, weight: .bold))
                            .frame(minHeight: 36)
                        if showKm { kmTable(c) }
                    }
                    if let shareURL {
                        ShareLink(item: shareURL) {
                            Label("CSV delen", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(SecondaryButtonStyle(height: 44))
                        note("Het bestand bevat je volledige route, ook je vertrekpunt.")
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
        }
        .task(id: url) { await load() }
    }

    private struct Method: Identifiable {
        let id: String
        let short: String
        let path: KeyPath<DistanceComparison.Distances, Double>
    }

    private func methods(_ c: DistanceComparison) -> [Method] {
        var list = [Method(id: "Runner", short: "App", path: \.app),
                    Method(id: "Vorige versie (0.9)", short: "0.9", path: \.previous),
                    Method(id: "Alle posities", short: "Pos.", path: \.positions),
                    Method(id: "Snelheid × tijd", short: "Snelh.", path: \.speed)]
        if c.hasPedometer { list.append(Method(id: "Pasteller", short: "Passen", path: \.pedometer)) }
        return list
    }

    private func row(_ m: Method, app: Double, of total: DistanceComparison.Distances) -> some View {
        let d = total[keyPath: m.path]
        let diff = app > 0 ? (d / app - 1) * 100 : 0
        return HStack {
            Text(m.id).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.secondary)
            Spacer()
            Text(Fmt.km2(d)).font(.system(size: 15, weight: .heavy)).monospacedDigit()
            Text(m.short == "App" ? "" : (diff >= 0 ? "+" : "−") + Fmt.decimal(abs(diff)) + "%")
                .font(.system(size: 12, weight: .heavy))
                .monospacedDigit()
                .foregroundStyle(Theme.tertiary)
                .frame(width: 56, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    /// Meters per methode, voor elke kilometer van de app.
    private func kmTable(_ c: DistanceComparison) -> some View {
        let list = methods(c)
        return Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text("Km")
                ForEach(list) { Text($0.short).frame(maxWidth: .infinity, alignment: .trailing) }
            }
            .foregroundStyle(Theme.tertiary)
            ForEach(Array(c.perKm.enumerated()), id: \.offset) { i, km in
                GridRow {
                    Text("\(i + 1)").foregroundStyle(Theme.secondary)
                    ForEach(list) { m in Text("\(Int(km[keyPath: m.path].rounded()))") }
                }
            }
        }
        .font(.system(size: 12, weight: .bold))
        .monospacedDigit()
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func load() async {
        let source = url
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmm"
        let name = "Runner-gps-\(f.string(from: date)).csv"
        let loaded = await Task.detached(priority: .userInitiated) { () -> (DistanceComparison, URL?) in
            let text = (try? String(contentsOf: source, encoding: .utf8)) ?? ""
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: copy)
            let ok = (try? FileManager.default.copyItem(at: source, to: copy)) != nil
            return (DistanceComparison(rows: GpsLog.parse(text)), ok ? copy : nil)
        }.value
        comparison = loaded.0
        shareURL = loaded.1
    }
}
