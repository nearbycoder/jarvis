import SwiftData
import SwiftUI
import UIKit

final class JarvisAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        NotificationService.shared.installDelegate()
        ScheduleManager.shared.registerBackgroundTasks()
        return true
    }
}

@main
struct JarvisApp: App {
    @UIApplicationDelegateAdaptor(JarvisAppDelegate.self) private var appDelegate
    @State private var app: AppModel
    @Environment(\.scenePhase) private var scenePhase
    private let container: ModelContainer

    init() {
        let model = AppModel()
        _app = State(initialValue: model)
        do {
            container = try ModelContainer(for: Assistant.self, VoiceProfile.self, Conversation.self, MemoryItem.self, Skill.self,
                                           ChatMessage.self, MCPServer.self, CanvasApp.self, CanvasAppVersion.self, ScheduledTask.self)
        } catch {
            fatalError("Couldn't open the Jarvis database: \(error)")
        }
        model.schedules.bind(app: model, container: container)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                #if DEBUG
                .modifier(DebugScreen.Presenter())
                #endif
                .environment(app)
                .trackingHinge()
                .onOpenURL { url in
                    if let route = NotificationRoute(url: url) {
                        app.schedules.handleNotificationRoute(route, app: app, context: container.mainContext)
                    } else if url.scheme == ShareInbox.urlScheme {
                        app.checkShareInbox()
                    }
                }
                .task {
                    await app.bootstrap(context: container.mainContext)
                    app.checkShareInbox()
                    DemoContent.seedIfRequested(context: container.mainContext)
                    if let name = DemoContent.argument("-JarvisOpenApp"),
                       let target = try? container.mainContext.fetch(FetchDescriptor<CanvasApp>()).first(where: { $0.name == name }) {
                        try? await Task.sleep(for: .seconds(1))
                        app.openAppRequest = target.shortID
                    }
                    #if DEBUG
                    if SelfTest.isRequested {
                        await SelfTest.run(app: app, context: container.mainContext)
                        return
                    }
                    #endif
                    await app.schedules.runDueTasks(app: app, context: container.mainContext)
                }
        }
        .modelContainer(container)
        .onChange(of: scenePhase) { _, phase in
            // Keep the Pi harness' hidden web view in a live window (new scenes, iPad windows).
            if phase == .active {
                app.pi.reattachIfNeeded()
                if app.didBootstrap {
                    app.checkShareInbox()
                    Task {
                        await NotificationService.shared.refreshAuthorizationStatus()
                        await app.schedules.runDueTasks(app: app, context: container.mainContext)
                    }
                }
            } else if phase == .background {
                Task { await app.schedules.rescheduleAll(context: container.mainContext) }
            }
        }
    }
}

/// `-JarvisDemo` launch argument: fills a sample conversation (used for screenshots / previews).
@MainActor
enum DemoContent {
    static func seedIfRequested(context: ModelContext) {
        if ProcessInfo.processInfo.arguments.contains("-JarvisRichDemo") { seedRichReply(context: context) }
        guard ProcessInfo.processInfo.arguments.contains("-JarvisDemo") else { return }
        guard let jarvis = try? context.fetch(FetchDescriptor<Assistant>(sortBy: [SortDescriptor(\.sortOrder)])).first else { return }
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-JarvisTint"), i + 1 < args.count, let tint = AssistantTint(rawValue: args[i + 1]) {
            jarvis.tint = tint
        }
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

extension DemoContent {
    static func argument(_ name: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// `-JarvisRichDemo`: a conversation showing a shared article, markdown, an image and an HTML file.
    static func seedRichReply(context: ModelContext) {
        guard let jarvis = try? context.fetch(FetchDescriptor<Assistant>(sortBy: [SortDescriptor(\.sortOrder)])).first,
              !jarvis.conversations.contains(where: { $0.title == "Red pandas" }) else { return }
        let conversation = Conversation(assistant: jarvis)
        if conversation.modelContext == nil { context.insert(conversation) }
        conversation.title = "Red pandas"
        conversation.updatedAt = Date().addingTimeInterval(120)
        let question = ChatMessage(role: "user", text: "Summarize this for me.")
        question.attachmentTitle = "Red pandas are thriving in a Nepal forest corridor"
        question.attachmentURL = "https://example.com/red-pandas"
        question.attachmentText = "Article text"
        let answer = ChatMessage(role: "assistant", text: """
        The article says red panda sightings in eastern Nepal **doubled** since community forest patrols began.

        ![Red panda on a branch](https://upload.wikimedia.org/wikipedia/commons/thumb/e/e6/Red_Panda_%2824986761703%29.jpg/1280px-Red_Panda_%2824986761703%29.jpg)

        | Year | Sightings |
        |---|---|
        | 2019 | 41 |
        | 2025 | 87 |

        - Patrols cut illegal logging by a third
        - Bamboo cover is recovering
        """, toolCalls: ["image_search", "create_html_file"])
        if let file = try? GeneratedFiles.saveHTML(title: "Red panda fact sheet", html: "<h1>Red pandas</h1><p>Facts.</p>") {
            answer.fileIDs = [file.id]
        }
        let habits = CanvasApp(name: "Habits", summary: "Daily habit streaks", symbol: "checklist", tint: .green,
                               html: DemoApps.habitTracker, creatorAssistantID: jarvis.id)
        habits.pinned = true
        context.insert(habits)
        habits.pinOrder = 1
        let budget = CanvasApp(name: "Trip Budget", summary: "Split costs for Lisbon", symbol: "dollarsign.circle.fill", tint: .orange,
                               html: CanvasTemplates.blank, creatorAssistantID: jarvis.id)
        budget.pinned = true
        budget.pinOrder = 2
        context.insert(budget)
        answer.appIDs = [habits.shortID]
        var date = Date().addingTimeInterval(-60)
        for message in [question, answer] {
            message.createdAt = date
            message.conversation = conversation
            context.insert(message)
            date.addTimeInterval(20)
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
            case "share": ShareView(model: .sample, onCancel: {}, onSend: {})
            default: EmptyView()
            }
        }
    }
}
#endif
