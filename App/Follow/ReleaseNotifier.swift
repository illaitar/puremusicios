import Foundation
import Library
import Observation
import Presentation
import Settings
import Sourcing
import UIKit
import UserNotifications

extension SettingsKey where Value == Bool {
    /// «Уведомления о новых релизах» (план 20). По умолчанию включено: действует, когда iOS разрешила уведомления.
    static var releaseNotifications: Self { .init("follow.notifications", default: true) }
}

/// Уведомления о новых релизах (план 20): только локальные (UNUserNotificationCenter), без push и сервера.
/// Разрешение спрашивается при первом «Следить» / «Следить за всеми», не при запуске. Тап по уведомлению об одном
/// релизе — его страница альбома, о нескольких — Главная у «Новых релизов». Делегат ставится в `PlastinkaApp.init`:
/// тап, запустивший приложение, тоже доходит.
@MainActor @Observable
final class ReleaseNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ReleaseNotifier()

    /// Растёт при тапе по групповому уведомлению: Главная прокручивается к «Новым релизам».
    private(set) var revealShelf = 0
    /// Разрешение iOS (для строки «Настроек»); nil — ещё не узнавали.
    private(set) var authorization: UNAuthorizationStatus?

    private var center: UNUserNotificationCenter { .current() }

    /// Из `PlastinkaApp.init`.
    func install() {
        center.delegate = self
    }

    func refreshAuthorization() async {
        authorization = await center.notificationSettings().authorizationStatus
    }

    /// Первое «Следить»: спросить разрешение, если iOS ещё не спрашивала. Отказ — честная строка в «Настройках».
    func askIfNeeded() async {
        await refreshAuthorization()
        guard authorization == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        await refreshAuthorization()
    }

    /// После проверки: о найденных новых — одно уведомление (одно или групповое), потом они помечаются уведомлёнными.
    /// Выключено в «Настройках» или запрещено iOS — молчим (метки не ставим: включат — сообщим о свежих, окно 3 дня).
    func announce(_ follows: FollowModel, settings: SettingsStore) async {
        guard settings[.releaseNotifications],
              let note = ReleaseNotifications.note(for: follows.shelf, now: .now) else { return }
        let status = await center.notificationSettings().authorizationStatus
        authorization = status
        guard status == .authorized || status == .provisional || status == .ephemeral else { return }
        let content = UNMutableNotificationContent()
        content.title = note.title
        content.body = note.body
        content.sound = .default
        content.threadIdentifier = "releases"
        content.userInfo = Self.userInfo(note.target)
        if let cover = note.coverURL, let attachment = await Self.attachment(cover) {
            content.attachments = [attachment]
        }
        let request = UNNotificationRequest(identifier: "release-" + note.releaseIDs.joined(separator: ","),
                                            content: content, trigger: nil)
        do {
            try await center.add(request)
            await follows.markNotified(note.releaseIDs)
        } catch {
            print("UNUserNotificationCenter: \(error)")
        }
    }

    // MARK: - Делегат

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = Self.Target(response.notification.request.content.userInfo)
        await open(info)
    }

    private func open(_ target: Target?) async {
        guard let target, case .ready(let model) = await AppBoot.startOnce() else { return }
        model.navigation.showsNowPlaying = false
        switch target {
        case .release(let ref):
            model.openAlbum(.ref(ref))
            await model.follows.markOpened(browseID: ref.browseID)
        case .shelf:
            model.navigation.tab = .home
            revealShelf += 1
        }
    }

    // MARK: - Разбор

    /// Куда ведёт тап; переживает перезапуск (лежит в userInfo уведомления).
    enum Target {
        case release(AlbumRef)
        case shelf

        init?(_ info: [AnyHashable: Any]) {
            switch info["target"] as? String {
            case "shelf": self = .shelf
            case "release":
                guard let id = info["browseID"] as? String, let title = info["title"] as? String else { return nil }
                self = .release(AlbumRef(browseID: id, title: title, artist: info["artist"] as? String,
                                         year: info["year"] as? Int,
                                         kind: AlbumKind(rawValue: info["kind"] as? String ?? "") ?? .album,
                                         thumbnailURL: (info["thumbnail"] as? String).flatMap(URL.init(string:))))
            default: return nil
            }
        }
    }

    static func userInfo(_ target: ReleaseNotifications.Target) -> [String: Any] {
        switch target {
        case .shelf: return ["target": "shelf"]
        case .release(let release):
            var info: [String: Any] = ["target": "release", "browseID": release.browseID, "title": release.title,
                                       "artist": release.artist, "kind": release.kind]
            if let year = release.year { info["year"] = year }
            if let url = release.thumbnailURL { info["thumbnail"] = url.absoluteString }
            return info
        }
    }

    /// Обложка-вложение: миниатюра во временный файл; не вышло за 5 с — без обложки, молча.
    static func attachment(_ url: URL) async -> UNNotificationAttachment? {
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpShouldHandleCookies = false
        request.setValue("Plastinka", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty, UIImage(data: data) != nil else {
            return nil
        }
        let file = FileManager.default.temporaryDirectory.appending(path: "release-cover-\(UUID().uuidString).jpg")
        guard (try? data.write(to: file)) != nil else { return nil }
        // Система переносит файл к себе; не вышло — убираем за собой.
        guard let attachment = try? UNNotificationAttachment(identifier: "cover", url: file) else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return attachment
    }
}
