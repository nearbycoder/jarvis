import Foundation

struct OAuthCredentials: Codable, Sendable, Equatable {
    var accessToken: String
    var refreshToken: String
    var idToken: String?
    var expiresAt: Date
    var accountID: String
    var email: String?
    var planType: String?

    /// Refresh a little before the real expiry to avoid racing a request against it.
    var needsRefresh: Bool { expiresAt.timeIntervalSinceNow < 5 * 60 }
}

struct TokenResponse: Decodable, Sendable {
    let access_token: String
    let refresh_token: String?
    let id_token: String?
    let expires_in: Double?
}

struct ChatGPTAccount: Equatable, Sendable {
    var accountID: String
    var email: String?
    var planType: String?

    var planLabel: String {
        guard let planType, !planType.isEmpty else { return "ChatGPT" }
        return "ChatGPT " + planType.capitalized
    }
}

enum AuthError: LocalizedError {
    case notSignedIn
    case invalidResponse(String)
    case http(Int, String)
    case deviceCodeExpired
    case cancelled
    case missingAccountID
    case loopbackUnavailable
    case refreshRejected(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn: "You're not signed in to ChatGPT. Open Settings → Account to sign in."
        case .invalidResponse(let detail): "Unexpected response from OpenAI: \(detail)"
        case .http(let code, let body): "OpenAI returned HTTP \(code). \(body.prefix(200))"
        case .deviceCodeExpired: "The sign-in code expired. Start again to get a new code."
        case .cancelled: "Sign-in was cancelled."
        case .missingAccountID: "This login has no ChatGPT account attached. Make sure you have a Plus, Pro, Business or Enterprise plan."
        case .loopbackUnavailable: "Couldn't start the local sign-in listener. Use the code sign-in instead."
        case .refreshRejected(let reason): "Your ChatGPT session expired (\(reason)). Please sign in again."
        }
    }
}

enum JWT {
    static func payload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    static func account(accessToken: String, idToken: String?) -> ChatGPTAccount? {
        let access = payload(accessToken) ?? [:]
        let id = idToken.flatMap(payload) ?? [:]
        let authClaim = (access[CodexOAuth.jwtAuthClaim] as? [String: Any]) ?? (id[CodexOAuth.jwtAuthClaim] as? [String: Any]) ?? [:]
        guard let accountID = authClaim["chatgpt_account_id"] as? String, !accountID.isEmpty else { return nil }
        let profile = access[CodexOAuth.jwtProfileClaim] as? [String: Any]
        let email = (profile?["email"] as? String) ?? (id["email"] as? String)
        let plan = authClaim["chatgpt_plan_type"] as? String
        return ChatGPTAccount(accountID: accountID, email: email, planType: plan)
    }

    static func expiry(_ token: String) -> Date? {
        guard let exp = payload(token)?["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
