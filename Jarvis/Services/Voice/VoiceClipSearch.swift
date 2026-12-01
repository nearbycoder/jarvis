import Foundation

/// Searches open, direct-download audio archives (Wikimedia Commons, Internet Archive, Apple Podcasts)
/// for clean, single-speaker voice recordings in iOS-decodable formats (FLAC, WAV, MP3, M4A).
enum VoiceClipSearch {
    struct ClipResult: Equatable, Sendable {
        var title: String
        var source: String
        var url: String
        var format: String
        var durationSeconds: Double?
        var notes: String
        /// Higher priority for dry solo studio/speech clips over multi-guest podcasts.
        var soloConfidence: Int
    }

    static func search(query: String, limit: Int = 8, session: URLSession = .shared) async -> [ClipResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        async let wikimedia = searchWikimedia(query: trimmed, session: session)
        async let archive = searchInternetArchive(query: trimmed, session: session)
        async let podcasts = searchPodcasts(query: trimmed, session: session)

        let combined = await wikimedia + archive + podcasts
        var seen = Set<String>()
        let deduped = combined.filter { seen.insert($0.url).inserted }
        let ranked = deduped.sorted { a, b in
            if a.soloConfidence != b.soloConfidence { return a.soloConfidence > b.soloConfidence }
            return a.title.count < b.title.count
        }
        return Array(ranked.prefix(max(1, min(limit, 12))))
    }

    // MARK: Wikimedia Commons (BBC Radio 4 Voice clips, studio FLAC/WAV/MP3)

