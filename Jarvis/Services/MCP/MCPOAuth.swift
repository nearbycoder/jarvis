import AuthenticationServices
import CryptoKit
import Foundation

/// OAuth for remote MCP servers, following the MCP authorization spec (2025-11-25):
/// protected-resource metadata (RFC 9728) → authorization-server metadata (RFC 8414 / OIDC) →
/// dynamic client registration (RFC 7591) → authorization code + PKCE (S256) with a resource
/// indicator (RFC 8707) → refresh. The redirect is a loopback URI caught by an in-app listener,
/// which every registration-capable server we tested accepts (custom schemes often aren't).
enum MCPOAuth {
    static let loopbackPorts: [UInt16] = [33418, 33419, 33420]
    static let callbackPath = "/oauth/callback"
    static func redirectURI(port: UInt16) -> String { "http://127.0.0.1:\(port)\(callbackPath)" }
    static var allRedirectURIs: [String] { loopbackPorts.map(redirectURI(port:)) }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()

    // MARK: Models

    struct Registration: Codable, Sendable, Equatable {
        var clientID: String
        var clientSecret: String?
        var tokenAuthMethod: String
        var authorizationEndpoint: URL
        var tokenEndpoint: URL
        var resource: String
        var scope: String?
        var issuer: String?
    }

    struct Tokens: Codable, Sendable, Equatable {
        var accessToken: String
        var refreshToken: String?
        var expiresAt: Date?
        var scope: String?

        func expiresSoon(within seconds: TimeInterval = 300) -> Bool {
            guard let expiresAt else { return false }
            return expiresAt.timeIntervalSinceNow < seconds
        }
    }

    /// What a 401 from the MCP server told us.
    struct Challenge: Sendable, Equatable {
        var resourceMetadataURL: URL?
        var scope: String?

        init(resourceMetadataURL: URL? = nil, scope: String? = nil) {
            self.resourceMetadataURL = resourceMetadataURL
            self.scope = scope
        }

