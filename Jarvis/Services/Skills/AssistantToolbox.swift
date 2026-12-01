import Foundation
import SwiftData

/// Per-assistant native tools for persistent memory and skills, plus the matching system-prompt
/// sections. Main-actor isolated (it reads/writes SwiftData); tool handlers hop here.
@MainActor
final class AssistantToolbox {
    private let assistant: Assistant
    private let context: ModelContext

    /// Memories inlined into the system prompt; older ones stay reachable through `recall`.
    static let promptMemoryLimit = 60

    init(assistant: Assistant, context: ModelContext) {
        self.assistant = assistant
        self.context = context
    }

    // MARK: State

    var memories: [MemoryItem] {
        assistant.memories.sorted { $0.updatedAt > $1.updatedAt }
    }

    var skills: [Skill] {
        let ids = Set(assistant.skillIDs)
        guard !ids.isEmpty else { return [] }
        return ((try? context.fetch(FetchDescriptor<Skill>(sortBy: [SortDescriptor(\.name)]))) ?? []).filter { ids.contains($0.id) }
    }

    /// Changes whenever memory or skills change, so a new Pi session picks them up.
    var fingerprint: String {
        let m = assistant.memoryEnabled ? memories.map { "\($0.id)\($0.updatedAt.timeIntervalSince1970)" }.joined() : "off"
        let s = skills.map { "\($0.id)\($0.updatedAt.timeIntervalSince1970)" }.joined()
        return String((m + "|" + s).hashValue)
    }

    // MARK: System prompt

    /// How to use memory and skills — static, so it lives in the base system prompt.
    static let guide = """

    # Memory
    You have a persistent memory that carries across all your conversations with this user (see <memory>). \
    Use `remember` when they share lasting facts or preferences (names, family, work, routines, likes and dislikes, \
    places, recurring plans) or ask you to remember something — one short, self-contained fact per call. \
    Use `update_memory` or `forget` (by id) when something changes or they ask you to forget it. \
    Never store passwords, codes or other secrets. Use what you remember naturally; don't recite it.

    # Skills
    Skills are saved procedures (see <available_skills>). When the user's request matches a skill's description, \
    call `load_skill` with its name first and follow its instructions using your tools. Skills may mention scripts or \
    command-line tools; you can't run those on this device, so accomplish the goal with the tools you have instead.
    When the user asks you to save a routine or workflow ("make a skill for…", "whenever I say X, do Y", \
    "remember how to…"), call `create_skill` with a short hyphenated name, a description that says when to use it, \
    and instructions written as numbered steps that name the exact tools and arguments to call. Use `update_skill` \
    to improve an existing one. Only search or install skills from the skills.sh directory (`find_skills`, \
    `install_skill`) when the user asks for that.
    """

    /// Dynamic prompt sections; updated in place on a live session when they change.
    var sections: [String: String] {
        var memory = "<memory>\n"
        if !assistant.memoryEnabled {
            memory += "Memory is turned off for this assistant; don't save new memories.\n"
        } else if memories.isEmpty {
            memory += "You don't remember anything about the user yet.\n"
        } else {
            memory += "What you remember (newest first, [id] fact):\n"
            for item in memories.prefix(Self.promptMemoryLimit) { memory += "- [\(item.shortID)] \(item.text)\n" }
            if memories.count > Self.promptMemoryLimit {
                memory += "(\(memories.count - Self.promptMemoryLimit) older memories are not shown; use `recall` to search them.)\n"
            }
        }
        memory += "</memory>"
        var skillsText = "<available_skills>\n"
        let list = skills
        if list.isEmpty { skillsText += "No skills are installed yet.\n" }
        for skill in list { skillsText += "- \(skill.name): \(skill.summary)\n" }
        skillsText += "</available_skills>"
        return ["memory": memory, "skills": skillsText]
    }

    /// Combined text (for callers that don't use sections).
    var promptSections: String {
        Self.guide + "\n" + sections.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n\n") + "\n"
    }

    // MARK: Tools

