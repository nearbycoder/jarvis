import SwiftData
import SwiftUI

/// Horizontal Liquid Glass strip shown above the composer when background workers are running
/// or have finished results ready for attention.
struct BackgroundTasksBar: View {
    let tasks: [BackgroundTask]
    let tint: Color
    var onInspect: () -> Void
    var onOpenApp: ((String) -> Void)?
    var onCancel: (BackgroundTask) -> Void
    var onDismiss: (BackgroundTask) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(tasks) { task in
                        pill(for: task)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            }
        }
        .scrollClipDisabled()
    }

    private func pill(for task: BackgroundTask) -> some View {
        HStack(spacing: 8) {
            Button {
                if case .completed = task.status, let appID = task.appIDs.last, let onOpenApp {
                    onDismiss(task)
                    onOpenApp(appID)
                } else {
                    onInspect()
                }
            } label: {
                HStack(spacing: 7) {
                    statusLeading(for: task)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(task.title)
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                        Text(task.completionSummaryBadge)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: 190, alignment: .leading)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint(task.status.isActive ? "Opens background task details" : "Opens result")

            if task.status.isActive {
                Button("Cancel \(task.title)", systemImage: "xmark") { onCancel(task) }
                    .labelStyle(.iconOnly)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                    .frame(width: 24, height: 24)
                    .contentShape(.circle)
            } else {
                Button("Dismiss \(task.title)", systemImage: "xmark") { onDismiss(task) }
                    .labelStyle(.iconOnly)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                    .frame(width: 24, height: 24)
                    .contentShape(.circle)
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, 7)
        .padding(.vertical, 6)
        .glassEffect(pillGlass(for: task), in: .capsule)
    }

    @ViewBuilder
    private func statusLeading(for task: BackgroundTask) -> some View {
        switch task.status {
        case .running:
            ProgressView().controlSize(.mini).tint(tint)
        case .queued:
            Image(systemName: "clock").font(.caption).foregroundStyle(.secondary)
        case .completed:
            Image(systemName: "checkmark.circle.fill").font(.subheadline).foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.orange)
        case .cancelled:
            Image(systemName: "xmark.circle").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func pillGlass(for task: BackgroundTask) -> Glass {
        switch task.status {
        case .running: .regular.tint(tint.opacity(0.14)).interactive()
        case .completed: .regular.tint(.green.opacity(0.14)).interactive()
        case .failed: .regular.tint(.orange.opacity(0.14)).interactive()
        case .queued, .cancelled: .regular.interactive()
        }
    }
}

/// Toolbar badge button showing how many background processors are active for this assistant.
struct BackgroundTasksToolbarButton: View {
    let activeCount: Int
    let totalCount: Int
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if activeCount > 0 {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini).tint(tint)
                    Text("\(activeCount)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(tint)
                }
                .padding(.horizontal, 4)
            } else {
                Image(systemName: "cpu")
            }
        }
        .accessibilityLabel(activeCount > 0
            ? "\(activeCount) background \(activeCount == 1 ? "task" : "tasks") running"
            : "Background tasks (\(totalCount))")
        .help("View running and recent background tasks")
    }
}

