import UIKit

/// План 05 (в плане 19): пока идут сохранения, приложение просит у системы отсрочку в фоне (≈ 30 с) — короткий
/// трек успевает докачаться и упаковаться, докачанное фоновой сессией — упаковаться. Сама фоновая URLSession
/// и BGProcessingTask загрузок — план 05b (`AppModel+BackgroundDownloads`).
@MainActor
final class BackgroundGrace {
    private var task: UIBackgroundTaskIdentifier = .invalid

    func update(busy: Bool) {
        if busy, task == .invalid {
            task = UIApplication.shared.beginBackgroundTask(withName: "Сохранение") { [weak self] in
                // Срок вышел: вернуть отсрочку системе, иначе она завершит приложение.
                MainActor.assumeIsolated { self?.end() }
            }
        } else if !busy {
            end()
        }
    }

    private func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
