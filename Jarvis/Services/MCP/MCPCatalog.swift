import SwiftUI

/// Curated remote MCP servers (Streamable HTTP). Every URL here was verified live: open servers
/// list tools without credentials; OAuth servers return a 401 challenge with protected-resource
/// metadata and accept dynamic client registration with Jarvis' loopback redirect.
struct MCPCatalogEntry: Identifiable, Hashable, Sendable {
    enum Auth: Hashable, Sendable {
        /// No credentials needed.
        case none
        /// One-tap "Sign in with <service>" via OAuth.
        case oauth
        /// An API key/token sent as a header.
        case token(TokenSpec)
    }

    struct TokenSpec: Hashable, Sendable {
        var header = "Authorization"
        var prefix = "Bearer "
        var label = "Access token"
        var helpURL: URL?
        /// The server works without it (higher limits or private data with it).
        var optional = false
    }

    enum Category: String, CaseIterable, Identifiable, Sendable {
        case research = "Research & Knowledge"
        case productivity = "Productivity"
        case developer = "Developer"
        case business = "Business & Commerce"
        case travel = "Travel & Lifestyle"
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .research: "books.vertical.fill"
            case .productivity: "checklist"
            case .developer: "chevron.left.forwardslash.chevron.right"
            case .business: "briefcase.fill"
            case .travel: "airplane"
            }
        }
    }

    let id: String
    let name: String
    let publisher: String
    let summary: String
    let url: String
    let symbol: String
    let tint: Color
    let category: Category
    let auth: Auth
    var docsURL: URL?

    var authLabel: String {
        switch auth {
        case .none: "No sign-in"
        case .oauth: "Sign in"
        case .token(let spec): spec.optional ? "Optional key" : "API token"
        }
    }

    var authSymbol: String {
        switch auth {
        case .none: "bolt.fill"
        case .oauth: "person.badge.key.fill"
        case .token: "key.fill"
        }
    }
}

struct MCPCollection: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let colors: [Color]
    let entryIDs: [String]

    var entries: [MCPCatalogEntry] { entryIDs.compactMap(MCPCatalog.entry(id:)) }
}

enum MCPCatalog {
    static func entry(id: String) -> MCPCatalogEntry? { entries.first { $0.id == id } }

    static func entries(in category: MCPCatalogEntry.Category) -> [MCPCatalogEntry] {
        entries.filter { $0.category == category }
    }

