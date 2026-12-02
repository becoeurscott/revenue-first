import SwiftUI
import AuthenticationServices
import CryptoKit

/// Sign in with Apple and Google (POST /auth/social/{provider} on the Vaulten API). Google stays hidden until its
/// iOS client ID is set.
enum AuthProviders {
    /// Needs the "Sign in with Apple" capability (FirstRevenue.entitlements) and APPLE_CLIENT_IDS=com.vaulten.app on the API.
    /// Off until the API answers /auth/social/apple (it returns 503 SOCIAL_LOGIN_UNAVAILABLE while APPLE_BUNDLE_ID / APPLE_TEAM_ID are missing).
    static let appleEnabled = false
    /// The iOS OAuth client ID from Google Cloud ("….apps.googleusercontent.com"). Nil hides the button.
    static let googleClientID: String? = nil

    static var any: Bool { appleEnabled || googleClientID != nil }
}

/// How the current session on this phone signed in. Account deletion uses it to pick the re-authentication:
/// a password for email accounts, a fresh Apple or Google ID token for accounts that have no password.
enum SignInMethod: String {
    case email, apple, google
    private static let key = "auth.signInMethod"

    static var current: SignInMethod? {
        get { UserDefaults.standard.string(forKey: key).flatMap(SignInMethod.init) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: key) }
    }

    var displayName: String {
        switch self { case .email: "email"; case .apple: "Apple"; case .google: "Google" }
    }
}

/// Fresh Apple / Google ID tokens outside the sign-in screen (DELETE /users/me needs recent authentication).
/// Throws `CancellationError` when the person closes the Apple sheet or the Google browser.
@MainActor
enum SocialReauth {
    struct AppleProof { let idToken: String; let nonce: String }

    static func apple() async throws -> AppleProof {
        let nonce = SocialSignInButtons.randomNonce()
        let request = ASAuthorizationAppleIDProvider().createRequest()
        request.nonce = SocialSignInButtons.sha256(nonce)
        let auth = try await AppleAuthRunner().run(request)
        guard let cred = auth.credential as? ASAuthorizationAppleIDCredential,
              let token = cred.identityToken.flatMap({ String(data: $0, encoding: .utf8) }) else { throw URLError(.userAuthenticationRequired) }
        return AppleProof(idToken: token, nonce: nonce)
    }

    static func google(clientID: String) async throws -> String {
        try await GoogleOAuth.idToken(clientID: clientID)
    }

    /// ASAuthorizationController with async/await. Keeps itself alive until Apple answers.
    private final class AppleAuthRunner: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
        private var continuation: CheckedContinuation<ASAuthorization, Error>?
        private var retainSelf: AppleAuthRunner?

        func run(_ request: ASAuthorizationAppleIDRequest) async throws -> ASAuthorization {
            try await withCheckedThrowingContinuation { cont in
                continuation = cont
                retainSelf = self
                let controller = ASAuthorizationController(authorizationRequests: [request])
                controller.delegate = self
                controller.presentationContextProvider = self
                controller.performRequests()
            }
        }

        func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
            finish(.success(authorization))
        }

        func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
            finish(.failure((error as? ASAuthorizationError)?.code == .canceled ? CancellationError() : error))
        }

        func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
            UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
        }

        private func finish(_ result: Result<ASAuthorization, Error>) {
            continuation?.resume(with: result)
            continuation = nil
            retainSelf = nil
        }
    }
}

/// "Continue with Apple / Google", then an "or" divider before the email form.
struct SocialSignInButtons: View {
    @Environment(AppStore.self) private var store
    @Environment(\.colorScheme) private var scheme
    @State private var loading: String?
    @State private var error: String?
    @State private var nonce = ""

