import LocalAuthentication
import SwiftUI

final class AppLock: ObservableObject {
    @Published var locked = false
    private var wentToBackground = false

    init() {
        if UserDefaults.standard.bool(forKey: "faceIDLock") {
            locked = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.unlock() }
        }
    }

    func didBackground() { wentToBackground = true }

    /// True when the app returns to the foreground and the lock setting is on.
    func lockOnReturn() -> Bool {
        defer { wentToBackground = false }
        guard wentToBackground, UserDefaults.standard.bool(forKey: "faceIDLock") else { return false }
        locked = true
        return true
    }

    func unlock() {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            locked = false
            return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock GrabVid") { ok, _ in
            DispatchQueue.main.async { if ok { self.locked = false } }
        }
    }
}