    nonisolated func tools() -> [PiNativeTool] {
        [
            PiNativeTool(
                name: "remember",
                description: "Save one lasting fact about the user to your persistent memory (shared across conversations).",
                parameters: #"{"type":"object","properties":{"fact":{"type":"string","description":"A short, self-contained fact, e.g. \"Prefers flights with no layovers\"."}},"required":["fact"]}"#
            ) { [self] json in try await self.remember(json) },
            PiNativeTool(
                name: "recall",
                description: "Search your persistent memory. Returns matching memories with their ids (all recent ones if no query).",
                parameters: #"{"type":"object","properties":{"query":{"type":"string","description":"Keywords to look for (optional)."}}}"#
            ) { [self] json in try await self.recall(json) },
            PiNativeTool(
                name: "update_memory",
                description: "Replace the text of a remembered fact (by id).",
                parameters: #"{"type":"object","properties":{"id":{"type":"string"},"fact":{"type":"string"}},"required":["id","fact"]}"#
            ) { [self] json in try await self.updateMemory(json) },
            PiNativeTool(
                name: "forget",
                description: "Delete a remembered fact (by id).",
                parameters: #"{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]}"#
            ) { [self] json in try await self.forget(json) },
            PiNativeTool(
                name: "load_skill",
                description: "Load a skill's full instructions (and the list of its bundled files) by name.",
                parameters: #"{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}"#
            ) { [self] json in try await self.loadSkill(json) },
            PiNativeTool(
                name: "read_skill_file",
                description: "Read a file bundled with a skill (e.g. a reference document it mentions).",
                parameters: #"{"type":"object","properties":{"name":{"type":"string","description":"Skill name"},"path":{"type":"string","description":"File path inside the skill"}},"required":["name","path"]}"#
            ) { [self] json in try await self.readSkillFile(json) },
            PiNativeTool(
                name: "create_skill",
                description: "Create a reusable skill for this assistant from a workflow the user describes.",
                parameters: #"{"type":"object","properties":{"name":{"type":"string","description":"Short hyphenated name, e.g. morning-briefing"},"description":{"type":"string","description":"When to use this skill (what requests should trigger it)."},"instructions":{"type":"string","description":"Markdown instructions: numbered steps naming the exact tools and arguments to call, and how to present the result."}},"required":["name","description","instructions"]}"#
            ) { [self] json in try await self.createSkill(json) },
            PiNativeTool(
                name: "update_skill",
                description: "Update an existing skill's description and/or instructions.",
                parameters: #"{"type":"object","properties":{"name":{"type":"string"},"description":{"type":"string"},"instructions":{"type":"string"}},"required":["name"]}"#
            ) { [self] json in try await self.updateSkill(json) },
            PiNativeTool(
                name: "find_skills",
                description: "Search the skills.sh open skills directory. Returns ids like owner/repo/skill with install counts.",
                parameters: #"{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}"#
            ) { json in
                let query = try ToolArguments(json).requiredString("query")
                let results = try await SkillsDirectory.search(query, limit: 10)
                guard !results.isEmpty else { return "No skills found for \"\(query)\"." }
                return results.map { "- \($0.id) (\($0.installs.formatted()) installs)" }.joined(separator: "\n")
            },
            PiNativeTool(
                name: "install_skill",
                description: "Install a skill from skills.sh by id (owner/repo/skill) and enable it for this assistant.",
                parameters: #"{"type":"object","properties":{"id":{"type":"string"}},"required":["id"]}"#
            ) { [self] json in
                let id = try ToolArguments(json).requiredString("id")
                let package = try await SkillsDirectory.download(id)
                return try await self.installDownloaded(package)
            },
        ]
    }

    // MARK: Memory

    func remember(_ json: String) throws -> String {
        guard assistant.memoryEnabled else { return "Memory is turned off for this assistant." }
        let fact = try ToolArguments(json).requiredString("fact")
        let key = fact.lowercased()
        if let duplicate = assistant.memories.first(where: { $0.text.lowercased() == key }) {
            return "Already remembered [\(duplicate.shortID)]."
        }
        let item = MemoryItem(text: String(fact.prefix(500)), source: "agent", assistant: assistant)
        context.insert(item)
        try context.save()
        return "Remembered [\(item.shortID)]: \(item.text)"
    }

