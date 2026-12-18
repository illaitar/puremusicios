import BackgroundTasks

/// `BGTask` не Sendable: передаётся на главный актор один раз, дальше трогается только там и в системном
/// `expirationHandler`.
struct UncheckedTask: @unchecked Sendable {
    let task: BGTask
}
