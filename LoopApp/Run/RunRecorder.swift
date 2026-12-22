import Foundation
import LoopCore

/// Schrijft tijdens het lopen naar schijf, naast het hoofdproces:
/// - de stand van de loop (elke 30 s), zodat hij hersteld kan worden als iOS de app afsluit;
/// - het optionele GPS-logboek, regel per regel.
/// Fouten hier mogen het lopen nooit storen: dan is er gewoon geen logboek of herstel.
final class RunRecorder {
    private let id: UUID
    private let logging: Bool
    private let store = try? RunStore.appDefault()
    private let queue = DispatchQueue(label: "runner.recorder", qos: .utility)
    private var file: FileHandle?   // enkel op `queue`

    init(id: UUID, logging: Bool) {
        self.id = id
        self.logging = logging
    }

    func start() {
        guard logging, let store else { return }
        queue.async { [self] in
            guard let url = try? store.createGpsLog(id: id) else { return }
            file = try? FileHandle(forWritingTo: url)
            _ = try? file?.seekToEnd()
        }
    }

    func log(_ row: GpsLogRow) {
        guard logging else { return }
        queue.async { [self] in try? file?.write(contentsOf: Data(GpsLog.line(row).utf8)) }
    }

    func event(_ text: String, _ row: GpsLogRow) {
        var r = row
        r.text = text
        log(r)
    }

    func saveDraft(_ run: CompletedRun) {
        queue.async { [self] in try? store?.saveActiveRun(run) }
    }

    /// Einde van de loop. Wacht tot alles geschreven is, zodat Opslaan daarna het herstelbestand kan wissen.
    func finish(_ run: CompletedRun) {
        queue.sync {
            try? store?.saveActiveRun(run)
            closeFile()
        }
    }

    /// Geannuleerd of te kort: niets bewaren.
    func discard() {
        queue.sync {
            closeFile()
            store?.deleteActiveRun()
            store?.deleteGpsLog(id: id)
        }
    }

    private func closeFile() {
        try? file?.close()
        file = nil
    }
}
