import AppKit
import Foundation

/// Sign-in for the web UI. Same flows, same AuthManager calls and the same
/// analytics events as the SwiftUI `AuthView`, so the backend sees no
/// difference: OAuth (Google, GitHub, Apple), email + password with
/// verification, and passwordless email codes.
extension WebUIBridge {

    struct AuthProvider: Encodable, Equatable {
        let id: String
        let title: String
    }

    struct AuthResult: Encodable, Equatable {
        /// "signedIn" | "verifyEmail" | "codeSent" | "sent" | "cancelled"
        let status: String
    }

    static func authProviders() -> [AuthProvider] {
        AuthManager.OAuthProvider.allCases.map { AuthProvider(id: $0.rawValue, title: $0.rawValue == "github" ? "GitHub" : $0.rawValue.capitalized) }
    }

    static func cleanEmail(_ params: [String: Any]) -> String {
        ((params["email"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanCode(_ params: [String: Any]) -> String {
        ((params["code"] as? String) ?? "").filter { !$0.isWhitespace }
    }

    private struct OAuthParams: Decodable {
        var provider: String?
    }

    private struct PasswordParams: Decodable {
        var password: String?
    }

    func handleAuth(method: String, params: [String: Any]) async throws -> any Encodable {
        // Cancelling never needs the app state.
        if method == RPCMethod.authCancel.rawValue {
            cancelAuthAttempt()
            return OK(ok: true)
        }
        let appState = try requireAppState()
        let auth = appState.authManager
        switch method {
        case "auth.providers":
            return Self.authProviders()
        case "auth.state":
            return ["signedIn": auth.isLoggedIn]
        case "auth.openAccount":
            guard let authBase = AppRuntime.appEnvironment.configuredAuthBaseURL() else {
                throw BridgeError(errorDescription: "Hosted authentication service is not configured.")
            }
            NSWorkspace.shared.open(authBase.appending(path: "account"))
            return OK(ok: true)
        case "auth.close":
            appState.authWindowController.dismiss()
            return OK(ok: true)
        case "auth.oauth":
            let p = try BridgeParams.decode(OAuthParams.self, from: params, errorDescription: "Unknown sign-in provider.")
            guard let raw = p.provider, let provider = AuthManager.OAuthProvider(rawValue: raw) else {
                throw BridgeError(errorDescription: "Unknown sign-in provider.")
            }
            return try await runAuth(method: "oauth_\(provider.rawValue)") {
                try await auth.signInWithOAuth(provider: provider)
                await appState.completeNativeSignIn()
                return AuthResult(status: "signedIn")
            }
        case "auth.password":
            let email = Self.cleanEmail(params)
            let password = try BridgeParams.decode(PasswordParams.self, from: params).password ?? ""
            return try await runAuth(method: "password") {
                switch try await auth.signInWithEmail(email: email, password: password) {
                case .signedIn:
                    await appState.completeNativeSignIn()
                    return AuthResult(status: "signedIn")
                case .needsEmailVerification:
                    return AuthResult(status: "verifyEmail")
                }
            }
        case "auth.verifyEmail":
            return try await runAuth(method: "email_verification_code") {
                try await auth.verifyEmailCode(email: Self.cleanEmail(params), code: Self.cleanCode(params))
                await appState.completeNativeSignIn()
                return AuthResult(status: "signedIn")
            }
        case "auth.resendVerification":
            return try await runAuth(method: "resend_verification_code") {
                try await auth.resendEmailVerificationCode(email: Self.cleanEmail(params))
                return AuthResult(status: "sent")
            }
        case "auth.sendCode":
            return try await runAuth(method: "send_sign_in_code") {
                try await auth.sendSignInCode(email: Self.cleanEmail(params))
                return AuthResult(status: "codeSent")
            }
        case "auth.verifyCode":
            return try await runAuth(method: "sign_in_code") {
                try await auth.verifySignInCode(email: Self.cleanEmail(params), code: Self.cleanCode(params))
                await appState.completeNativeSignIn()
                return AuthResult(status: "signedIn")
            }
        default:
            throw BridgeError(errorDescription: "Unknown method \(method)")
        }
    }

    /// One auth attempt at a time, cancellable from the page or by closing the
    /// window; analytics match the SwiftUI sign-in.
    private func runAuth(method: String, _ action: @escaping @MainActor () async throws -> AuthResult) async throws -> AuthResult {
        let appState = try requireAppState()
        cancelAuthAttempt()
        appState.analyticsManager.capture("auth_method_attempted", properties: ["method": method])
        let attempt = Task { @MainActor in try await action() }
        authAttempt = attempt
        defer { if authAttempt == attempt { authAttempt = nil } }
        do {
            let result = try await attempt.value
            appState.analyticsManager.capture("auth_method_succeeded", properties: ["method": method])
            return result
        } catch is CancellationError {
            appState.analyticsManager.capture("auth_method_cancelled", properties: ["method": method])
            return AuthResult(status: "cancelled")
        } catch {
            if attempt.isCancelled {
                appState.analyticsManager.capture("auth_method_cancelled", properties: ["method": method])
                return AuthResult(status: "cancelled")
            }
            var properties = AnalyticsEventSanitizer.errorProperties(for: error)
            properties["method"] = method
            appState.analyticsManager.capture("auth_method_failed", properties: properties)
            throw BridgeError(errorDescription: error.userFacingAuthMessage)
        }
    }

    func cancelAuthAttempt() {
        authAttempt?.cancel()
        authAttempt = nil
    }
}
