import Foundation
import SwiftData

/// A canvas app: a self-contained HTML/CSS/JS page the agent (or the user) builds. Every app belongs to
/// one assistant: it lives in that assistant's app library, up to `maxPinned` sit on its app rail, and
/// only that assistant's tools see and change it (by id).
@Model
final class CanvasApp {
    var id: UUID = UUID()
    /// Short, stable id the agent uses (`read_app`, `update_app`).
    var shortID: String = ""
    var name: String = "App"
    var summary: String = ""
    var symbol: String = "app.fill"
    var tintName: String = AssistantTint.blue.rawValue
    var html: String = ""
    var version: Int = 1
    var pinned: Bool = false
    var pinOrder: Int = 0
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    /// The assistant that owns it (made it, or it was moved to). Named for the first schema version.
    var creatorAssistantID: UUID?

    @Relationship(deleteRule: .cascade, inverse: \CanvasAppVersion.app)
    var versions: [CanvasAppVersion] = []

    init(name: String, summary: String = "", symbol: String = "app.fill", tint: AssistantTint = .blue, html: String,
         creatorAssistantID: UUID? = nil) {
        self.id = UUID()
        self.shortID = Self.makeShortID()
        self.name = name
        self.summary = summary
        self.symbol = symbol
        self.tintName = tint.rawValue
        self.html = html
        self.creatorAssistantID = creatorAssistantID
        self.createdAt = Date()
        self.updatedAt = Date()
    }

    var tint: AssistantTint { AssistantTint(rawValue: tintName) ?? .blue }

    static func makeShortID() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        return String((0..<6).map { _ in alphabet.randomElement()! })
    }

    /// Older versions, newest first.
    var history: [CanvasAppVersion] { versions.sorted { $0.version > $1.version } }

    static let maxVersions = 40
    /// Pinned apps per assistant (its app rail).
    static let maxPinned = 4

    var ownerID: UUID? {
        get { creatorAssistantID }
        set { creatorAssistantID = newValue }
    }

    /// An assistant's pinned apps, in rail order.
    @MainActor
    static func pinned(owner: UUID?, in context: ModelContext) -> [CanvasApp] {
        let all = (try? context.fetch(FetchDescriptor<CanvasApp>(predicate: #Predicate { $0.pinned },
                                                                  sortBy: [SortDescriptor(\.pinOrder)]))) ?? []
        return all.filter { $0.creatorAssistantID == owner }
    }

    /// Pins it to its assistant's rail. When the rail is full it isn't pinned and the pinned apps are
    /// returned instead, so the caller can pick one to replace (`replacing:`).
    @MainActor
    @discardableResult
    func pin(in context: ModelContext, replacing old: CanvasApp? = nil) -> [CanvasApp]? {
        guard !pinned else { return nil }
        var others = Self.pinned(owner: ownerID, in: context)
        if let old, others.contains(where: { $0 === old }) {
            old.pinned = false
            others.removeAll { $0 === old }
            pinned = true
            pinOrder = old.pinOrder
            return nil
        }
        guard others.count < Self.maxPinned else { return others }
        pinned = true
        pinOrder = (others.map(\.pinOrder).max() ?? 0) + 1
        return nil
    }

    /// Gives apps without a (living) owner to the first assistant and trims rails over the limit.
    /// Runs at launch (apps made before they belonged to assistants) and after an assistant is deleted.
    @MainActor
    static func normalizeOwnership(in context: ModelContext, fallback: UUID? = nil) {
        let assistants = (try? context.fetch(FetchDescriptor<Assistant>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        let ids = Set(assistants.map(\.id))
        guard let home = fallback ?? assistants.first?.id else { return }
        let apps = (try? context.fetch(FetchDescriptor<CanvasApp>(sortBy: [SortDescriptor(\.pinOrder)]))) ?? []
        var changed = false
        for app in apps where app.ownerID.map({ !ids.contains($0) }) ?? true {
            app.ownerID = home
            changed = true
        }
        for (_, group) in Dictionary(grouping: apps.filter(\.pinned), by: \.creatorAssistantID) {
            for extra in group.dropFirst(maxPinned) {
                extra.pinned = false
                changed = true
            }
        }
        if changed { try? context.save() }
    }

    /// Saves the current HTML as a version, then applies the new HTML.
    func commit(html newHTML: String, note: String, context: ModelContext) {
        guard newHTML != html else { return }
        let snapshot = CanvasAppVersion(version: version, html: html, note: note)
        snapshot.app = self
        context.insert(snapshot)
        html = newHTML
        version += 1
        updatedAt = Date()
        let old = history.dropFirst(Self.maxVersions - 1)
        for stale in old { context.delete(stale) }
    }
}

/// A previous state of a canvas app (for undo / revert).
@Model
final class CanvasAppVersion {
    var id: UUID = UUID()
    var version: Int = 1
    var html: String = ""
    /// What changed in the version after this one.
    var note: String = ""
    var createdAt: Date = Date()
    var app: CanvasApp?

    init(version: Int, html: String, note: String) {
        self.id = UUID()
        self.version = version
        self.html = html
        self.note = note
        self.createdAt = Date()
    }
}

enum CanvasTemplates {
    /// Starting point for a new app made by hand.
    static let blank = """
    <!doctype html>
    <html>
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <title>New App</title>
    <style>
      :root { color-scheme: light dark; font-family: -apple-system, system-ui, sans-serif; }
      body { margin: 0; min-height: 100vh; display: grid; place-items: center;
             padding: env(safe-area-inset-top) 20px env(safe-area-inset-bottom); }
      main { text-align: center; max-width: 420px; }
      h1 { font-size: 28px; margin-bottom: 8px; }
      p { opacity: .7; line-height: 1.4; }
      button { font: inherit; font-weight: 600; padding: 12px 22px; border: 0; border-radius: 14px;
               background: #3d63de; color: white; }
    </style>
    </head>
    <body>
    <main>
      <h1>New App</h1>
      <p>Describe what this app should do below, or edit the code yourself.</p>
      <button id="counter">Tap me</button>
    </main>
    <script>
      const button = document.querySelector('#counter');
      const count = () => Number(window.jarvisState?.read('count') ?? localStorage.getItem('count')) || 0;
      function render() { button.textContent = count() ? 'Tapped ' + count() + '×' : 'Tap me'; }
      function increment() {
        const next = count() + 1;
        if (window.jarvisState) window.jarvisState.write('count', next);
        else localStorage.setItem('count', String(next));
        render();
        return { count: next };
      }
      button.onclick = increment;
      window.addEventListener('jarvisstatechange', render);
      document.modelContext?.registerTool({
        name: 'increment_count', description: 'Tap the counter once and save its new count.',
        inputSchema: { type: 'object', additionalProperties: false }, execute: increment
      });
      render();
    </script>
    </body>
    </html>
    """
}
