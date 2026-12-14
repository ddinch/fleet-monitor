import Observation
import ServiceManagement

@Observable @MainActor
final class LoginItem {
    private let service = SMAppService.mainApp
    private(set) var status = SMAppService.mainApp.status
    private(set) var error: String?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    var enabled: Bool { status == .enabled }
    var needsApproval: Bool { status == .requiresApproval }

    func refreshForMenu() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            let current = await Task.detached(priority: .utility) { SMAppService.mainApp.status }.value
            guard let self, !Task.isCancelled else { return }
            status = current
            error = nil
        }
    }

    private func refresh() {
        refreshTask?.cancel()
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
