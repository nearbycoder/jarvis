import SwiftData
import SwiftUI
import UIKit

/// Lists scheduled tasks (for all assistants or scoped to one assistant) with quick toggles,
/// Run Now, deep-link back to chat, and an editor sheet.
struct SchedulesView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.openURL) private var openURL
    @Query(sort: \ScheduledTask.createdAt, order: .reverse) private var allSchedules: [ScheduledTask]
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]

    /// When non-nil, only displays and creates schedules for this assistant.
    var filterAssistant: Assistant? = nil
    var onOpenChat: ((UUID, UUID?) -> Void)? = nil

    @State private var editing: ScheduledTask?
    @State private var showCreate = false
    private var notifications: NotificationService { NotificationService.shared }

    private var schedules: [ScheduledTask] {
        guard let filterAssistant else { return allSchedules }
        return allSchedules.filter { $0.assistantID == filterAssistant.id }
    }

    private func assistant(for schedule: ScheduledTask) -> Assistant? {
        assistants.first { $0.id == schedule.assistantID }
    }

    var body: some View {
        List {
            if !notifications.isAuthorized {
                Section {
                    notificationPermissionBanner
                }
            }

            if schedules.isEmpty {
                Section {
                    ContentUnavailableView(
                        "No scheduled tasks",
                        systemImage: "calendar.badge.clock",
                        description: Text("Ask \(filterAssistant?.name ?? "any assistant") to check something daily or at a set time — or tap + to add one.")
                    )
                    .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(schedules) { schedule in
                        scheduleRow(schedule)
                    }
                    .onDelete { offsets in
                        for index in offsets { delete(schedules[index]) }
                    }
                } header: {
                    Text(schedules.count == 1 ? "1 Scheduled Task" : "\(schedules.count) Scheduled Tasks")
                } footer: {
                    Text("Scheduled tasks run on your iPhone using iOS background refresh and send a notification when results are ready. Tapping a notification opens straight to the assistant's chat. If iOS delays a background wake (such as in Low Power Mode), Jarvis sends a reminder notification at the scheduled time — tap it to run the update right away.")
                }
            }
        }
        .navigationTitle(filterAssistant.map { "\($0.name) Schedules" } ?? "Schedules")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Schedule", systemImage: "plus") { showCreate = true }
                    .disabled(assistants.isEmpty)
            }
        }
        .sheet(isPresented: $showCreate) {
            NavigationStack {
                ScheduleEditorView(schedule: nil, defaultAssistant: filterAssistant ?? assistants.first)
            }
        }
        .sheet(item: $editing) { item in
            NavigationStack {
                ScheduleEditorView(schedule: item, defaultAssistant: assistant(for: item) ?? filterAssistant ?? assistants.first)
            }
        }
        .task {
            await notifications.refreshAuthorizationStatus()
        }
    }

    private var notificationPermissionBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "bell.badge.fill")
                .font(.title2)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Notifications are off")
                    .font(.subheadline.weight(.semibold))
                Text("Allow notifications so Jarvis can alert you when scheduled updates arrive.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if notifications.authorizationStatus == .denied {
                Button("Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button("Allow") {
                    Task {
                        _ = await notifications.requestAuthorizationIfNeeded()
                        await app.schedules.rescheduleAll(context: context)
                    }
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }

    private func scheduleRow(_ schedule: ScheduledTask) -> some View {
        let owner = assistant(for: schedule)
        let isRunning = app.schedules.runningScheduleIDs.contains(schedule.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                if let owner {
                    AssistantAvatar(symbol: owner.symbol, tint: owner.tint.color, size: 34)
                } else {
                    AssistantAvatar(symbol: schedule.kind.symbol, tint: .blue, size: 34)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(schedule.title)
                            .font(.headline)
                            .lineLimit(1)
                        if isRunning {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    Text(schedule.scheduleDescription)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(schedule.enabled ? Color.secondary : Color.secondary.opacity(0.6))
                    if let owner, filterAssistant == nil {
                        Text(owner.name)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 4)
                Toggle("", isOn: enabledBinding(for: schedule))
                    .labelsHidden()
            }

            if schedule.enabled, let next = schedule.nextRunAt {
                Label("Next: \(next.formatted(date: .abbreviated, time: .shortened))", systemImage: "clock")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if !schedule.enabled {
                Label("Paused", systemImage: "pause.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if !schedule.lastRunError.isEmpty {
                Label(schedule.lastRunError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            } else if !schedule.lastRunSummary.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    if let last = schedule.lastRunAt {
                        Text("Last update · \(last.formatted(.relative(presentation: .named)))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Text(schedule.lastRunSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }

            HStack(spacing: 10) {
                Button {
                    _ = app.schedules.runNow(schedule, app: app, context: context)
                } label: {
                    Label(isRunning ? "Running…" : "Run Now", systemImage: "play.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRunning)

                if let convID = schedule.conversationID {
                    Button {
                        openScheduleChat(schedule, conversationID: convID)
                    } label: {
                        Label("Open Chat", systemImage: "bubble.left")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer(minLength: 0)
                Button("Edit") { editing = schedule }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Run Now", systemImage: "play.fill") {
                _ = app.schedules.runNow(schedule, app: app, context: context)
            }
            if let convID = schedule.conversationID {
                Button("Open Chat", systemImage: "bubble.left") {
                    openScheduleChat(schedule, conversationID: convID)
                }
            }
            Button("Edit", systemImage: "pencil") { editing = schedule }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { delete(schedule) }
        }
        .swipeActions(edge: .trailing) {
            Button("Delete", systemImage: "trash", role: .destructive) { delete(schedule) }
            Button("Edit", systemImage: "pencil") { editing = schedule }.tint(.gray)
        }
        .swipeActions(edge: .leading) {
            Button("Run", systemImage: "play.fill") {
                _ = app.schedules.runNow(schedule, app: app, context: context)
            }
            .tint(.blue)
        }
    }

    private func openScheduleChat(_ schedule: ScheduledTask, conversationID: UUID) {
        if let onOpenChat {
            onOpenChat(schedule.assistantID, conversationID)
        } else {
            app.openConversationRequest = .init(
                assistantID: schedule.assistantID,
                conversationID: conversationID,
                appShortID: schedule.lastAppID.isEmpty ? nil : schedule.lastAppID
            )
        }
    }

    private func enabledBinding(for schedule: ScheduledTask) -> Binding<Bool> {
        Binding {
            schedule.enabled
        } set: { on in
            schedule.enabled = on
            schedule.updatedAt = Date()
            schedule.nextRunAt = on ? schedule.computeNextRun(after: Date()) : nil
            try? context.save()
            Task {
                if on && schedule.notifyOnComplete {
                    _ = await NotificationService.shared.requestAuthorizationIfNeeded()
                }
                await app.schedules.rescheduleAll(context: context)
            }
        }
    }

    private func delete(_ schedule: ScheduledTask) {
        let id = schedule.id
        context.delete(schedule)
        try? context.save()
        Task {
            await NotificationService.shared.clearFallbackNotifications(for: id)
            await app.schedules.rescheduleAll(context: context)
        }
    }
}

/// Create or edit a `ScheduledTask`.
struct ScheduleEditorView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Assistant.sortOrder) private var assistants: [Assistant]

    let schedule: ScheduledTask?
    let defaultAssistant: Assistant?

    @State private var title: String
    @State private var prompt: String
    @State private var selectedAssistantID: UUID
    @State private var kind: ScheduledTask.Kind
    @State private var timeOfDay: Date
    @State private var weekdays: Set<Int>
    @State private var intervalMinutes: Int
    @State private var oneShotDate: Date
    @State private var notifyOnComplete: Bool
    @State private var enabled: Bool

    init(schedule: ScheduledTask?, defaultAssistant: Assistant?) {
        self.schedule = schedule
        self.defaultAssistant = defaultAssistant
        _title = State(initialValue: schedule?.title ?? "")
        _prompt = State(initialValue: schedule?.prompt ?? "")
        _selectedAssistantID = State(initialValue: schedule?.assistantID ?? defaultAssistant?.id ?? UUID())
        _kind = State(initialValue: schedule?.kind ?? .daily)

        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = schedule?.hour ?? 8
        comps.minute = schedule?.minute ?? 0
        _timeOfDay = State(initialValue: Calendar.current.date(from: comps) ?? Date())

        let initialDays = schedule?.weekdays ?? [2, 3, 4, 5, 6]
        _weekdays = State(initialValue: Set(initialDays.isEmpty ? [2, 3, 4, 5, 6] : initialDays))
        _intervalMinutes = State(initialValue: max(15, schedule?.intervalMinutes ?? 60))
        _oneShotDate = State(initialValue: schedule?.oneShotDate ?? Date().addingTimeInterval(3600))
        _notifyOnComplete = State(initialValue: schedule?.notifyOnComplete ?? true)
        _enabled = State(initialValue: schedule?.enabled ?? true)
    }

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (kind != .weekly || !weekdays.isEmpty)
            && assistants.contains(where: { $0.id == selectedAssistantID })
    }

    var body: some View {
        Form {
            Section("Task") {
                TextField("Title (e.g. Daily AI tech news)", text: $title)
                if assistants.count > 1 {
                    Picker("Assistant", selection: $selectedAssistantID) {
                        ForEach(assistants) { assistant in
                            Label(assistant.name, systemImage: assistant.symbol).tag(assistant.id)
                        }
                    }
                }
            }

            Section {
                TextEditor(text: $prompt)
                    .frame(minHeight: 110)
            } header: {
                Text("What should it check or do?")
            } footer: {
                Text("Be specific — the assistant runs this automatically with web search, MCP servers, memory and skills.")
            }

            Section("Schedule") {
                Picker("Repeat", selection: $kind) {
                    ForEach(ScheduledTask.Kind.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)

                switch kind {
                case .daily:
                    DatePicker("Time", selection: $timeOfDay, displayedComponents: .hourAndMinute)
                case .weekly:
                    DatePicker("Time", selection: $timeOfDay, displayedComponents: .hourAndMinute)
                    weekdayPicker
                case .interval:
                    Picker("Every", selection: $intervalMinutes) {
                        Text("15 minutes").tag(15)
                        Text("30 minutes").tag(30)
                        Text("1 hour").tag(60)
                        Text("2 hours").tag(120)
                        Text("4 hours").tag(240)
                        Text("6 hours").tag(360)
                        Text("12 hours").tag(720)
                    }
                case .once:
                    DatePicker("Run at", selection: $oneShotDate, in: Date()...)
                }
            }

            Section {
                Toggle("Send notification with update", isOn: $notifyOnComplete)
                Toggle("Enabled", isOn: $enabled)
            }
        }
        .navigationTitle(schedule == nil ? "New Schedule" : "Edit Schedule")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .buttonStyle(.glassProminent)
                    .disabled(!canSave)
            }
        }
        .onAppear {
            if !assistants.contains(where: { $0.id == selectedAssistantID }), let first = assistants.first {
                selectedAssistantID = first.id
            }
        }
    }

    private var weekdayPicker: some View {
        HStack(spacing: 6) {
            ForEach(1...7, id: \.self) { day in
                let selected = weekdays.contains(day)
                Button {
                    if selected { weekdays.remove(day) } else { weekdays.insert(day) }
                } label: {
                    Text(String(ScheduledTask.weekdayShortName(day).prefix(2)))
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(selected ? Color.accentColor : Color(.tertiarySystemFill), in: .circle)
                        .foregroundStyle(selected ? .white : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ScheduledTask.weekdayFullName(day))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
    }

    private func save() {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: timeOfDay)
        let hour = comps.hour ?? 8
        let minute = comps.minute ?? 0
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)

        let target: ScheduledTask
        if let existing = schedule {
            existing.title = cleanTitle
            existing.prompt = cleanPrompt
            existing.assistantID = selectedAssistantID
            existing.kind = kind
            existing.hour = hour
            existing.minute = minute
            existing.weekdays = weekdays.sorted()
            existing.intervalMinutes = intervalMinutes
            existing.oneShotDate = kind == .once ? oneShotDate : nil
            if kind == .once { existing.lastRunAt = nil }
            existing.notifyOnComplete = notifyOnComplete
            existing.enabled = enabled
            existing.updatedAt = Date()
            existing.nextRunAt = enabled ? existing.computeNextRun(after: Date()) : nil
            target = existing
        } else {
            let created = ScheduledTask(
                title: cleanTitle,
                prompt: cleanPrompt,
                kind: kind,
                hour: hour,
                minute: minute,
                weekdays: weekdays.sorted(),
                intervalMinutes: intervalMinutes,
                oneShotDate: kind == .once ? oneShotDate : nil,
                assistantID: selectedAssistantID,
                conversationID: app.activeConversation?.assistant.id == selectedAssistantID ? app.activeConversation?.conversation.id : nil,
                enabled: enabled,
                notifyOnComplete: notifyOnComplete
            )
            context.insert(created)
            target = created
        }
        try? context.save()

        let shouldAskNotification = target.enabled && target.notifyOnComplete
        Task {
            if shouldAskNotification {
                _ = await NotificationService.shared.requestAuthorizationIfNeeded()
            }
            await app.schedules.rescheduleAll(context: context)
        }
        dismiss()
    }
}