    static let entries: [MCPCatalogEntry] = [
        // Research & Knowledge
        .init(id: "exa", name: "Exa Search", publisher: "Exa", summary: "Neural web search and clean page fetching for research questions.",
              url: "https://mcp.exa.ai/mcp", symbol: "magnifyingglass", tint: .blue, category: .research, auth: .none,
              docsURL: URL(string: "https://docs.exa.ai/reference/exa-mcp")),
        .init(id: "deepwiki", name: "DeepWiki", publisher: "Cognition", summary: "Ask questions about any public GitHub repository's docs and architecture.",
              url: "https://mcp.deepwiki.com/mcp", symbol: "books.vertical.fill", tint: .indigo, category: .research, auth: .none,
              docsURL: URL(string: "https://docs.devin.ai/work-with-devin/deepwiki-mcp")),
        .init(id: "context7", name: "Context7", publisher: "Upstash", summary: "Up-to-date documentation and code examples for thousands of libraries.",
              url: "https://mcp.context7.com/mcp", symbol: "text.book.closed.fill", tint: .green, category: .research,
              auth: .token(.init(header: "CONTEXT7_API_KEY", prefix: "", label: "API key", helpURL: URL(string: "https://context7.com/dashboard"), optional: true)),
              docsURL: URL(string: "https://github.com/upstash/context7")),
        .init(id: "huggingface", name: "Hugging Face", publisher: "Hugging Face", summary: "Search models, datasets, Spaces and papers on the Hub.",
              url: "https://huggingface.co/mcp", symbol: "face.smiling.inverse", tint: .yellow, category: .research,
              auth: .token(.init(label: "Access token", helpURL: URL(string: "https://huggingface.co/settings/tokens"), optional: true)),
              docsURL: URL(string: "https://huggingface.co/settings/mcp")),
        .init(id: "mslearn", name: "Microsoft Learn", publisher: "Microsoft", summary: "Official Microsoft and Azure documentation and code samples.",
              url: "https://learn.microsoft.com/api/mcp", symbol: "square.grid.2x2.fill", tint: .cyan, category: .research, auth: .none,
              docsURL: URL(string: "https://learn.microsoft.com/training/support/mcp")),
        .init(id: "awsknowledge", name: "AWS Knowledge", publisher: "Amazon Web Services", summary: "AWS documentation, regional availability and best practices.",
              url: "https://knowledge-mcp.global.api.aws", symbol: "cloud.fill", tint: .orange, category: .research, auth: .none),
        .init(id: "cloudflaredocs", name: "Cloudflare Docs", publisher: "Cloudflare", summary: "Search Cloudflare's developer documentation.",
              url: "https://docs.mcp.cloudflare.com/mcp", symbol: "network", tint: .orange, category: .research, auth: .none),
        .init(id: "gitmcp", name: "GitMCP", publisher: "GitMCP", summary: "Documentation and code search for any GitHub project.",
              url: "https://gitmcp.io/docs", symbol: "point.3.filled.connected.trianglepath.dotted", tint: .gray, category: .research, auth: .none,
              docsURL: URL(string: "https://gitmcp.io")),

        // Productivity
        .init(id: "notion", name: "Notion", publisher: "Notion", summary: "Search, read and update your Notion pages and databases.",
              url: "https://mcp.notion.com/mcp", symbol: "doc.text.fill", tint: .primary, category: .productivity, auth: .oauth),
        .init(id: "todoist", name: "Todoist", publisher: "Doist", summary: "Add, organize and complete your tasks and projects.",
              url: "https://ai.todoist.net/mcp", symbol: "checklist", tint: .red, category: .productivity, auth: .oauth),
        .init(id: "granola", name: "Granola", publisher: "Granola", summary: "Ask about your meeting notes and transcripts.",
              url: "https://mcp.granola.ai/mcp", symbol: "note.text", tint: .green, category: .productivity, auth: .oauth),
        .init(id: "dropbox", name: "Dropbox", publisher: "Dropbox", summary: "Find, read and share files in your Dropbox.",
              url: "https://mcp.dropbox.com/mcp", symbol: "shippingbox.fill", tint: .blue, category: .productivity, auth: .oauth),
        .init(id: "atlassian", name: "Jira & Confluence", publisher: "Atlassian", summary: "Work with Jira issues and Confluence pages.",
              url: "https://mcp.atlassian.com/v1/mcp", symbol: "list.bullet.rectangle.fill", tint: .blue, category: .productivity, auth: .oauth),
        .init(id: "monday", name: "monday.com", publisher: "monday.com", summary: "Boards, items and updates across your workspace.",
              url: "https://mcp.monday.com/mcp", symbol: "calendar", tint: .pink, category: .productivity, auth: .oauth),
        .init(id: "clickup", name: "ClickUp", publisher: "ClickUp", summary: "Tasks, docs and goals in ClickUp.",
              url: "https://mcp.clickup.com/mcp", symbol: "checkmark.circle.fill", tint: .purple, category: .productivity, auth: .oauth),
        .init(id: "airtable", name: "Airtable", publisher: "Airtable", summary: "Query and update records in your bases.",
              url: "https://mcp.airtable.com/mcp", symbol: "tablecells.fill", tint: .teal, category: .productivity, auth: .oauth),
        .init(id: "canva", name: "Canva", publisher: "Canva", summary: "Find, create and edit your Canva designs.",
              url: "https://mcp.canva.com/mcp", symbol: "paintpalette.fill", tint: .cyan, category: .productivity, auth: .oauth),

        // Developer
        .init(id: "github", name: "GitHub", publisher: "GitHub", summary: "Repositories, issues, pull requests and code search.",
              url: "https://api.githubcopilot.com/mcp/", symbol: "chevron.left.forwardslash.chevron.right", tint: .primary, category: .developer,
              auth: .token(.init(label: "Personal access token", helpURL: URL(string: "https://github.com/settings/personal-access-tokens/new"))),
              docsURL: URL(string: "https://github.com/github/github-mcp-server")),
        .init(id: "linear", name: "Linear", publisher: "Linear", summary: "Create and update issues, projects and cycles.",
              url: "https://mcp.linear.app/mcp", symbol: "line.3.horizontal.decrease.circle.fill", tint: .indigo, category: .developer, auth: .oauth),
        .init(id: "sentry", name: "Sentry", publisher: "Sentry", summary: "Investigate errors, issues and performance problems.",
              url: "https://mcp.sentry.dev/mcp", symbol: "exclamationmark.triangle.fill", tint: .purple, category: .developer, auth: .oauth),
        .init(id: "vercel", name: "Vercel", publisher: "Vercel", summary: "Projects, deployments and logs.",
              url: "https://mcp.vercel.com", symbol: "triangle.fill", tint: .primary, category: .developer, auth: .oauth),
        .init(id: "supabase", name: "Supabase", publisher: "Supabase", summary: "Manage projects, query databases and edge functions.",
              url: "https://mcp.supabase.com/mcp", symbol: "bolt.fill", tint: .green, category: .developer, auth: .oauth),
        .init(id: "neon", name: "Neon", publisher: "Neon", summary: "Serverless Postgres: projects, branches and SQL.",
              url: "https://mcp.neon.tech/mcp", symbol: "cylinder.split.1x2.fill", tint: .mint, category: .developer, auth: .oauth),
        .init(id: "netlify", name: "Netlify", publisher: "Netlify", summary: "Sites, deploys and environment configuration.",
              url: "https://mcp.netlify.com/mcp", symbol: "globe", tint: .teal, category: .developer, auth: .oauth),
        .init(id: "cloudflare", name: "Cloudflare", publisher: "Cloudflare", summary: "Workers, KV, R2 and D1 bindings on your account.",
              url: "https://bindings.mcp.cloudflare.com/mcp", symbol: "cloud.bolt.fill", tint: .orange, category: .developer, auth: .oauth),
        .init(id: "posthog", name: "PostHog", publisher: "PostHog", summary: "Product analytics, feature flags and experiments.",
              url: "https://mcp.posthog.com/mcp", symbol: "chart.bar.fill", tint: .orange, category: .developer, auth: .oauth),
        .init(id: "grafana", name: "Grafana Cloud", publisher: "Grafana Labs", summary: "Dashboards, metrics and alerts.",
              url: "https://mcp.grafana.com/mcp", symbol: "chart.xyaxis.line", tint: .orange, category: .developer, auth: .oauth),
        .init(id: "prisma", name: "Prisma Postgres", publisher: "Prisma", summary: "Create and manage Prisma Postgres databases.",
              url: "https://mcp.prisma.io/mcp", symbol: "cylinder.fill", tint: .indigo, category: .developer, auth: .oauth),
        .init(id: "semgrep", name: "Semgrep", publisher: "Semgrep", summary: "Scan code for security issues.",
              url: "https://mcp.semgrep.ai/mcp", symbol: "shield.lefthalf.filled", tint: .green, category: .developer, auth: .oauth),
        .init(id: "jam", name: "Jam", publisher: "Jam", summary: "Bug reports with console logs, network requests and replays.",
              url: "https://mcp.jam.dev/mcp", symbol: "ladybug.fill", tint: .pink, category: .developer, auth: .oauth),
        .init(id: "apify", name: "Apify", publisher: "Apify", summary: "Run thousands of web scrapers and automation Actors.",
              url: "https://mcp.apify.com", symbol: "ant.fill", tint: .green, category: .developer,
              auth: .token(.init(label: "API token", helpURL: URL(string: "https://console.apify.com/settings/integrations")))),

        // Business & Commerce
        .init(id: "stripe", name: "Stripe", publisher: "Stripe", summary: "Customers, payments, invoices and subscriptions.",
              url: "https://mcp.stripe.com", symbol: "creditcard.fill", tint: .indigo, category: .business, auth: .oauth),
        .init(id: "paypal", name: "PayPal", publisher: "PayPal", summary: "Invoices, orders, disputes and transactions.",
              url: "https://mcp.paypal.com/mcp", symbol: "dollarsign.circle.fill", tint: .blue, category: .business, auth: .oauth),
        .init(id: "square", name: "Square", publisher: "Block", summary: "Payments, orders, catalog and customers.",
              url: "https://mcp.squareup.com/mcp", symbol: "square.fill", tint: .primary, category: .business, auth: .oauth),
        .init(id: "intercom", name: "Intercom", publisher: "Intercom", summary: "Customer conversations and contacts.",
              url: "https://mcp.intercom.com/mcp", symbol: "bubble.left.and.bubble.right.fill", tint: .blue, category: .business, auth: .oauth),
        .init(id: "webflow", name: "Webflow", publisher: "Webflow", summary: "Sites, CMS collections and pages.",
              url: "https://mcp.webflow.com/mcp", symbol: "w.square.fill", tint: .blue, category: .business, auth: .oauth),
        .init(id: "wix", name: "Wix", publisher: "Wix", summary: "Manage your Wix sites, stores and bookings.",
              url: "https://mcp.wix.com/mcp", symbol: "globe.americas.fill", tint: .primary, category: .business, auth: .oauth),

        // Travel & Lifestyle
        .init(id: "kiwi", name: "Kiwi.com Flights", publisher: "Kiwi.com", summary: "Search flights and fares worldwide.",
              url: "https://mcp.kiwi.com", symbol: "airplane", tint: .teal, category: .travel, auth: .none),
    ]

