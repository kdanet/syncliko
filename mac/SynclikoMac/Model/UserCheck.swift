import LocalAuthentication

/// Touch ID or the password before a change of who shares the clipboard.
@MainActor
enum UserCheck {
    private static var isAsking = false

    /// `reason` goes on after "Syncliko is trying to". A Mac without a password has nothing to ask for.
    static func isOwner(_ reason: String) async -> Bool {
        if AppEnvironment.isUnderTest { return true }
        // A second click while macOS is asking.
        guard !isAsking else { return false }
        isAsking = true
        defer { isAsking = false }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return true }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
    }
}
