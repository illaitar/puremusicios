import Core
import Foundation
import Library
import Player
import Recognizer

/// Разовый проход «квадратные обложки» (`CoverSquaring`): обложки, сохранённые до квадратов (кадры YouTube 16:9, часто
/// с чёрными полями), становятся квадратом, как новые. Экран блокировки, Пункт управления, Dynamic Island и строки
/// показывают файл как есть.
///
/// В фоне (приоритет background), по нескольку обложек за раз, через несколько секунд после запуска: первый экран и
/// очередь важнее. Прерванный проход продолжается со следующего запуска (журнал проверенных — в Application Support),
/// повторный ничего не меняет. После каждой пачки: цвет подложки — в базу (подписки перечитают), картинки в памяти
/// и экран блокировки — подменяются.
extension AppModel {
    func connectSquareCovers() {
        runSquareCovers(after: .seconds(8))
    }

    /// Проход по ещё не проверенным обложкам. Уже идёт — ещё один сразу после него (импорт копии принёс новые).
    func runSquareCovers(after delay: Duration = .zero) {
        guard squareCoversTask == nil else {
            squareCoversAgain = true
            return
        }
        let squaring = CoverSquaring(covers: CoverStore(paths: paths))
        let store = self.store
        let paths = self.paths
        let rewrote: @Sendable (Set<String>) async -> Void = { [weak self] sha256s in await self?.coversRewritten(sha256s) }
        squareCoversTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            await Task.detached(priority: .background) {
                _ = await squaring.run { rewritten in
                    let tints = Dictionary(rewritten.map { ($0.sha256, $0.tintHex) }, uniquingKeysWith: { _, last in last })
                    do {
                        try store.updateCoverTints(tints)
                    } catch {
                        DebugLog.append("square-covers tints error=\(String(reflecting: error))", paths: paths)
                    }
                    await rewrote(Set(tints.keys))
                }
            }.value
            guard let self else { return }
            squareCoversTask = nil
            if squareCoversAgain {
                squareCoversAgain = false
                runSquareCovers()
            }
        }
    }

    /// Файлы обложек переписаны: экран блокировки перечитывает обложку того, что играет, кэш экранов — свои картинки.
    func coversRewritten(_ sha256s: Set<String>) async {
        guard !sha256s.isEmpty else { return }
        player.coverFilesRewritten(sha256s)
        await covers.coversRewritten(sha256s)
    }
}