    static let collections: [MCPCollection] = [
        .init(id: "starter", title: "Instant Starters", subtitle: "Work right away — no accounts needed",
              symbol: "bolt.fill", colors: [.blue, .cyan],
              entryIDs: ["exa", "deepwiki", "kiwi", "mslearn", "awsknowledge", "gitmcp"]),
        .init(id: "everyday", title: "Everyday Assistant", subtitle: "Search, travel, tasks, notes and files",
              symbol: "sparkles", colors: [.purple, .pink],
              entryIDs: ["exa", "kiwi", "todoist", "notion", "granola", "dropbox"]),
        .init(id: "research", title: "Research Desk", subtitle: "Web search and trusted documentation",
              symbol: "books.vertical.fill", colors: [.indigo, .blue],
              entryIDs: ["exa", "deepwiki", "context7", "huggingface", "mslearn", "awsknowledge"]),
        .init(id: "developer", title: "Developer Toolkit", subtitle: "Code, issues, errors and deploys",
              symbol: "hammer.fill", colors: [.gray, .indigo],
              entryIDs: ["github", "linear", "sentry", "vercel", "supabase", "context7"]),
        .init(id: "operate", title: "Ship & Operate", subtitle: "Infra, databases and analytics",
              symbol: "gauge.with.dots.needle.67percent", colors: [.orange, .red],
              entryIDs: ["cloudflare", "netlify", "neon", "posthog", "grafana", "sentry"]),
        .init(id: "team", title: "Team Workspace", subtitle: "Docs, projects and boards",
              symbol: "person.3.fill", colors: [.teal, .green],
              entryIDs: ["notion", "atlassian", "monday", "clickup", "airtable", "canva"]),
        .init(id: "commerce", title: "Commerce", subtitle: "Payments, customers and storefronts",
              symbol: "cart.fill", colors: [.green, .mint],
              entryIDs: ["stripe", "paypal", "square", "intercom", "webflow", "wix"]),
    ]
}