        /// Parses `WWW-Authenticate: Bearer resource_metadata="…", scope="…"`.
        init(wwwAuthenticate header: String) {
            func param(_ name: String) -> String? {
                guard let range = header.range(of: #"\b\#(name)\s*=\s*"([^"]*)""#, options: .regularExpression) else { return nil }
                let match = String(header[range])
                guard let open = match.firstIndex(of: "\"") else { return nil }
                return String(match[match.index(after: open)...].dropLast())
            }
            resourceMetadataURL = param("resource_metadata").flatMap(URL.init(string:))
            scope = param("scope").flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    // MARK: Discovery + registration

    /// Discovers the authorization server and registers Jarvis as a public client.
    static func register(serverURL: URL, challenge: Challenge) async throws -> Registration {
        // 1. Protected resource metadata.
        var prm: [String: Any]?
        if let url = challenge.resourceMetadataURL { prm = try? await getJSON(url) }
        if prm == nil {
            for candidate in wellKnown(serverURL, "oauth-protected-resource") {
                if let json = try? await getJSON(candidate) { prm = json; break }
            }
        }
        let authServer = (prm?["authorization_servers"] as? [String])?.first.flatMap(URL.init(string:))
            ?? origin(of: serverURL)
        let resource = (prm?["resource"] as? String) ?? canonicalResource(serverURL)
        let scope = challenge.scope
            ?? (prm?["scopes_supported"] as? [String]).flatMap { $0.isEmpty ? nil : $0.joined(separator: " ") }

        // 2. Authorization server metadata.
        var asMeta: [String: Any]?
        for candidate in authServerMetadataURLs(authServer) {
            if let json = try? await getJSON(candidate), json["token_endpoint"] != nil { asMeta = json; break }
        }
        guard let asMeta,
              let authorize = (asMeta["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
              let token = (asMeta["token_endpoint"] as? String).flatMap(URL.init(string:)) else {
            throw MCPAuthError.discoveryFailed(authServer.absoluteString)
        }
        if let methods = asMeta["code_challenge_methods_supported"] as? [String], !methods.contains("S256") {
            throw MCPAuthError.unsupported("The server doesn't support PKCE (S256).")
        }

        // 3. Dynamic client registration.
        guard let registrationURL = (asMeta["registration_endpoint"] as? String).flatMap(URL.init(string:)) else {
            throw MCPAuthError.registrationUnsupported
        }
        var body: [String: Any] = [
            "client_name": "Jarvis",
            "redirect_uris": allRedirectURIs,
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
            "application_type": "native",
        ]
        if let scope { body["scope"] = scope }
        var request = URLRequest(url: registrationURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await OAuthClient.sendRetrying(request, using: session)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientID = json["client_id"] as? String else {
            throw MCPAuthError.http("Client registration failed", status, String(decoding: data.prefix(300), as: UTF8.self))
        }
        let secret = json["client_secret"] as? String
        let method = (json["token_endpoint_auth_method"] as? String) ?? (secret == nil ? "none" : "client_secret_basic")
        return Registration(clientID: clientID, clientSecret: secret, tokenAuthMethod: method,
                            authorizationEndpoint: authorize, tokenEndpoint: token, resource: resource,
                            scope: scope, issuer: asMeta["issuer"] as? String)
    }

    // MARK: Authorization code flow

    @MainActor
    static func authorize(_ registration: Registration,
                          presentation: ASWebAuthenticationPresentationContextProviding) async throws -> Tokens {
        let server = LoopbackServer(ports: loopbackPorts, callbackPath: callbackPath)
        try await server.start()
        defer { server.stop() }
        let redirect = redirectURI(port: server.port)
        let pkce = OAuthClient.PKCE.generate()
        let state = OAuthClient.randomState()

        var components = URLComponents(url: registration.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        var items = components.queryItems ?? []
        items += [
            .init(name: "response_type", value: "code"),
            .init(name: "client_id", value: registration.clientID),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "code_challenge", value: pkce.challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
            .init(name: "resource", value: registration.resource),
        ]
        if let scope = registration.scope { items.append(.init(name: "scope", value: scope)) }
        components.queryItems = items
        guard let url = components.url else { throw MCPAuthError.unsupported("Invalid authorization URL") }

        let webSession = ASWebAuthenticationSession(url: url, callback: .customScheme(CodexOAuth.appCallbackScheme)) { _, error in
            if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                server.cancel()
            }
        }
        webSession.presentationContextProvider = presentation
        webSession.prefersEphemeralWebBrowserSession = false
        webSession.start()
        defer { webSession.cancel() }

        let callback = try await server.waitForCallback()
        guard callback.state == state else { throw MCPAuthError.unsupported("State mismatch") }
        return try await tokenRequest(registration, form: [
            "grant_type": "authorization_code",
            "code": callback.code,
            "redirect_uri": redirect,
            "code_verifier": pkce.verifier,
        ], previous: nil)
    }

    static func refresh(_ registration: Registration, tokens: Tokens) async throws -> Tokens {
        guard let refreshToken = tokens.refreshToken else { throw MCPAuthError.signInRequired }
        return try await tokenRequest(registration, form: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
        ], previous: tokens)
    }

    private static func tokenRequest(_ registration: Registration, form: [String: String], previous: Tokens?) async throws -> Tokens {
        var form = form
        form["resource"] = registration.resource
        var request = URLRequest(url: registration.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch (registration.tokenAuthMethod, registration.clientSecret) {
        case ("client_secret_basic", let secret?):
            let basic = Data("\(formEscape(registration.clientID)):\(formEscape(secret))".utf8).base64EncodedString()
            request.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        case ("client_secret_post", let secret?):
            form["client_id"] = registration.clientID
            form["client_secret"] = secret
        default:
            form["client_id"] = registration.clientID
        }
        request.httpBody = Data(OAuthClient.formEncode(form).utf8)
        let (data, response) = try await OAuthClient.sendRetrying(request, using: session)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String else {
            if previous != nil, (400..<500).contains(status) { throw MCPAuthError.signInRequired }
            throw MCPAuthError.http("Token request failed", status, String(decoding: data.prefix(300), as: UTF8.self))
        }
        let expiresIn = (json["expires_in"] as? Double) ?? (json["expires_in"] as? String).flatMap(Double.init)
        return Tokens(accessToken: access,
                      refreshToken: (json["refresh_token"] as? String) ?? previous?.refreshToken,
                      expiresAt: expiresIn.map { Date().addingTimeInterval($0) },
                      scope: (json["scope"] as? String) ?? previous?.scope)
    }

    // MARK: Helpers

    private static func getJSON(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("2025-11-25", forHTTPHeaderField: "MCP-Protocol-Version")
        let (data, response) = try await OAuthClient.sendRetrying(request, using: session, attempts: 2)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MCPAuthError.discoveryFailed(url.absoluteString)
        }
        return json
    }

    static func origin(of url: URL) -> URL {
        var c = URLComponents()
        c.scheme = url.scheme
        c.host = url.host()
        c.port = url.port
        return c.url ?? url
    }

    /// RFC 8707 canonical URI: lowercase scheme/host, no fragment, no trailing slash.
    static func canonicalResource(_ url: URL) -> String {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false) ?? URLComponents()
        c.scheme = c.scheme?.lowercased()
        c.host = c.host?.lowercased()
        c.fragment = nil
        var s = c.string ?? url.absoluteString
        if s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// `/.well-known/<kind>/<path>` first (path-aware), then the root.
    static func wellKnown(_ url: URL, _ kind: String) -> [URL] {
        let root = origin(of: url).absoluteString
        let path = url.path().hasSuffix("/") ? String(url.path().dropLast()) : url.path()
        var urls: [URL] = []
        if !path.isEmpty, path != "/" { urls.append(URL(string: "\(root)/.well-known/\(kind)\(path)")!) }
        urls.append(URL(string: "\(root)/.well-known/\(kind)")!)
        return urls
    }

    static func authServerMetadataURLs(_ issuer: URL) -> [URL] {
        let root = origin(of: issuer).absoluteString
        let path = issuer.path().hasSuffix("/") ? String(issuer.path().dropLast()) : issuer.path()
        if path.isEmpty || path == "/" {
            return ["\(root)/.well-known/oauth-authorization-server", "\(root)/.well-known/openid-configuration"]
                .compactMap(URL.init(string:))
        }
        return ["\(root)/.well-known/oauth-authorization-server\(path)",
                "\(root)/.well-known/openid-configuration\(path)",
                "\(root)\(path)/.well-known/openid-configuration"].compactMap(URL.init(string:))
    }

    private static func formEscape(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

enum MCPAuthError: LocalizedError, Equatable {
    case signInRequired
    case registrationUnsupported
    case discoveryFailed(String)
    case unsupported(String)
    case http(String, Int, String)

    var errorDescription: String? {
        switch self {
        case .signInRequired: "Sign in to this server to use its tools."
        case .registrationUnsupported:
            "This server doesn't support automatic app sign-in. Add an access token as an Authorization header instead."
        case .discoveryFailed(let where_): "Couldn't find the server's sign-in configuration (\(where_))."
        case .unsupported(let message): message
        case .http(let what, let status, let body): "\(what) (HTTP \(status)). \(body)"
        }
    }
}
