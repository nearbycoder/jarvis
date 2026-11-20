import SwiftData
import SwiftUI

@main
struct JarvisApp: App {
    @State private var app = AppModel()
    @Environment(\.scenePhase) private var scenePhase
    private let container: ModelContainer

    init() {
        do {
            container = try ModelContainer(for: Assistant.self, VoiceProfile.self, Conversation.self, MemoryItem.self, Skill.self,
                                           ChatMessage.self, MCPServer.self)
        } catch {
            fatalError("Couldn't open the Jarvis database: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                #if DEBUG
                .modifier(DebugScreen.Presenter())
                #endif
                .environment(app)
                .trackingHinge()
                .task {
                    await app.bootstrap(context: container.mainContext)
                    DemoContent.seedIfRequested(context: container.mainContext)
                    #if DEBUG
                    if SelfTest.isRequested { await SelfTest.run(app: app, context: container.mainContext) }
                    #endif
                }
        }
        .modelContainer(container)
        .onChange(of: scenePhase) { _, phase in
            // Keep the Pi harness' hidden web view in a live window (new scenes, iPad windows).
            if phase == .active { app.pi.reattachIfNeeded() }
        }
    }
}

/// `-JarvisDemo` launch argument: fills a sample conversation (used for screenshots / previews).
@MainActor
enum DemoContent {
    static func seedIfRequested(context: ModelContext) {
        guard ProcessInfo.processInfo.arguments.contains("-JarvisDemo") else { return }
        guard let jarvis = try? context.fetch(FetchDescriptor<Assistant>(sortBy: [SortDescriptor(\.sortOrder)])).first else { return }
        if jarvis.memories.isEmpty {
            for fact in ["Lives in Austin, Texas", "Prefers window seats and nonstop flights",
                         "Vegetarian; loves Portuguese food", "Sister Ana lives in Lisbon", "Usually wakes up at 6:30"] {
                context.insert(MemoryItem(text: fact, source: "agent", assistant: jarvis))
            }
            let skill = Skill(name: "morning-briefing",
                              summary: "Use when the user asks for their morning briefing or how their day looks.",
                              instructions: "1. Call `current_datetime`.\n2. Call `web_search` for today's weather in the user's city.\n3. Call `web_search` for the top three news headlines.\n4. Give a calm, 30-second spoken briefing: weather first, then headlines.",
                              origin: "assistant")
            context.insert(skill)
            jarvis.skillIDs.append(skill.id)
        }
        guard !jarvis.conversations.contains(where: { $0.title == "Weekend in Lisbon" }) else { try? context.save(); return }
        let conversation = Conversation(assistant: jarvis)
        if conversation.modelContext == nil { context.insert(conversation) }
        conversation.title = "Weekend in Lisbon"
        conversation.updatedAt = Date().addingTimeInterval(60)
        let turns: [(String, String, [String])] = [
            ("user", "What's the weather looking like in Lisbon this weekend?", []),
            ("assistant", "Lisbon looks lovely this weekend: sunny on Saturday with a high around 24 degrees, and a few clouds on Sunday with a light breeze off the river. Perfect for a walk through Alfama.", ["web_search", "web_fetch"]),
            ("user", "Nice. Any good seafood places near the river?", []),
            ("assistant", "Cervejaria Ramiro is the classic for garlic prawns and clams, and Sea Me in Chiado does great grilled fish. If you want a view, Doca de Santo Amaro has a row of terraces right on the water.", ["web_search"]),
        ]
        var date = Date().addingTimeInterval(-600)
        for (role, text, tools) in turns {
            let message = ChatMessage(role: role, text: text, toolCalls: tools)
            message.createdAt = date
            message.conversation = conversation
            context.insert(message)
            date.addTimeInterval(40)
        }
        try? context.save()
    }
}

#if DEBUG
private struct FirstAssistantScreen: View {
    let kind: String
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]
    var body: some View {
        if let first = assistants.first {
            if kind == "memory" { MemoryView(assistant: first) } else { AssistantEditorView(assistant: first) }
        }
    }
}

/// `-JarvisScreen <name>` opens a screen directly (screenshots): mcp, gallery, collection:<id>, connect:<id>.
struct DebugScreen: View {
    struct Presenter: ViewModifier {
        @State private var shown = false
        func body(content: Content) -> some View {
            content
                .sheet(isPresented: $shown) { DebugScreen() }
                .task {
                    guard DebugScreen.requested != nil else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    shown = true
                }
        }
    }

    static var requested: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-JarvisScreen"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    var body: some View {
        NavigationStack {
            switch Self.requested ?? "" {
            case "mcp": MCPServersView()
            case "gallery": MCPGalleryView()
            case let s where s.hasPrefix("collection:"):
                if let c = MCPCatalog.collections.first(where: { $0.id == s.dropFirst(11) }) { MCPCollectionView(collection: c) }
            case let s where s.hasPrefix("connect:"):
                if let e = MCPCatalog.entry(id: String(s.dropFirst(8))) { MCPConnectView(entry: e) }
            case "editor": MCPServerEditor(server: nil)
            case "skills": SkillsLibraryView()
            case "skillsdir": SkillsDirectoryView()
            case "memory", "assistant": FirstAssistantScreen(kind: Self.requested ?? "")
            default: EmptyView()
            }
        }
    }
}
#endif
