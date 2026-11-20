import CryptoKit
import Foundation

/// Stateless HTTP calls against auth.openai.com.
enum OAuthClient {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()

    // MARK: PKCE

    struct PKCE: Sendable {
        let verifier: String
        let challenge: String

        static func generate() -> PKCE {
            let verifier = base64URL(randomBytes(32))
            let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
            return PKCE(verifier: verifier, challenge: challenge)
        }
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func randomState() -> String {
        randomBytes(16).map { String(format: "%02x", $0) }.joined()
    }

    static func authorizeURL(redirectURI: String, pkce: PKCE, state: String) -> URL {
        var components = URLComponents(url: CodexOAuth.authorizeURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: CodexOAuth.clientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "scope", value: CodexOAuth.scope),
            .init(name: "code_challenge", value: pkce.challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
            .init(name: "id_token_add_organizations", value: "true"),
            .init(name: "codex_cli_simplified_flow", value: "true"),
            .init(name: "originator", value: CodexOAuth.originator),
        ]
        return components.url!
    }

    // MARK: Token endpoint

    static func exchangeCode(_ code: String, verifier: String, redirectURI: String) async throws -> OAuthCredentials {
        try await tokenRequest([
            "grant_type": "authorization_code",
            "client_id": CodexOAuth.clientID,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": redirectURI,
        ], previous: nil)
    }

    static func refresh(_ credentials: OAuthCredentials) async throws -> OAuthCredentials {
        try await tokenRequest([
            "grant_type": "refresh_token",
            "refresh_token": credentials.refreshToken,
            "client_id": CodexOAuth.clientID,
        ], previous: credentials)
    }

    private static func tokenRequest(_ form: [String: String], previous: OAuthCredentials?) async throws -> OAuthCredentials {
        var request = URLRequest(url: CodexOAuth.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = formEncode(form).data(using: .utf8)
        let (data, response) = try await send(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let body = String(decoding: data, as: UTF8.self)
            if previous != nil, [400, 401].contains(status) {
                for code in ["refresh_token_reused", "refresh_token_expired", "refresh_token_invalidated", "invalid_grant"] where body.contains(code) {
                    throw AuthError.refreshRejected(code.replacingOccurrences(of: "_", with: " "))
                }
            }
            throw AuthError.http(status, body)
        }
        let token = try JSONDecoder().decode(TokenResponse.self, from: data)
        let idToken = token.id_token ?? previous?.idToken
        guard let account = JWT.account(accessToken: token.access_token, idToken: idToken) else {
            throw AuthError.missingAccountID
        }
        let expiry = token.expires_in.map { Date().addingTimeInterval($0) }
            ?? JWT.expiry(token.access_token)
            ?? Date().addingTimeInterval(3600)
        guard let refresh = token.refresh_token ?? previous?.refreshToken else {
            throw AuthError.invalidResponse("missing refresh_token")
        }
        return OAuthCredentials(accessToken: token.access_token, refreshToken: refresh, idToken: idToken,
                                expiresAt: expiry, accountID: account.accountID,
                                email: account.email, planType: account.planType)
    }

    static func formEncode(_ form: [String: String]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=/?:")
        return form.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&")
    }

    // MARK: Transient network errors

    static func isTransient(_ error: URLError) -> Bool {
        [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost,
         .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .dataNotAllowed,
         .internationalRoamingOff, .callIsActive, .backgroundSessionWasDisconnected,
         .cancelled].contains(error.code)
    }

    /// Runs `request`, retrying a few times on transient transport failures.
    static func send(_ request: URLRequest, attempts: Int = 4) async throws -> (Data, URLResponse) {
        try await sendRetrying(request, using: session, attempts: attempts)
    }

    static func sendRetrying(_ request: URLRequest, using session: URLSession, attempts: Int = 4) async throws -> (Data, URLResponse) {
        var attempt = 0
        while true {
            do {
                return try await session.data(for: request)
            } catch let error as URLError where isTransient(error) && attempt < attempts - 1 {
                attempt += 1
                try await Task.sleep(for: .milliseconds(400 * attempt))
            }
        }
    }

    // MARK: Device code

    struct DeviceCode: Sendable, Equatable {
        let deviceAuthID: String
        let userCode: String
        let interval: TimeInterval
        let expiresAt: Date
    }

    static func requestDeviceCode() async throws -> DeviceCode {
        var request = URLRequest(url: CodexOAuth.deviceUserCodeURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["client_id": CodexOAuth.clientID])
        let (data, response) = try await send(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["device_auth_id"] as? String,
              let code = (json["user_code"] as? String) ?? (json["usercode"] as? String) else {
            throw AuthError.http(status, String(decoding: data, as: UTF8.self))
        }
        let interval: TimeInterval
        if let s = json["interval"] as? String, let v = Double(s) { interval = v }
        else if let v = json["interval"] as? Double { interval = v }
        else { interval = 5 }
        var expires = Date().addingTimeInterval(CodexOAuth.deviceCodeTimeout)
        if let s = json["expires_at"] as? String {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: s) ?? ISO8601DateFormatter().date(from: s) { expires = min(expires, d) }
        }
        return DeviceCode(deviceAuthID: id, userCode: code, interval: max(interval, 2), expiresAt: expires)
    }

    /// Polls until the user approves the code, then exchanges the server-issued code + verifier.
    static func pollDeviceCode(_ code: DeviceCode) async throws -> OAuthCredentials {
        var interval = code.interval
        while Date() < code.expiresAt {
            try Task.checkCancellation()
            try await Task.sleep(for: .seconds(interval))
            var request = URLRequest(url: CodexOAuth.deviceTokenURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "device_auth_id": code.deviceAuthID, "user_code": code.userCode,
            ])
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch let error as URLError where isTransient(error) {
                // iOS tears down in-flight requests while the app is suspended (e.g. the user is
                // approving the code in Safari); keep polling until the code expires.
                continue
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = String(decoding: data, as: UTF8.self)
            if (500..<600).contains(status) { continue }
            if status == 403 || status == 404 || body.contains("deviceauth_authorization_pending") || body.contains("authorization_pending") {
                continue
            }
            if body.contains("slow_down") { interval += 5; continue }
            guard (200..<300).contains(status),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let authCode = json["authorization_code"] as? String,
                  let verifier = json["code_verifier"] as? String else {
                throw AuthError.http(status, body)
            }
            return try await exchangeCode(authCode, verifier: verifier, redirectURI: CodexOAuth.deviceRedirectURI)
        }
        throw AuthError.deviceCodeExpired
    }
}
