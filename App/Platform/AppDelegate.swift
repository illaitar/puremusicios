import Core
import UIKit

/// Делегат приложения: система будит его событиями фоновой сессии — запомнить completion handler и поднять
/// модель (она создаёт сессию с тем же именем, и события доставляются).
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == BackgroundFetcher.identifier else {
            completionHandler()
            return
        }
        DownloadsBackground.eventsCompletion = completionHandler
        Task { _ = await AppBoot.startOnce() }
    }
}
