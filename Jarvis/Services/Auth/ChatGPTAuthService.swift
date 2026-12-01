import AuthenticationServices
import Foundation
import Observation
import UIKit

/// Signs the user in with their ChatGPT subscription and hands fresh access tokens to the
/// Pi harness (`PiRuntime(credentials:)`).
@MainActor
@Observable
final class ChatGPTAuthService {
    enum Phase: Equatable {
        case signedOut
        case awaitingDeviceApproval(userCode: String, verificationURL: URL, expiresAt: Date)
        case awaitingBrowser
        case exchanging
        case signedIn(ChatGPTAccount)
    }

    private(set) var phase: Phase = .signedOut
    var lastError: String?

    @ObservationIgnored let tokens: TokenStore
    @ObservationIgnored private var loginTask: Task<Void, Never>?
    @ObservationIgnored private var webSession: ASWebAuthenticationSession?
    @ObservationIgnored private let presentationProvider = PresentationAnchorProvider()

    var isSignedIn: Bool { if case .signedIn = phase { true } else { false } }
    var account: ChatGPTAccount? { if case .signedIn(let a) = phase { a } else { nil } }

    init() {
        let initial = TokenStore.loadFromKeychain()
        tokens = TokenStore(initial: initial)
        if let creds = initial {
            phase = .signedIn(ChatGPTAccount(accountID: creds.accountID, email: creds.email, planType: creds.planType))
        }
    }

    func restore() async {
        if let creds = await tokens.current {
            phase = .signedIn(ChatGPTAccount(accountID: creds.accountID, email: creds.email, planType: creds.planType))
        }
    }

    /// Token provider for the Pi harness. Safe to call from any context.
    nonisolated func accessToken() async throws -> String {
        do {
            return try await tokens.validAccessToken()
        } catch let error as AuthError {
            if case .refreshRejected = error { await MainActor.run { self.phase = .signedOut } }
            throw error
        }
    }

    // MARK: Device code (primary)

    func startDeviceLogin() {
        cancelLogin()
        lastError = nil
        loginTask = Task {
            do {
                let code = try await OAuthClient.requestDeviceCode()
                phase = .awaitingDeviceApproval(userCode: code.userCode,
                                                verificationURL: CodexOAuth.deviceVerificationURL,
                                                expiresAt: code.expiresAt)
                let creds = try await OAuthClient.pollDeviceCode(code)
                phase = .exchanging
                try await complete(with: creds)
            } catch is CancellationError {
                if !isSignedIn { phase = .signedOut }
            } catch {
                fail(error)
            }
        }
    }

    // MARK: Browser + loopback (alternative)

    func startBrowserLogin() {
        cancelLogin()
        lastError = nil
        loginTask = Task {
            let server = LoopbackServer()
            defer { server.stop() }
            do {
                try await server.start()
                let pkce = OAuthClient.PKCE.generate()
                let state = OAuthClient.randomState()
                let redirect = CodexOAuth.loopbackRedirectURI(port: server.port)
                let url = OAuthClient.authorizeURL(redirectURI: redirect, pkce: pkce, state: state)
                phase = .awaitingBrowser

                let session = ASWebAuthenticationSession(url: url, callback: .customScheme(CodexOAuth.appCallbackScheme)) { _, error in
                    // Completion happens either via our 302 to jarvis-auth://done or user cancel.
                    if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                        Task { @MainActor in self.cancelLogin() }
                    }
                }
                session.presentationContextProvider = presentationProvider
                session.prefersEphemeralWebBrowserSession = false
                webSession = session
                session.start()

                let callback = try await server.waitForCallback()
                webSession?.cancel()
                webSession = nil
                guard callback.state == state else { throw AuthError.invalidResponse("state mismatch") }
                phase = .exchanging
                let creds = try await OAuthClient.exchangeCode(callback.code, verifier: pkce.verifier, redirectURI: redirect)
                try await complete(with: creds)
            } catch is CancellationError {
                if !isSignedIn { phase = .signedOut }
            } catch AuthError.cancelled {
                if !isSignedIn { phase = .signedOut }
            } catch {
                webSession?.cancel()
                fail(error)
            }
        }
    }

    func cancelLogin() {
        loginTask?.cancel()
        loginTask = nil
        webSession?.cancel()
        webSession = nil
        if !isSignedIn, phase != .signedOut {
            Task { await restore() }
            phase = .signedOut
        }
    }

    func signOut() async {
        cancelLogin()
        await tokens.clear()
        phase = .signedOut
    }

    private func complete(with creds: OAuthCredentials) async throws {
        try await tokens.store(creds)
        phase = .signedIn(ChatGPTAccount(accountID: creds.accountID, email: creds.email, planType: creds.planType))
    }

    private func fail(_ error: Error) {
        lastError = error.localizedDescription
        phase = .signedOut
    }
}

final class PresentationAnchorProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    @MainActor
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let window = scene?.keyWindow ?? scene?.windows.first { return window }
        return ASPresentationAnchor(windowScene: scene!)
    }
}
