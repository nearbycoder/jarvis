import Foundation

/// Constants for the ChatGPT-subscription ("Codex") OAuth client, identical to what the
/// Pi harness (`@earendil-works/pi-ai` openai-codex provider) and the Codex CLI use.
enum CodexOAuth {
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let issuer = URL(string: "https://auth.openai.com")!
    static let authorizeURL = URL(string: "https://auth.openai.com/oauth/authorize")!
    static let tokenURL = URL(string: "https://auth.openai.com/oauth/token")!

    static let deviceUserCodeURL = URL(string: "https://auth.openai.com/api/accounts/deviceauth/usercode")!
    static let deviceTokenURL = URL(string: "https://auth.openai.com/api/accounts/deviceauth/token")!
    static let deviceVerificationURL = URL(string: "https://auth.openai.com/codex/device")!
    static let deviceRedirectURI = "https://auth.openai.com/deviceauth/callback"
    static let deviceCodeTimeout: TimeInterval = 15 * 60

    /// Loopback redirect ports registered for this client (1455 primary, 1457 fallback).
    static let loopbackPorts: [UInt16] = [1455, 1457]
    static func loopbackRedirectURI(port: UInt16) -> String { "http://localhost:\(port)/auth/callback" }

    static let scope = "openid profile email offline_access"
    /// Codex expects an originator on every request. Matches the Pi harness.
    static let originator = "pi"
    static let jwtAuthClaim = "https://api.openai.com/auth"
    static let jwtProfileClaim = "https://api.openai.com/profile"

    /// Custom scheme used only so ASWebAuthenticationSession can close itself after the
    /// loopback listener has captured the authorization code.
    static let appCallbackScheme = "jarvis-auth"
}
