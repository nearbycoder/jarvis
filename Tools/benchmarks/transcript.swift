import Foundation
import SwiftData

let section = """
## Day in Lisbon

Start in the old town and stop for lunch near the river. Allow time to explore the gardens before dinner.

- **Walk** the waterfront
- [ ] Book [museum tickets](https://example.com/tickets)
  1) Arrive before noon
> Take the early tram.

| Stop | Duration |
| --- | --- |
| Gardens | 90 minutes |

```swift
let hours = [1, 2, 3].reduce(0, +)
```

![Sunset](https://example.com/park.jpg)
"""
let reply = (1...10).map { "Part \($0)\n\n" + section }.joined(separator: "\n\n")
let inline = "Check **three places**, [the guide](https://example.com), or `help`."
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
var outputs: [String] = []
var timings: [[Any]] = []

// Each function returns a value derived from its output so the optimizing compiler keeps the work.
@MainActor func measure(_ name: String, iterations: Int, _ operation: (Int) throws -> Int) rethrows {
    var batches: [Double] = []
    var sum = 0
    for sample in 0..<7 {
        let start = DispatchTime.now().uptimeNanoseconds
        for i in 0..<iterations { sum &+= try operation(sample * iterations + i) }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        batches.append(Double(elapsed) / Double(iterations) / 1_000)
    }
    precondition(sum > 0)
    timings.append([name, batches.sorted()[3]])
}

let examples = [
    "", "plain 👋🏽", "# Heading ##\r\n\r\nbody", "\t- [X] done\n٣) nested",
    "![猫](<https://example.com/猫>) first ![last](image.png)",
    "```swift\nunterminated", "| A | B |\n| :- | -: |\n|1|2|",
    "> a\n> b\n---", "🔥\u{301}\n+ plus\n• bullet", inline, reply,
]
for example in examples {
    let blocks = Markdown.blocks(example)
    precondition(Markdown.blocks(example) == blocks)
    outputs.append(String(reflecting: blocks))
    outputs.append(String(decoding: try encoder.encode(Markdown.inline(example)), as: UTF8.self))
}
let firstReads = (0..<(7 * 5)).map { reply + "\nRevision \($0)" }
measure("First block parse, distinct rich replies", iterations: 5) { Markdown.blocks(firstReads[$0]).count }
_ = Markdown.blocks(reply)
measure("Repeated block lookup, same rich reply", iterations: 300) { _ in
    Markdown.needsBlocks(reply) ? Markdown.blocks(reply).count : 1
}
measure("Repeated inline styling, one sentence", iterations: 300) { _ in Markdown.inline(inline).runs.count }

// Include inline parsing of each displayed block, as the transcript's SwiftUI block views do.
@MainActor func styledRuns(_ source: String) -> Int {
    var count = 0
    func add(_ text: String) { count += Markdown.inline(text).runs.count }
    for block in Markdown.blocks(source) {
        switch block {
        case .heading(_, let text), .paragraph(let text), .listItem(_, _, let text), .quote(let text): add(text)
        case .table(let header, let rows):
            for cell in header { add(cell) }
            for row in rows { for cell in row { add(cell) } }
        case .code, .image, .rule: break
        }
    }
    return count
}
outputs.append(String(styledRuns(reply)))
measure("Repeated block lookup and inline styling", iterations: 12) { _ in styledRuns(reply) }

let history = (1...50).map { index in
    switch index % 3 {
    case 0: "## Stop \(index)\n\nTake **route \(index)** from the station.\n\n- Check [the timetable](https://example.com/routes/\(index))."
    case 1: "Here are the totals for **day \(index)**.\n\n| Item | Total |\n| --- | --- |\n| Tickets | \(index) |"
    default: "For task \(index), open the editor and run `step\(index)()`.\n\n> Save your work before moving on."
    }
}
outputs.append(String(history.map(styledRuns).reduce(0, +)))
measure("Revisit 50 short formatted replies", iterations: 3) { _ in
    history.reduce(0) { $0 + styledRuns($1) }
}

let schema = Schema([Assistant.self, Conversation.self, ChatMessage.self, MemoryItem.self])
let store = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
let context = store.mainContext
let assistant = Assistant(name: "Benchmark", systemPrompt: "Test")
let conversation = Conversation(assistant: assistant)
let other = Conversation(assistant: assistant)
context.insert(assistant)
context.insert(conversation)
context.insert(other)

@MainActor func insert(_ number: Int, _ parent: Conversation) -> ChatMessage {
    let message = ChatMessage(role: number.isMultiple(of: 2) ? "user" : "assistant", text: "Message \(number)")
    message.createdAt = Date(timeIntervalSince1970: Double(number))
    message.conversation = parent
    context.insert(message)
    return message
}

for i in 0..<400 { _ = insert((i * 79) % 400, conversation) }
_ = insert(999, other)
try context.save()
let expected = (0..<400).map { "Message \($0)" }
precondition(conversation.orderedMessages.map(\.text) == expected)
precondition(conversation.latestMessage?.text == expected.last)
outputs.append(conversation.orderedMessages.map(\.text).joined(separator: "\n"))
outputs.append(conversation.latestMessage!.text)
measure("Order 400 SwiftData messages", iterations: 5) { _ in conversation.orderedMessages.count }
measure("Newest of 400 SwiftData messages", iterations: 10) { _ in conversation.latestMessage?.text.utf8.count ?? 0 }

// Exercise the same reads while there are pending changes to a message or its relationship.
let pending = insert(401, conversation)
precondition(conversation.latestMessage === pending, "unsaved insert")
pending.createdAt = Date(timeIntervalSince1970: -1)
precondition(conversation.latestMessage?.text == expected.last, "unsaved date edit")
pending.conversation = other
precondition(!conversation.orderedMessages.contains(where: { $0 === pending }), "relationship change")
try context.save()
let latest = conversation.latestMessage!
context.delete(latest)
try context.save()
precondition(conversation.latestMessage?.text == expected.dropLast().last, "saved delete")

try measureSpeechAndDocuments()

let result: [String: Any] = ["outputs": outputs, "timings": timings, "replyBytes": reply.utf8.count]
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
