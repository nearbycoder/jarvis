import Foundation

/// Owns the persisted credentials. Refresh tokens rotate and are single-use, so refreshes are
/// serialized (single-flight) and the rotated token is written to the Keychain before anyone
/// can observe the new access token.
actor TokenStore {
    private static let keychainAccount = "oauth-credentials"
    private var credentials: OAuthCredentials?
    private var refreshTask: Task<OAuthCredentials, Error>?

    static func loadFromKeychain() -> OAuthCredentials? {
        guard let data = Keychain.load(account: keychainAccount),
              let creds = try? JSONDecoder().decode(OAuthCredentials.self, from: data) else { return nil }
        return creds
    }

    init(initial: OAuthCredentials? = TokenStore.loadFromKeychain()) {
        credentials = initial
    }

    var current: OAuthCredentials? { credentials }

    func store(_ new: OAuthCredentials) throws {
        let data = try JSONEncoder().encode(new)
        try Keychain.save(data, account: Self.keychainAccount)
        credentials = new
    }

    func clear() {
        refreshTask?.cancel()
        refreshTask = nil
        credentials = nil
        Keychain.delete(account: Self.keychainAccount)
    }

    func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        guard let creds = credentials else { throw AuthError.notSignedIn }
        if !forceRefresh && !creds.needsRefresh { return creds.accessToken }
        return try await refreshed(from: creds).accessToken
    }

    private func refreshed(from creds: OAuthCredentials) async throws -> OAuthCredentials {
        if let task = refreshTask { return try await task.value }
        let task = Task { try await OAuthClient.refresh(creds) }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            let new = try await task.value
            try store(new)
            return new
        } catch AuthError.refreshRejected(let reason) {
            clear()
            throw AuthError.refreshRejected(reason)
        }
    }
}