    var body: some View {
        if AuthProviders.any {
            VStack(spacing: Space.m) {
                if AuthProviders.appleEnabled {
                    SignInWithAppleButton(.continue) { request in
                        nonce = Self.randomNonce()
                        request.requestedScopes = [.fullName, .email]
                        request.nonce = Self.sha256(nonce)
                    } onCompletion: { result in
                        Task { await apple(result) }
                    }
                    .signInWithAppleButtonStyle(scheme == .dark ? .white : .black)
                    .frame(height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .disabled(loading != nil)
                }
                if let clientID = AuthProviders.googleClientID {
                    Button { Task { await google(clientID) } } label: {
                        HStack(spacing: 10) {
                            if loading == "google" { ProgressView() } else { Image(systemName: "g.circle.fill").font(.system(size: 20, weight: .bold)) }
                            Text("Continue with Google")
                        }
                    }
                    .buttonStyle(.chunky(.option(selected: false), height: 54))
                    .disabled(loading != nil)
                }
                if let error { FormErrorBanner(message: error) }
                HStack(spacing: 12) {
                    Rectangle().fill(Theme.line).frame(height: 1)
                    Text("or").font(.footnote.weight(.semibold)).foregroundStyle(Theme.faint)
                    Rectangle().fill(Theme.line).frame(height: 1)
                }
            }
            .padding(.top, Space.xl)
        }
    }

    // MARK: Apple

    private func apple(_ result: Result<ASAuthorization, Error>) async {
        switch result {
        case .failure(let e):
            if (e as? ASAuthorizationError)?.code != .canceled { error = "Apple sign-in didn't finish. Try again." }
        case .success(let auth):
            guard let cred = auth.credential as? ASAuthorizationAppleIDCredential,
                  let token = cred.identityToken.flatMap({ String(data: $0, encoding: .utf8) }) else {
                error = "Apple sign-in didn't return an account. Try again."; return
            }
            await finish("apple") {
                try await AuthAPI.signInWithApple(identityToken: token, nonce: nonce,
                                                  firstName: cred.fullName?.givenName, lastName: cred.fullName?.familyName)
            }
        }
    }

    // MARK: Google (OAuth 2 + PKCE in the system browser sheet; no SDK)

    private func google(_ clientID: String) async {
        loading = "google"
        defer { loading = nil }
        do {
            let idToken = try await GoogleOAuth.idToken(clientID: clientID)
            await finish("google") { try await AuthAPI.signInWithGoogle(idToken: idToken) }
        } catch is CancellationError {
        } catch {
            self.error = "Google sign-in didn't finish. Try again."
        }
    }

    // MARK: Shared

    private func finish(_ provider: String, _ signIn: () async throws -> AuthUser) async {
        loading = provider
        error = nil
        defer { loading = nil }
        do {
            let user = try await signIn()
            let enrollment = try? await PathsAPI.myEnrollment()
            Haptics.notify(.success)
            Monitoring.track("signed_in", ["method": provider])
            store.signedIn(user, enrollment: enrollment ?? nil, method: SignInMethod(rawValue: provider) ?? .email)
        } catch {
            Haptics.notify(.error)
            let name = provider == "apple" ? "Apple" : "Google"
            Monitoring.track("social_sign_in_failed", ["method": provider, "code": (error as? APIError)?.code ?? "unknown"])
            self.error = (error as? APIError)?.code == "SOCIAL_LOGIN_UNAVAILABLE"
                ? "Sign in with \(name) isn't available right now. Use your email for now."
                : "We couldn't sign you in with \(name). Try again or use email."
        }
    }

    static func randomNonce(length: Int = 32) -> String {
        let chars = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVXYZabcdefghijklmnopqrstuvwxyz-._")
        return String((0..<length).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    static func sha256(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }
}

private extension Data {
    var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
}

/// Google OAuth 2 + PKCE in the system browser sheet (no SDK). Returns a Google ID token.
@MainActor
private enum GoogleOAuth {
    static func idToken(clientID: String) async throws -> String {
        let scheme = clientID.components(separatedBy: ".").reversed().joined(separator: ".")
        let redirect = "\(scheme):/oauth2redirect"
        let verifier = SocialSignInButtons.randomNonce(length: 64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            .init(name: "client_id", value: clientID), .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"), .init(name: "scope", value: "openid email profile"),
            .init(name: "code_challenge", value: challenge), .init(name: "code_challenge_method", value: "S256"),
        ]
        let callback: URL
        do { callback = try await WebAuth.start(url: c.url!, scheme: scheme) }
        catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin { throw CancellationError() }
        guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value else {
            throw URLError(.userAuthenticationRequired)
        }
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [.init(name: "code", value: code), .init(name: "client_id", value: clientID), .init(name: "code_verifier", value: verifier),
                           .init(name: "grant_type", value: "authorization_code"), .init(name: "redirect_uri", value: redirect)]
        req.httpBody = form.percentEncodedQuery?.data(using: .utf8)
        struct TokenResponse: Decodable { let id_token: String }
        let (data, _) = try await URLSession.shared.data(for: req)
        return try JSONDecoder().decode(TokenResponse.self, from: data).id_token
    }
}

/// async wrapper around ASWebAuthenticationSession.
@MainActor
private enum WebAuth {
    private static let anchor = Anchor()
    private static var session: ASWebAuthenticationSession?

    static func start(url: URL, scheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
                if let callback { cont.resume(returning: callback) } else { cont.resume(throwing: error ?? URLError(.cancelled)) }
            }
            s.presentationContextProvider = anchor
            s.prefersEphemeralWebBrowserSession = false
            session = s
            s.start()
        }
    }

    private final class Anchor: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
        }
    }
}