    private static func searchWikimedia(query: String, session: URLSession) async -> [ClipResult] {
        var results: [ClipResult] = []
        for searchTerm in ["\(query) voice filetype:audio", "\(query) filetype:audio"] {
            var comps = URLComponents(string: "https://commons.wikimedia.org/w/api.php")!
            comps.queryItems = [
                .init(name: "action", value: "query"),
                .init(name: "format", value: "json"),
                .init(name: "formatversion", value: "2"),
                .init(name: "generator", value: "search"),
                .init(name: "gsrsearch", value: searchTerm),
                .init(name: "gsrnamespace", value: "6"),
                .init(name: "gsrlimit", value: "8"),
                .init(name: "prop", value: "imageinfo"),
                .init(name: "iiprop", value: "url|mime|size|duration"),
            ]
            guard let url = comps.url else { continue }
            var req = URLRequest(url: url)
            req.setValue("Jarvis/1.0 (open-source iOS voice assistant)", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 12
            guard let (data, resp) = try? await session.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else { continue }

            struct Reply: Decodable {
                struct Query: Decodable { var pages: [Page]? }
                struct Page: Decodable { var title: String; var index: Int?; var imageinfo: [Info]? }
                struct Info: Decodable { var url: String; var mime: String?; var duration: Double?; var size: Int? }
                var query: Query?
            }
            guard let decoded = try? JSONDecoder().decode(Reply.self, from: data) else { continue }
            let pages = (decoded.query?.pages ?? []).sorted { ($0.index ?? 0) < ($1.index ?? 0) }
            for page in pages {
                guard let info = page.imageinfo?.first else { continue }
                let mime = (info.mime ?? "").lowercased()
                let ext = URL(string: info.url)?.pathExtension.lowercased() ?? ""
                guard isDecodableFormat(ext: ext, mime: mime) else { continue }
                let cleanTitle = page.title.replacingOccurrences(of: "File:", with: "")
                let lower = cleanTitle.lowercased()
                if lower.contains("song") || lower.contains("music") || lower.contains("anthem") || lower.contains("symphony") {
                    continue
                }
                let isBBCOrVoice = lower.contains("voice") || lower.contains("bbc") || lower.contains("speech")
                results.append(ClipResult(
                    title: cleanTitle,
                    source: "Wikimedia Commons",
                    url: info.url,
                    format: ext.uppercased(),
                    durationSeconds: info.duration,
                    notes: isBBCOrVoice ? "Dry solo voice clip (high cleanliness)" : "Wikimedia audio clip",
                    soloConfidence: isBBCOrVoice ? 95 : 80
                ))
            }
            if results.count >= 4 { break }
        }
        return results
    }

    // MARK: Internet Archive (lectures, speeches, audiobooks — solo MP3/FLAC/WAV)

    private static func searchInternetArchive(query: String, session: URLSession) async -> [ClipResult] {
        let escaped = query.replacingOccurrences(of: "\"", with: "")
        let lucene = "mediatype:audio AND (title:\"\(escaped)\" OR creator:\"\(escaped)\")"
        var comps = URLComponents(string: "https://archive.org/advancedsearch.php")!
        comps.queryItems = [
            .init(name: "q", value: lucene),
            .init(name: "fl[]", value: "identifier"),
            .init(name: "fl[]", value: "title"),
            .init(name: "fl[]", value: "creator"),
            .init(name: "sort[]", value: "downloads desc"),
            .init(name: "rows", value: "6"),
            .init(name: "output", value: "json"),
        ]
        guard let url = comps.url else { return [] }
        var req = URLRequest(url: url)
        req.setValue("Jarvis/1.0 (open-source iOS voice assistant)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 12
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }

        struct SearchReply: Decodable {
            struct Response: Decodable { var docs: [Doc] }
            struct Doc: Decodable { var identifier: String; var title: String? }
            var response: Response
        }
        guard let decoded = try? JSONDecoder().decode(SearchReply.self, from: data) else { return [] }

        let docs = decoded.response.docs.filter { doc in
            let lower = (doc.title ?? doc.identifier).lowercased()
            return !lower.contains("music") && !lower.contains("remix") && !lower.contains("soundtrack")
                && !lower.contains("concert") && !lower.contains("tribute")
        }.prefix(4)

        return await withTaskGroup(of: ClipResult?.self) { group in
            for doc in docs {
                group.addTask {
                    await fetchArchiveAudioFile(identifier: doc.identifier, itemTitle: doc.title ?? doc.identifier, session: session)
                }
            }
            var found: [ClipResult] = []
            for await item in group {
                if let item { found.append(item) }
            }
            return found
        }
    }

    private static func fetchArchiveAudioFile(identifier: String, itemTitle: String, session: URLSession) async -> ClipResult? {
        guard let metaURL = URL(string: "https://archive.org/metadata/\(identifier)/files") else { return nil }
        var req = URLRequest(url: metaURL)
        req.setValue("Jarvis/1.0 (open-source iOS voice assistant)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 10
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }

        struct FilesReply: Decodable {
            struct FileEntry: Decodable {
                var name: String
                var format: String?
                var length: String?
                var size: String?
            }
            var result: [FileEntry]?
        }
        guard let files = (try? JSONDecoder().decode(FilesReply.self, from: data))?.result else { return nil }

        // Prefer compact clean MP3/M4A/WAV/FLAC voice files (skipping tiny jingles < 8s or huge uncompressed WAVs > 80MB).
        let candidates = files.compactMap { entry -> (entry: FilesReply.FileEntry, ext: String, dur: Double?, rank: Int)? in
            let ext = (entry.name as NSString).pathExtension.lowercased()
            guard ["mp3", "m4a", "wav", "flac", "aac"].contains(ext) else { return nil }
            let lower = entry.name.lowercased()
            if lower.contains("intro") || lower.contains("theme") || lower.contains("music") || lower.contains("promo") { return nil }
            let dur = entry.length.flatMap(parseDuration)
            if let dur, dur < 6 { return nil }
            let size = entry.size.flatMap(Int64.init) ?? 0
            if ext == "wav" && size > 40_000_000 { return nil }
            let rank = ext == "mp3" ? 3 : (ext == "m4a" ? 2 : 1)
            return (entry, ext, dur, rank)
        }.sorted { a, b in
            if a.rank != b.rank { return a.rank > b.rank }
            return (a.dur ?? 9999) < (b.dur ?? 9999)
        }

        guard let best = candidates.first else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?")
        let encodedName = best.entry.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? best.entry.name
        let downloadURL = "https://archive.org/download/\(identifier)/\(encodedName)"
        let lowerTitle = itemTitle.lowercased()
        let isSoloHint = lowerTitle.contains("lecture") || lowerTitle.contains("speech")
            || lowerTitle.contains("audiobook") || lowerTitle.contains("talk") || lowerTitle.contains("reading")
        return ClipResult(
            title: itemTitle,
            source: "Internet Archive",
            url: downloadURL,
            format: best.ext.uppercased(),
            durationSeconds: best.dur,
            notes: isSoloHint ? "Solo talk/lecture recording (supports byte-range seeking)" : "Internet Archive audio",
            soloConfidence: isSoloHint ? 85 : 70
        )
    }

    // MARK: Apple iTunes Podcasts (modern speakers & solo podcasts)

    private static func searchPodcasts(query: String, session: URLSession) async -> [ClipResult] {
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [
            .init(name: "media", value: "podcast"),
            .init(name: "entity", value: "podcastEpisode"),
            .init(name: "term", value: query),
            .init(name: "limit", value: "6"),
        ]
        guard let url = comps.url else { return [] }
        var req = URLRequest(url: url)
        req.setValue(NativeTools.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 12
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }

        struct Reply: Decodable {
            struct Episode: Decodable {
                var trackName: String?
                var collectionName: String?
                var episodeUrl: String?
                var episodeFileExtension: String?
                var trackTimeMillis: Int?
            }
            var results: [Episode]?
        }
        guard let episodes = (try? JSONDecoder().decode(Reply.self, from: data))?.results else { return [] }

        var out: [ClipResult] = []
        for ep in episodes {
            guard let epURL = ep.episodeUrl, !epURL.isEmpty else { continue }
            let ext = (ep.episodeFileExtension ?? URL(string: epURL)?.pathExtension ?? "mp3").lowercased()
            guard isDecodableFormat(ext: ext, mime: "") else { continue }
            let title = ep.trackName ?? "Podcast episode"
            let show = ep.collectionName ?? ""
            let lower = (title + " " + show).lowercased()
            // Downrank multi-person interviews/panels unless needed.
            let likelyMultiSpeaker = lower.contains("interview") || lower.contains("panel")
                || lower.contains("roundtable") || lower.contains("q&a") || lower.contains(" with ")
            let dur = ep.trackTimeMillis.map { Double($0) / 1000.0 }
            out.append(ClipResult(
                title: show.isEmpty ? title : "\(title) (\(show))",
                source: "Podcast",
                url: epURL,
                format: ext.uppercased(),
                durationSeconds: dur,
                notes: likelyMultiSpeaker
                    ? "Podcast (may have host + guest — verify single speaker / try mid-episode offset)"
                    : "Podcast episode (pass start_seconds ~90+ if there is intro music)",
                soloConfidence: likelyMultiSpeaker ? 40 : 60
            ))
        }
        return out
    }

    private static func isDecodableFormat(ext: String, mime: String) -> Bool {
        if ["ogg", "oga", "opus", "webm"].contains(ext) { return false }
        if mime.contains("ogg") || mime.contains("opus") || mime.contains("webm") { return false }
        if ["flac", "wav", "mp3", "m4a", "aac", "aiff", "aif", "mp4"].contains(ext) { return true }
        return mime.contains("flac") || mime.contains("wav") || mime.contains("mpeg") || mime.contains("mp4") || mime.contains("aac")
    }

    private static func parseDuration(_ raw: String) -> Double? {
        if let seconds = Double(raw) { return seconds }
        let parts = raw.split(separator: ":").compactMap { Double($0) }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        return nil
    }
}
