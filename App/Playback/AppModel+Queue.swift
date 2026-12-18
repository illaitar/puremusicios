import Foundation
import Player
import Presentation

/// Лист «Очередь» (редизайн A): что дальше, убрать, переставить, перейти. Плеер правок очереди не знает — «Далее»
/// заменяется целиком (`replaceUpcoming`), как у радио; метки «радио» переносятся на новые места. Правки идут по
/// одной (`queueEditTail`): каждая считается по свежей очереди, а не по той, что была на экране.
extension AppModel {
    /// Всё после текущего в порядке игры.
    var upcoming: [QueueEntry] {
        guard let index = player.currentIndex, player.queue.indices.contains(index) else { return [] }
        return Array(player.queue.dropFirst(index + 1))
    }

    /// Убрать из «Далее».
    func removeUpcoming(_ slots: Set<UUID>) {
        editQueue(.remove(slots))
    }

    /// Перестановка строк листа.
    func moveUpcoming(_ offsets: IndexSet, to destination: Int, shown: [UUID]) {
        editQueue(.move(offsets, to: destination, in: shown))
    }

    /// Тап по строке «Далее»: всё до неё уходит, она играет сразу (как «вперёд» до неё).
    func jump(to slot: UUID) {
        editQueue(.jump(slot)) { [player] idle in
            // Ничего не звучало — плеер сам начал с неё; иначе текущий уступает ей место.
            if !idle { player.next() }
        }
    }

    private func editQueue(_ edit: QueueEdit, then: (@MainActor (_ wasIdle: Bool) -> Void)? = nil) {
        let previous = queueEditTail
        queueEditTail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let entries = self.upcoming
            let slots = entries.map(\.slot)
            guard let edited = edit.applied(to: slots) else { return }
            let bySlot = Dictionary(uniqueKeysWithValues: entries.map { ($0.slot, $0.content) })
            let wasIdle = self.player.isIdle
            // Ничего не звучит: замена «Далее» запустила бы очередь — убирать и переставлять без звука не начинаем.
            let isJump = if case .jump = edit { true } else { false }
            if wasIdle && !isJump { return }
            let placed = await self.player.replaceUpcoming(with: edited.compactMap { bySlot[$0] })
            self.radioSlots = QueueEdit.remapped(radio: self.radioSlots, upcoming: slots, edited: edited, new: placed)
            then?(wasIdle)
        }
    }
}
