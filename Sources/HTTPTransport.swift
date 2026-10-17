import Foundation
import CryptoKit
import FlyingFox

// MARK: - Token store (persisted across restarts)

actor TokenStore {
    private var tokens: Set<String>
    private let filePath: String

    init(filePath: String = "./tokens.json") {
        self.filePath = filePath
        if let data = FileManager.default.contents(atPath: filePath),
           let array = try? JSONDecoder().decode([String].self, from: data) {
            self.tokens = Set(array)
        } else {
            self.tokens = []
        }
    }

    func isValid(_ token: String) -> Bool {
        tokens.contains(token)
    }

    func insert(_ token: String) {
        tokens.insert(token)
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(Array(tokens)) {
            (data as NSData).write(toFile: filePath, atomically: true)
        }
    }
}

// MARK: - Pending authorization codes (PKCE)

actor PendingCodeStore {
    private struct Entry {
        let codeChallenge: String
        let expiresAt: Date
    }

    private var codes: [String: Entry] = [:]

    func set(code: String, codeChallenge: String) {
        codes[code] = Entry(codeChallenge: codeChallenge, expiresAt: Date().addingTimeInterval(5 * 60))
    }

    /// Consumes and returns the stored codeChallenge, or nil if missing/expired.
    func consume(code: String) -> String? {
        guard let entry = codes.removeValue(forKey: code) else { return nil }
        guard Date() < entry.expiresAt else { return nil }
        return entry.codeChallenge
    }
}

// MARK: - HTTP Transport

struct HTTPTransport: Sendable {
    let server: MCPServer
    let port: UInt16
    let password: String

