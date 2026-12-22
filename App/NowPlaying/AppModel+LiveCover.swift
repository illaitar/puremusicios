import AnalysisStore
import Core
import Foundation
import LiveCover

extension AppModel {
    /// Доли и энергия трека библиотеки для «живой обложки» (план 11): анализ текущей версии из базы, а если его ещё
    /// нет — посчитать сейчас (≈ 1 с на 4 минуты, пишется в базу один раз, как у миксапов). nil — анализа нет и не
    /// вышло (файл не читается) или опереться не на что: тогда обложку двигают только живые уровни.
    /// Отмена (трек сменился) останавливает и подсчёт.
    func liveTimeline(trackID: String) async -> BeatTimeline? {
        let store = self.store
        let service = analysis.service
        let paths = self.paths
        let task = Task.detached(priority: .utility) { () -> BeatTimeline? in
            do {
                guard let version = try store.currentFileVersion(trackID: trackID) else { return nil }
                let analysis = try await service.analysis(fileVersionID: version.id, trackID: trackID)
                return BeatTimeline(analysis)
            } catch is CancellationError {
                return nil
            } catch {
                if !Task.isCancelled {
                    DebugLog.append("live cover: анализ \(trackID) не получен: \(error)", paths: paths)
                }
                return nil
            }
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}
