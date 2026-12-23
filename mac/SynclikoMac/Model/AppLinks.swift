import Foundation

@MainActor
enum AppLinks {
    /// Opens on a phone too: the site's download button there is the Android app.
    static let website = URL(string: "https://kdanet.github.io/syncliko/")!
    static let repository = URL(string: "https://github.com/\(UpdateChecker.repository)")!
    static let issues = URL(string: "https://github.com/\(UpdateChecker.repository)/issues")!
}