    func run() async throws {
        let httpServer = HTTPServer(port: port)
        let tokenStore = TokenStore()
        let codeStore = PendingCodeStore()

        // Health (unauthenticated)
        await httpServer.appendRoute("GET /health") { _ in
            HTTPResponse(
                statusCode: .ok,
                headers: [.contentType: "application/json"],
                body: Data(#"{"status":"ok"}"#.utf8)
            )
        }

        // Favicon — Lucide-style lightning bolt on indigo background
        // Claude Code Desktop fetches this to show as the connector icon
        let faviconSVG = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32" width="32" height="32">
          <rect width="32" height="32" rx="7" fill="#6366f1"/>
          <g transform="translate(4,4)" fill="none" stroke="white" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <path d="M13 2L3 14h9l-1 8 10-12h-9l1-8z"/>
          </g>
        </svg>
        """
        await httpServer.appendRoute("GET /favicon.ico") { _ in
            HTTPResponse(
                statusCode: .ok,
                headers: [.contentType: "image/svg+xml"],
                body: Data(faviconSVG.utf8)
            )
        }
        await httpServer.appendRoute("GET /favicon.svg") { _ in
            HTTPResponse(
                statusCode: .ok,
                headers: [.contentType: "image/svg+xml"],
                body: Data(faviconSVG.utf8)
            )
        }

        // OAuth discovery: protected resource metadata (RFC 9728)
        await httpServer.appendRoute("GET /.well-known/oauth-protected-resource") { req in
            let base = Self.externalBase(req)
            let body = try JSONSerialization.data(withJSONObject: [
                "resource": base,
                "authorization_servers": [base]
            ])
            return HTTPResponse(statusCode: .ok, headers: [.contentType: "application/json"], body: body)
        }

        // OAuth discovery: authorization server metadata
        await httpServer.appendRoute("GET /.well-known/oauth-authorization-server") { req in
            let base = Self.externalBase(req)
            let body = try JSONSerialization.data(withJSONObject: [
                "issuer": base,
                "authorization_endpoint": "\(base)/oauth/authorize",
                "token_endpoint": "\(base)/oauth/token",
                "registration_endpoint": "\(base)/oauth/register",
                "response_types_supported": ["code"],
                "grant_types_supported": ["authorization_code"],
                "code_challenge_methods_supported": ["S256"]
            ])
            return HTTPResponse(statusCode: .ok, headers: [.contentType: "application/json"], body: body)
        }

        // Dynamic client registration (RFC 7591)
        await httpServer.appendRoute("POST /oauth/register") { (req: HTTPRequest) in
            var clientInfo: [String: Any] = [:]
            let bodyData = try await req.bodyData
            if let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                clientInfo = json
            }
            let clientId = Self.randomHex(16)
            clientInfo["client_id"] = clientId
            clientInfo["client_id_issued_at"] = Int(Date().timeIntervalSince1970)
            log("[oauth] Client registered: \(clientId)")
            let responseBody = try JSONSerialization.data(withJSONObject: clientInfo)
            return HTTPResponse(
                statusCode: HTTPStatusCode(201, phrase: "Created"),
                headers: [.contentType: "application/json"],
                body: responseBody
            )
        }

        // Authorization — GET: show password form
        await httpServer.appendRoute("GET /oauth/authorize") { req in
            guard let redirectUri = req.query["redirect_uri"],
                  let codeChallenge = req.query["code_challenge"] else {
                return HTTPResponse(
                    statusCode: .badRequest,
                    headers: [.contentType: "text/plain; charset=utf-8"],
                    body: Data("Missing required parameters".utf8)
                )
            }
            let state = req.query["state"] ?? ""
            let method = req.query["code_challenge_method"] ?? "S256"
            let clientId = req.query["client_id"] ?? ""
            let html = Self.authPage(redirectUri: redirectUri, state: state,
                                     codeChallenge: codeChallenge, codeChallengeMethod: method,
                                     clientId: clientId)
            return HTTPResponse(
                statusCode: .ok,
                headers: [.contentType: "text/html; charset=utf-8"],
                body: Data(html.utf8)
            )
        }

        // Authorization — POST: validate password, redirect with auth code
        await httpServer.appendRoute("POST /oauth/authorize") { [password] req in
            let bodyData = try await req.bodyData
            let params = Self.parseFormBody(bodyData)

            guard let redirectUri = params["redirect_uri"] else {
                return HTTPResponse(statusCode: .badRequest, headers: [.contentType: "text/plain; charset=utf-8"],
                                    body: Data("Missing redirect_uri".utf8))
            }
            let submittedPassword = params["password"] ?? ""
            let state = params["state"] ?? ""
            let codeChallenge = params["code_challenge"] ?? ""
            let method = params["code_challenge_method"] ?? "S256"
            let clientId = params["client_id"] ?? ""

            guard submittedPassword == password else {
                log("[oauth] Failed authorization attempt")
                let html = Self.authPage(redirectUri: redirectUri, state: state,
                                         codeChallenge: codeChallenge, codeChallengeMethod: method,
                                         clientId: clientId, error: "Incorrect password. Please try again.")
                return HTTPResponse(statusCode: .ok, headers: [.contentType: "text/html; charset=utf-8"],
                                    body: Data(html.utf8))
            }

            let code = Self.randomHex(32)
            await codeStore.set(code: code, codeChallenge: codeChallenge)

            guard var dest = URLComponents(string: redirectUri) else {
                return HTTPResponse(statusCode: .badRequest, headers: [.contentType: "text/plain; charset=utf-8"],
                                    body: Data("Invalid redirect_uri".utf8))
            }
            var items = dest.queryItems ?? []
            items.append(URLQueryItem(name: "code", value: code))
            if !state.isEmpty { items.append(URLQueryItem(name: "state", value: state)) }
            dest.queryItems = items

            log("[oauth] Password accepted, redirecting with code")
            return HTTPResponse(
                statusCode: HTTPStatusCode(302, phrase: "Found"),
                headers: [HTTPHeader("Location"): dest.string ?? redirectUri],
                body: Data()
            )
        }

        // Token endpoint: verify PKCE, issue access token
        await httpServer.appendRoute("POST /oauth/token") { req in
            let bodyData = try await req.bodyData
            let params = Self.parseFormBody(bodyData)

            guard params["grant_type"] == "authorization_code" else {
                return HTTPResponse(statusCode: .badRequest, headers: [.contentType: "application/json"],
                                    body: Data(#"{"error":"unsupported_grant_type"}"#.utf8))
            }

            let code = params["code"] ?? ""
            let codeVerifier = params["code_verifier"] ?? ""

            guard let storedChallenge = await codeStore.consume(code: code) else {
                return HTTPResponse(statusCode: .badRequest, headers: [.contentType: "application/json"],
                                    body: Data(#"{"error":"invalid_grant"}"#.utf8))
            }

            let digest = Self.sha256Base64URL(codeVerifier)
            guard digest == storedChallenge else {
                log("[oauth] PKCE verification failed")
                return HTTPResponse(statusCode: .badRequest, headers: [.contentType: "application/json"],
                                    body: Data(#"{"error":"invalid_grant"}"#.utf8))
            }

            let token = Self.randomHex(32)
            await tokenStore.insert(token)
            log("[oauth] Token issued")

            let body = try JSONSerialization.data(withJSONObject: ["access_token": token, "token_type": "bearer"])
            return HTTPResponse(statusCode: .ok, headers: [.contentType: "application/json"], body: body)
        }

        // MCP endpoint (OAuth bearer token required)
        // Share authentication and request handling between the root URL and
        // the existing /mcp endpoint used by Claude and other MCP clients.
        let mcpHandler: @Sendable (HTTPRequest) async throws -> HTTPResponse = { [server] req in
            log("[http] --> POST \(req.path)")

            let authHeader = req.headers[HTTPHeader("Authorization")] ?? ""
            let token = authHeader.hasPrefix("Bearer ") ? String(authHeader.dropFirst(7)) : ""

            guard await tokenStore.isValid(token) else {
                log("[http] 401 Unauthorized")
                let base = Self.externalBase(req)
                let wwwAuth = "Bearer realm=\"\(base)\", resource_metadata=\"\(base)/.well-known/oauth-protected-resource\""
                return HTTPResponse(
                    statusCode: .unauthorized,
                    headers: [
                        .contentType: "application/json",
                        HTTPHeader("WWW-Authenticate"): wwwAuth
                    ],
                    body: Data(#"{"error":"Unauthorized"}"#.utf8)
                )
            }

            let contentType = req.headers[HTTPHeader("Content-Type")]
            guard let ct = contentType, ct.contains("application/json") else {
                log("[http] 415 Unsupported Content-Type: \(contentType ?? "none")")
                return HTTPResponse(
                    statusCode: HTTPStatusCode(415, phrase: "Unsupported Media Type"),
                    headers: [.contentType: "application/json"],
                    body: Data(#"{"error":"Content-Type must be application/json"}"#.utf8)
                )
            }

            let requestData = try await req.bodyData
            guard !requestData.isEmpty else {
                log("[http] 400 Empty request body")
                return HTTPResponse(
                    statusCode: .badRequest,
                    headers: [.contentType: "application/json"],
                    body: Data(#"{"jsonrpc":"2.0","id":-1,"error":{"code":-32700,"message":"Empty request body"}}"#.utf8)
                )
            }

            let startTime = CFAbsoluteTimeGetCurrent()
            guard let responseData = server.handleRequest(requestData) else {
                log("[http] 202 Notification (no response)")
                return HTTPResponse(statusCode: .accepted)
            }
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
            log("[http] 200 OK (\(elapsed)ms, \(responseData.count) bytes)")

            return HTTPResponse(
                statusCode: .ok,
                headers: [.contentType: "application/json"],
                body: responseData
            )
        }

        await httpServer.appendRoute("POST /", handler: mcpHandler)
        await httpServer.appendRoute("POST /mcp", handler: mcpHandler)

        log("[server] Listening on port \(port)")
        log("[server] MCP endpoint: http://localhost:\(port)/ (also /mcp)")
        log("[server] Health check: http://localhost:\(port)/health")

        try await httpServer.run()
    }

    // MARK: - Helpers

    private static func externalBase(_ request: HTTPRequest) -> String {
        let proto = request.headers[HTTPHeader("x-forwarded-proto")] ?? "http"
        let host = request.headers[HTTPHeader("host")] ?? "localhost"
        return "\(proto)://\(host)"
    }

    private static func randomHex(_ byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Base64URL(_ input: String) -> String {
        let data = Data(input.utf8)
        let hash = SHA256.hash(data: data)
        return Data(hash).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func parseFormBody(_ data: Data) -> [String: String] {
        guard let string = String(data: data, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for pair in string.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                let key = String(parts[0]).removingPercentEncoding ?? String(parts[0])
                let value = String(parts[1])
                    .replacingOccurrences(of: "+", with: " ")
                    .removingPercentEncoding ?? String(parts[1])
                result[key] = value
            }
        }
        return result
    }

    private static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func authPage(
        redirectUri: String,
        state: String,
        codeChallenge: String,
        codeChallengeMethod: String,
        clientId: String,
        error: String? = nil
    ) -> String {
        let errorHtml = error.map { "<p class=\"error\">\(htmlEscape($0))</p>" } ?? ""
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Apple Events MCP \u{2014} Authorize</title>
          <style>
            *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
            body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
                   background: #f5f5f5; display: flex; align-items: center;
                   justify-content: center; min-height: 100vh; }
            .card { background: white; border-radius: 12px; padding: 2rem;
                    box-shadow: 0 4px 24px rgba(0,0,0,.08); width: 100%; max-width: 360px; }
            h1 { font-size: 1.2rem; margin-bottom: .25rem; }
            p  { font-size: .875rem; color: #666; margin-bottom: 1.5rem; }
            label { display: block; font-size: .875rem; font-weight: 500; margin-bottom: .4rem; }
            input[type=password] { width: 100%; padding: .6rem .8rem; border: 1px solid #ddd;
                                   border-radius: 8px; font-size: 1rem; outline: none; }
            input[type=password]:focus { border-color: #6366f1; box-shadow: 0 0 0 3px rgba(99,102,241,.15); }
            .error { color: #dc2626; font-size: .875rem; margin-bottom: 1rem; }
            button { width: 100%; margin-top: 1rem; padding: .65rem; background: #6366f1;
                     color: white; border: none; border-radius: 8px; font-size: 1rem;
                     cursor: pointer; font-weight: 500; }
            button:hover { background: #4f46e5; }
          </style>
        </head>
        <body>
          <div class="card">
            <h1>Apple Events MCP</h1>
            <p>Enter your password to authorize access.</p>
            \(errorHtml)
            <form method="POST" action="/oauth/authorize">
              <input type="hidden" name="redirect_uri" value="\(htmlEscape(redirectUri))">
              <input type="hidden" name="state" value="\(htmlEscape(state))">
              <input type="hidden" name="code_challenge" value="\(htmlEscape(codeChallenge))">
              <input type="hidden" name="code_challenge_method" value="\(htmlEscape(codeChallengeMethod))">
              <input type="hidden" name="client_id" value="\(htmlEscape(clientId))">
              <label for="password">Password</label>
              <input type="password" id="password" name="password" autofocus autocomplete="current-password">
              <button type="submit">Authorize</button>
            </form>
          </div>
        </body>
        </html>
        """
    }
}
