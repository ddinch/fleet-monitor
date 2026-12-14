import Observation
import ServiceManagement

@Observable @MainActor
final class LoginItem {
    private let service = SMAppService.mainApp
    private(set) var status = SMAppService.mainApp.status
    private(set) var error: String?

    var enabled: Bool { status == .enabled }
    var needsApproval: Bool { status == .requiresApproval }

    func refresh() {
        status = service.status
        error = nil
    }

    func setEnabled(_ enabled: Bool) {
        refresh()
        guard self.enabled != enabled else { return }
        do {
            if enabled {
                if !needsApproval { try service.register() }
            } else {
                try service.unregister()
            }
        } catch {
            self.error = error.localizedDescription
        }
        status = service.status
    }

    func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