/// Full inspector sheet for all active and recent background tasks of an assistant.
struct BackgroundTasksSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    let controller: ConversationController

    private var assistant: Assistant { controller.assistant }
    private var scopedTasks: [BackgroundTask] { app.tasks.tasks(for: assistant.id) }
    private var activeTasks: [BackgroundTask] { scopedTasks.filter { $0.status.isActive } }
    private var finishedTasks: [BackgroundTask] { scopedTasks.filter { $0.status.isFinished } }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            List {
                if scopedTasks.isEmpty {
                    ContentUnavailableView(
                        "No background tasks",
                        systemImage: "cpu",
                        description: Text("Ask \(assistant.name) to build an app, write a report, or research a topic — it'll run in the background while you keep talking.")
                    )
                }
                if !activeTasks.isEmpty {
                    Section {
                        ForEach(activeTasks) { task in
                            taskRow(task, now: timeline.date)
                        }
                    } header: {
                        Text("Active (\(activeTasks.count))")
                    }
                }
                if !finishedTasks.isEmpty {
                    Section("Recent") {
                        ForEach(finishedTasks) { task in
                            taskRow(task, now: timeline.date)
                        }
                    }
                }
            }
        }
        .navigationTitle("Background Tasks")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if activeTasks.count > 1 {
                    Button("Cancel All", role: .destructive) { app.tasks.cancelAll(for: assistant.id) }
                } else if !finishedTasks.isEmpty {
                    Button("Clear") { app.tasks.clearFinished(for: assistant.id) }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") { dismiss() }
            }
        }
    }

    private func taskRow(_ task: BackgroundTask, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                taskBadge(task)
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title).font(.headline).lineLimit(2)
                    HStack(spacing: 6) {
                        Text(task.completionSummaryBadge)
                        Text("·")
                        Text(task.elapsedLabel(at: now)).monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if task.status.isActive {
                    Button("Cancel", role: .destructive) { app.tasks.cancel(task.id) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }

            if !task.tools.isEmpty {
                ToolActivityRow(tools: task.tools, tint: assistant.tint.color)
            }

            if !task.resultText.isEmpty {
                Text(task.resultText)
                    .font(.subheadline)
                    .foregroundStyle(task.status.errorMessage != nil ? .orange : .secondary)
                    .lineLimit(5)
            } else if !task.streamingText.isEmpty {
                Text(task.streamingText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }

            if task.status.isFinished {
                HStack(spacing: 10) {
                    if let appID = task.appIDs.last {
                        Button("Open App", systemImage: "app.badge") {
                            app.tasks.markRead(task.id)
                            app.tasks.dismissFromBar(task.id)
                            app.openAppRequest = appID
                            dismiss()
                        }
                        .buttonStyle(.glassProminent)
                        .tint(assistant.tint.color)
                        .controlSize(.small)
                    }
                    if task.conversationID != controller.conversation.id {
                        Button("View in Chat", systemImage: "bubble.left") {
                            app.tasks.markRead(task.id)
                            app.openConversationRequest = .init(
                                assistantID: task.assistantID,
                                conversationID: task.conversationID,
                                appShortID: task.appIDs.last
                            )
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    if task.status.errorMessage != nil || task.status == .cancelled {
                        Button("Retry", systemImage: "arrow.clockwise") {
                            _ = app.tasks.retry(task.id, app: app, context: context)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func taskBadge(_ task: BackgroundTask) -> some View {
        ZStack {
            Circle()
                .fill(badgeColor(task).opacity(0.16))
                .frame(width: 34, height: 34)
            switch task.status {
            case .running:
                ProgressView().controlSize(.small).tint(assistant.tint.color)
            default:
                Image(systemName: task.statusSymbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(badgeColor(task))
            }
        }
    }

    private func badgeColor(_ task: BackgroundTask) -> Color {
        switch task.status {
        case .running: assistant.tint.color
        case .queued, .cancelled: .secondary
        case .completed: .green
        case .failed: .orange
        }
    }
}

/// Floating Liquid Glass notification shown in `RootView` when a background task finishes while
/// the user is looking at Settings, Voices, or a different assistant/conversation.
struct BackgroundCompletionBar: View {
    let task: BackgroundTask
    let onOpen: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    Image(systemName: task.status.errorMessage == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.title3)
                        .foregroundStyle(task.status.errorMessage == nil ? .green : .orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(task.title).font(.subheadline.bold()).lineLimit(1)
                        Text("\(task.assistantName) · \(task.completionSummaryBadge)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 12)
                .frame(minHeight: 48)
                .contentShape(.rect)
            }
            .accessibilityHint("Opens the conversation with this completed task")
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 40, height: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Dismiss notification")
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding([.horizontal, .bottom], 8)
    }
}
