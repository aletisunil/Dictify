import ServiceManagement

/// "Launch at login", as macOS knows it. The system owns this state: the user
/// can also change it in System Settings.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// Returns the state after the change, which stays the old one when macOS
    /// refuses it.
    @discardableResult
    static func set(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Log.ui.error("Login item change failed: \(error.localizedDescription, privacy: .public)")
        }
        return isEnabled
    }
}
