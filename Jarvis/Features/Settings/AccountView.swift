import SafariServices
import SwiftUI

struct AccountView: View {
    @Environment(AppModel.self) private var app
    @State private var copied = false
    /// Approval page shown in-app so Jarvis stays active and keeps polling for the approval.
    @State private var approvalPage: ApprovalPage?

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                header
                switch app.auth.phase {
                case .signedIn(let account):
                    signedIn(account)
                case .awaitingDeviceApproval(let code, let url, let expires):
                    deviceCode(code: code, url: url, expires: expires)
                case .awaitingBrowser:
                    waiting("Finish signing in in the browser sheet…")
                case .exchanging:
                    waiting("Signing in…")
                case .signedOut:
                    signedOut
                }
                if let error = app.auth.lastError {
                    ErrorBanner(message: error) { app.auth.lastError = nil }
                }
            }
            .padding()
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .sheet(item: $approvalPage) { page in
            SafariView(url: page.url).ignoresSafeArea()
        }
        .onChange(of: app.auth.isSignedIn) { _, signedIn in
            if signedIn { approvalPage = nil }
        }
        .background { NeutralBackground() }
        .navigationTitle("ChatGPT Account")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var header: some View {
        VStack(spacing: 10) {
            Image(systemName: "bubbles.and.sparkles.fill")
                .font(.system(size: 44))
                .foregroundStyle(.white)
                .frame(width: 92, height: 92)
                .glassEffect(.regular.tint(Color.accentColor.opacity(0.35)), in: .circle)
            Text("ChatGPT Subscription").font(.title2.bold())
            Text("Jarvis talks to ChatGPT through the Pi agent harness using your Plus, Pro, Business or Enterprise plan — no API key needed.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(.top, 12)
    }

    private var signedOut: some View {
        GlassCard {
            VStack(spacing: 14) {
                Button {
                    app.auth.startDeviceLogin()
                } label: {
                    Label("Sign in with ChatGPT", systemImage: "person.badge.key.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                Button("Use browser sign-in instead") { app.auth.startBrowserLogin() }
                    .font(.footnote)
                Text("You'll get a one-time code to approve on OpenAI's site. Your tokens are stored in this device's Keychain.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
    }

    private func deviceCode(code: String, url: URL, expires: Date) -> some View {
        GlassCard {
            VStack(spacing: 16) {
                Text("Enter this code on OpenAI's sign-in page").font(.headline)
                Text(code)
                    .font(.system(size: 38, weight: .bold, design: .monospaced))
                    .kerning(3)
                    .textSelection(.enabled)
                    .padding(.vertical, 10).padding(.horizontal, 18)
                    .glassEffect(.regular, in: .rect(cornerRadius: 18, style: .continuous))
                HStack(spacing: 12) {
                    Button(copied ? "Copied" : "Copy Code", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        UIPasteboard.general.string = code
                        copied = true
                    }
                    .buttonStyle(.glass)
                    Button("Open Sign-in Page", systemImage: "safari") {
                        UIPasteboard.general.string = code
                        approvalPage = ApprovalPage(url: url)
                    }
                    .buttonStyle(.glassProminent)
                    }
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Waiting for approval…")
                    Text(expires, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.footnote)
                Button("Cancel", role: .cancel) { app.auth.cancelLogin() }
                    .font(.footnote)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func waiting(_ text: String) -> some View {
        GlassCard {
            HStack(spacing: 12) {
                ProgressView()
                Text(text)
                Spacer()
                Button("Cancel") { app.auth.cancelLogin() }
            }
        }
    }

    private func signedIn(_ account: ChatGPTAccount) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                Label {
                    Text(account.email ?? "Signed in").font(.headline)
                } icon: {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                }
                LabeledContent("Plan", value: account.planLabel)
                LabeledContent("Account", value: String(account.accountID.prefix(8)) + "…")
                Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                    app.activeConversation?.stopEverything()
                    Task { await app.auth.signOut() }
                }
                .buttonStyle(.glass)
            }
        }
        .task { await app.refreshModels() }
    }
}

private struct ApprovalPage: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// In-app Safari for OpenAI's device approval page (shares the user's Safari sign-in session).
private struct SafariView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.dismissButtonStyle = .done
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