    func recall(_ json: String) throws -> String {
        let query = (try? ToolArguments(json).string("query")) ?? nil
        var items = memories
        if let query, !query.isEmpty {
            let terms = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 1 }
            items = items.filter { item in
                let text = item.text.lowercased()
                return terms.isEmpty || terms.contains { text.contains($0) }
            }
        }
        guard !items.isEmpty else { return "No matching memories." }
        return items.prefix(80).map { "[\($0.shortID)] \($0.text)" }.joined(separator: "\n")
    }

    func updateMemory(_ json: String) throws -> String {
        let args = try ToolArguments(json)
        let item = try memory(args.requiredString("id"))
        item.text = String(try args.requiredString("fact").prefix(500))
        item.updatedAt = Date()
        try context.save()
        return "Updated [\(item.shortID)]: \(item.text)"
    }

    func forget(_ json: String) throws -> String {
        let item = try memory(ToolArguments(json).requiredString("id"))
        let text = item.text
        context.delete(item)
        try context.save()
        return "Forgot: \(text)"
    }

    private func memory(_ id: String) throws -> MemoryItem {
        let key = id.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
        guard let item = assistant.memories.first(where: { $0.shortID == key || $0.id.uuidString.lowercased() == key }) else {
            throw ToolError("No memory with id \(id). Use recall to find ids.")
        }
        return item
    }

    // MARK: Skills

    private func skill(named name: String) throws -> Skill {
        let slug = SkillMarkdown.slug(name)
        guard let skill = skills.first(where: { $0.name == slug || $0.name == name }) else {
            throw ToolError("No skill named \"\(name)\". Available: \(skills.map(\.name).joined(separator: ", "))")
        }
        return skill
    }

    func loadSkill(_ json: String) throws -> String {
        let skill = try skill(named: ToolArguments(json).requiredString("name"))
        var out = "# Skill: \(skill.name)\n\(skill.summary)\n\n\(skill.instructions)"
        let files = skill.files.keys.sorted()
        if !files.isEmpty {
            out += "\n\n---\nBundled files (read with read_skill_file): " + files.joined(separator: ", ")
            if files.contains(where: { $0.hasSuffix(".py") || $0.hasSuffix(".sh") || $0.hasSuffix(".js") }) {
                out += "\nScripts can't be executed on this device; use their logic as guidance only."
            }
        }
        return String(out.prefix(60_000))
    }

    func readSkillFile(_ json: String) throws -> String {
        let args = try ToolArguments(json)
        let skill = try skill(named: args.requiredString("name"))
        let path = try args.requiredString("path")
        guard let contents = skill.files[path] ?? skill.files.first(where: { $0.key.hasSuffix(path) })?.value else {
            throw ToolError("\(skill.name) has no file \(path). Files: \(skill.files.keys.sorted().joined(separator: ", "))")
        }
        return String(contents.prefix(60_000))
    }

    func createSkill(_ json: String) throws -> String {
        let args = try ToolArguments(json)
        let name = SkillMarkdown.slug(try args.requiredString("name"))
        let all = (try? context.fetch(FetchDescriptor<Skill>())) ?? []
        if all.contains(where: { $0.name == name }) {
            throw ToolError("A skill named \(name) already exists. Use update_skill to change it, or pick another name.")
        }
        let skill = Skill(name: name, summary: try args.requiredString("description"),
                          instructions: try args.requiredString("instructions"), origin: "assistant")
        context.insert(skill)
        assistant.skillIDs.append(skill.id)
        try context.save()
        return "Created skill \(name). It's saved and available in future conversations."
    }

    func updateSkill(_ json: String) throws -> String {
        let args = try ToolArguments(json)
        let skill = try skill(named: args.requiredString("name"))
        if let description = args.string("description"), !description.isEmpty { skill.summary = description }
        if let instructions = args.string("instructions"), !instructions.isEmpty { skill.instructions = instructions }
        skill.updatedAt = Date()
        try context.save()
        return "Updated skill \(skill.name)."
    }

    private func installDownloaded(_ package: SkillsDirectory.Package) throws -> String {
        try Task.checkCancellation()
        let skill = SkillsDirectory.install(package, for: [assistant], context: context)
        return "Installed \(skill.name) from skills.sh: \(skill.summary)"
    }
}
