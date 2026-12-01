import Foundation

/// An article, link or text sent to an assistant from the iOS share sheet.
struct SharedArticle: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    /// Assistant to send it to (nil: the first one).
    var assistantID: UUID?
    var url: String = ""
    var title: String = ""
    /// Readable page text captured in Safari, or text shared from another app.
    var text: String = ""
    /// Highlighted text on the page, if any.
    var selection: String = ""
    /// What the user asked about it (empty: summarize).
    var note: String = ""
    var createdAt = Date()

    static let defaultRequest = "Summarize this for me."

    /// The request shown in the conversation.
    var request: String {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultRequest : trimmed
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        if let host = URL(string: url)?.host() { return host }
        return String(text.prefix(60))
    }
}

/// A light copy of an assistant, so the share extension can offer a picker without the database.
struct SharedAssistantSummary: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var symbol: String
    var tintName: String
}

/// Hand-off between the share extension and the app through their shared App Group container.
enum ShareInbox {
    /// `group.<bundle id>`, from the `JarvisAppGroup` Info.plist key (set from `JARVIS_BUNDLE_ID`).
    static var groupID: String? { Bundle.main.object(forInfoDictionaryKey: "JarvisAppGroup") as? String }
    /// The app's URL scheme (its bundle id), used by the extension to open the app.
    static var urlScheme: String? { Bundle.main.object(forInfoDictionaryKey: "JarvisURLScheme") as? String }

    private static var defaults: UserDefaults? { groupID.flatMap(UserDefaults.init(suiteName:)) }

    private static var inboxDirectory: URL? {
        guard let groupID,
              let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else { return nil }
        let dir = root.appending(path: "ShareInbox", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var isAvailable: Bool { inboxDirectory != nil }

    /// Queues an article for the app. Returns false if the App Group isn't available.
    @discardableResult
    static func post(_ article: SharedArticle) -> Bool {
        guard let dir = inboxDirectory, let data = try? JSONEncoder().encode(article) else { return false }
        do {
            try data.write(to: dir.appending(path: "\(article.id.uuidString).json"), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Removes and returns everything waiting, oldest first.
    static func takeAll() -> [SharedArticle] {
        guard let dir = inboxDirectory,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        var articles: [SharedArticle] = []
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file), let article = try? JSONDecoder().decode(SharedArticle.self, from: data) {
                articles.append(article)
            }
            try? FileManager.default.removeItem(at: file)
        }
        return articles.sorted { $0.createdAt < $1.createdAt }
    }

    private static let assistantsKey = "shareAssistants"
    private static let lastAssistantKey = "shareLastAssistant"

    static func publishAssistants(_ assistants: [SharedAssistantSummary]) {
        guard let data = try? JSONEncoder().encode(assistants) else { return }
        defaults?.set(data, forKey: assistantsKey)
    }

    static func assistants() -> [SharedAssistantSummary] {
        guard let data = defaults?.data(forKey: assistantsKey) else { return [] }
        return (try? JSONDecoder().decode([SharedAssistantSummary].self, from: data)) ?? []
    }

    static var lastAssistantID: UUID? {
        get { defaults?.string(forKey: lastAssistantKey).flatMap(UUID.init(uuidString:)) }
        set { defaults?.set(newValue?.uuidString, forKey: lastAssistantKey) }
    }
}
