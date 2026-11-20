import Foundation

/// Turns written text into the spoken form Reverb was trained on.
///
/// The reference pipelines use Verbalis (C++/TS/Python, no Swift API). Conform to this
/// protocol to plug a better verbalizer in; `ReverbTextNormalizer` is the built-in one.
public protocol ReverbTextNormalizing: Sendable {
    func normalize(_ text: String, language: String) -> String
}

/// Built-in rule-based verbalizer for the seven Reverb languages.
///
/// Handles markdown and other chat-style formatting (LLM replies are spoken
/// as-is), URLs and e-mail addresses, typography, currency, percentages,
/// times, ordinals, years, decimals, grouped numbers, common symbols and
/// abbreviations; all numbers are spelled with the language's `NumberFormatter`
/// `.spellOut` rules.
public struct ReverbTextNormalizer: ReverbTextNormalizing {
    /// Strip markdown syntax (headers, emphasis, list bullets, code fences, links, tables).
    public var stripsMarkdown: Bool
    /// Drop emoji and pictographs, which the model would otherwise mumble.
    public var stripsEmoji: Bool

    public init(stripsMarkdown: Bool = true, stripsEmoji: Bool = true) {
        self.stripsMarkdown = stripsMarkdown
        self.stripsEmoji = stripsEmoji
    }

    public func normalize(_ text: String, language: String) -> String {
        let lang = Language(code: language)
        var s = text
        if stripsMarkdown { s = Self.stripMarkdown(s) }
        s = Self.typography(s)
        if stripsEmoji { s = Self.removeEmoji(s) }
        s = Self.urlsAndEmails(s, lang)
        s = Self.abbreviations(s, lang)
        s = Self.currency(s, lang)
        s = Self.percent(s, lang)
        s = Self.times(s, lang)
        s = Self.ordinals(s, lang)
        s = Self.years(s, lang)
        s = Self.decimals(s, lang)
        s = Self.groupedNumbers(s, lang)
        s = Self.plainNumbers(s, lang)
        s = Self.symbols(s, lang)
        return s.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
            .replacingOccurrences(of: " \n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Language data

    struct Language {
        let code: String
        let locale: Locale
        let percent: String
        let point: String
        let and: String
        let plus: String
        let minus: String
        let equals: String
        let at: String
        let dot: String
        let degrees: String
        let currencies: [String: (one: String, many: String, cent: String, cents: String)]
        let decimalSeparator: Character
        let groupSeparators: Set<Character>

        init(code: String) {
            self.code = Reverb.languages.contains(code) ? code : "en"
            locale = Locale(identifier: self.code)
            switch self.code {
            case "de":
                percent = "Prozent"; point = "Komma"; and = "und"; plus = "plus"; minus = "minus"; equals = "gleich"
                at = "at"; dot = "Punkt"; degrees = "Grad"
                currencies = ["$": ("Dollar", "Dollar", "Cent", "Cent"), "€": ("Euro", "Euro", "Cent", "Cent"),
                              "£": ("Pfund", "Pfund", "Penny", "Pence"), "¥": ("Yen", "Yen", "", "")]
            case "es":
                percent = "por ciento"; point = "coma"; and = "y"; plus = "más"; minus = "menos"; equals = "igual a"
                at = "arroba"; dot = "punto"; degrees = "grados"
                currencies = ["$": ("dólar", "dólares", "centavo", "centavos"), "€": ("euro", "euros", "céntimo", "céntimos"),
                              "£": ("libra", "libras", "penique", "peniques"), "¥": ("yen", "yenes", "", "")]
            case "fr":
                percent = "pour cent"; point = "virgule"; and = "et"; plus = "plus"; minus = "moins"; equals = "égal"
                at = "arobase"; dot = "point"; degrees = "degrés"
                currencies = ["$": ("dollar", "dollars", "cent", "cents"), "€": ("euro", "euros", "centime", "centimes"),
                              "£": ("livre", "livres", "penny", "pence"), "¥": ("yen", "yens", "", "")]
            case "it":
                percent = "per cento"; point = "virgola"; and = "e"; plus = "più"; minus = "meno"; equals = "uguale"
                at = "chiocciola"; dot = "punto"; degrees = "gradi"
                currencies = ["$": ("dollaro", "dollari", "centesimo", "centesimi"), "€": ("euro", "euro", "centesimo", "centesimi"),
                              "£": ("sterlina", "sterline", "penny", "pence"), "¥": ("yen", "yen", "", "")]
            case "pl":
                percent = "procent"; point = "przecinek"; and = "i"; plus = "plus"; minus = "minus"; equals = "równa się"
                at = "małpa"; dot = "kropka"; degrees = "stopni"
                currencies = ["$": ("dolar", "dolarów", "cent", "centów"), "€": ("euro", "euro", "cent", "centów"),
                              "£": ("funt", "funtów", "pens", "pensów"), "¥": ("jen", "jenów", "", ""),
                              "zł": ("złoty", "złotych", "grosz", "groszy")]
            case "pt":
                percent = "por cento"; point = "vírgula"; and = "e"; plus = "mais"; minus = "menos"; equals = "igual a"
                at = "arroba"; dot = "ponto"; degrees = "graus"
                currencies = ["$": ("dólar", "dólares", "centavo", "centavos"), "€": ("euro", "euros", "cêntimo", "cêntimos"),
                              "£": ("libra", "libras", "pêni", "pence"), "¥": ("iene", "ienes", "", ""),
                              "R$": ("real", "reais", "centavo", "centavos")]
            default:
                percent = "percent"; point = "point"; and = "and"; plus = "plus"; minus = "minus"; equals = "equals"
                at = "at"; dot = "dot"; degrees = "degrees"
                currencies = ["$": ("dollar", "dollars", "cent", "cents"), "€": ("euro", "euros", "cent", "cents"),
                              "£": ("pound", "pounds", "penny", "pence"), "¥": ("yen", "yen", "", ""),
                              "₹": ("rupee", "rupees", "paisa", "paise")]
            }
            decimalSeparator = self.code == "en" ? "." : ","
            groupSeparators = self.code == "en" ? [","] : [".", "\u{00A0}", "\u{202F}"]
        }

        func spell(_ value: Int) -> String {
            let f = NumberFormatter()
            f.locale = locale
            f.numberStyle = .spellOut
            // ICU inserts soft hyphens into long compounds (German "drei\u{AD}und\u{AD}zwanzig").
            return (f.string(from: NSNumber(value: value)) ?? String(value)).replacingOccurrences(of: "\u{00AD}", with: "")
        }

        func spellDigits(_ digits: Substring) -> String {
            digits.compactMap { $0.wholeNumberValue }.map { spell($0) }.joined(separator: " ")
        }
    }

    // MARK: - Regex helper

    /// Replaces every match of `pattern` using `transform` (given the capture groups; nil groups as "").
    static func replace(_ text: String, _ pattern: String, options: NSRegularExpression.Options = [], _ transform: ([String]) -> String?) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for match in matches {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let groups = (0..<match.numberOfRanges).map { i -> String in
                let r = match.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
            result += transform(groups) ?? groups[0]
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    // MARK: - Passes

    static func stripMarkdown(_ text: String) -> String {
        var s = text
        s = replace(s, #"```[\s\S]*?```"#) { _ in " " }                      // code blocks are not read aloud
        s = replace(s, #"!\[([^\]]*)\]\([^)]*\)"#) { $0[1] }                  // images → alt text
        s = replace(s, #"\[([^\]]+)\]\([^)]*\)"#) { $0[1] }                   // links → their text
        s = replace(s, #"`([^`]*)`"#) { $0[1] }                               // inline code
        s = replace(s, #"(?m)^\s{0,3}#{1,6}\s+(.*?)\s*#*\s*$"#) { g in        // headings end a sentence
            let h = g[1]
            return h.last.map { ".!?:".contains($0) } == true ? h : h + "."
        }
        s = replace(s, #"(?m)^\s*>\s?"#) { _ in "" }                          // block quotes
        s = replace(s, #"(?m)^\s*[-*+•]\s+"#) { _ in "" }                     // bullets
        s = replace(s, #"(?m)^\s*(\d+)[.)]\s+"#) { g in "\(g[1]), " }         // numbered items
        s = replace(s, #"(?m)^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?\s*$"#) { _ in "" }  // table rules
        s = replace(s, #"(?m)^\s*-{3,}\s*$|^\s*\*{3,}\s*$"#) { _ in "" }      // horizontal rules
        s = s.replacingOccurrences(of: " | ", with: ", ").replacingOccurrences(of: "|", with: " ")
        s = replace(s, #"(\*\*|__)(.+?)\1"#) { $0[2] }                        // bold
        s = replace(s, #"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])"#) { $0[1] } // italics
        s = replace(s, #"(?<![\w_])_(?!\s)(.+?)(?<!\s)_(?![\w_])"#) { $0[1] }
        s = replace(s, #"~~(.+?)~~"#) { $0[1] }
        // Line breaks between list items / paragraphs become sentence breaks.
        s = replace(s, #"([^\s.!?:;,])\s*\n+"#) { "\($0[1]). " }
        s = s.replacingOccurrences(of: "\n", with: " ")
        return s
    }

    static func typography(_ text: String) -> String {
        var s = text
        let map: [(String, String)] = [("“", "\""), ("”", "\""), ("„", "\""), ("‟", "\""), ("«", "\""), ("»", "\""),
                                       ("‘", "'"), ("’", "'"), ("‚", "'"), ("′", "'"), ("″", "\""),
                                       ("…", "..."), ("\u{00A0}", " "), ("\u{2009}", " "), ("\u{200B}", ""), ("\u{00AD}", ""),
                                       ("–", " - "), ("−", "-")]
        for (from, to) in map { s = s.replacingOccurrences(of: from, with: to) }
        s = replace(s, #"\s*—\s*"#) { _ in " — " }
        return s
    }

    static func removeEmoji(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            let p = scalar.properties
            if p.isEmojiPresentation { return false }
            if p.isEmoji && scalar.value > 0x238C { return false }  // pictographs, not digits/#/*
            if scalar.value == 0xFE0F || scalar.value == 0x200D { return false }
            return true
        }))
    }

    static func urlsAndEmails(_ text: String, _ lang: Language) -> String {
        var s = replace(text, #"\b([A-Za-z0-9._%+-]+)@([A-Za-z0-9.-]+\.[A-Za-z]{2,})\b"#) { g in
            "\(g[1].replacingOccurrences(of: ".", with: " \(lang.dot) ")) \(lang.at) \(g[2].replacingOccurrences(of: ".", with: " \(lang.dot) "))"
        }
        s = replace(s, #"\bhttps?://(?:www\.)?([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)[^\s)\]]*"#) { g in
            g[1].replacingOccurrences(of: ".", with: " \(lang.dot) ")
        }
        s = replace(s, #"\bwww\.([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)[^\s)\]]*"#) { g in
            g[1].replacingOccurrences(of: ".", with: " \(lang.dot) ")
        }
        return s
    }

    static func abbreviations(_ text: String, _ lang: Language) -> String {
        guard lang.code == "en" else {
            var s = text
            if lang.code == "de" {
                for (a, b) in [("z.B.", "zum Beispiel"), ("z. B.", "zum Beispiel"), ("d.h.", "das heißt"), ("usw.", "und so weiter"),
                               ("bzw.", "beziehungsweise"), ("ca.", "circa"), ("Dr.", "Doktor"), ("Nr.", "Nummer")] {
                    s = s.replacingOccurrences(of: a, with: b)
                }
            } else if lang.code == "fr" {
                for (a, b) in [("M.", "Monsieur"), ("Mme", "Madame"), ("Dr", "Docteur"), ("etc.", "et cetera")] {
                    s = replace(s, "(?<![\\w])\(NSRegularExpression.escapedPattern(for: a))(?=\\s)") { _ in b }
                }
            } else if ["es", "pt", "it"].contains(lang.code) {
                s = s.replacingOccurrences(of: "etc.", with: "etcétera")
                s = replace(s, #"\bDr\.(?=\s)"#) { _ in lang.code == "it" ? "Dottor" : "Doctor" }
                s = replace(s, #"\bSr\.(?=\s)"#) { _ in lang.code == "pt" ? "Senhor" : "Señor" }
                s = replace(s, #"\bSra\.(?=\s)"#) { _ in lang.code == "pt" ? "Senhora" : "Señora" }
            }
            return s
        }
        var s = text
        let titles: [(String, String)] = [("Mr", "Mister"), ("Mrs", "Missus"), ("Ms", "Miz"), ("Dr", "Doctor"), ("Prof", "Professor"),
                                          ("Jr", "Junior"), ("Sr", "Senior"), ("St", "Saint"), ("Mt", "Mount"), ("Lt", "Lieutenant"),
                                          ("Gen", "General"), ("Capt", "Captain"), ("Sgt", "Sergeant")]
        for (abbr, full) in titles {
            s = replace(s, "\\b\(abbr)\\.(?=\\s+[A-Z])") { _ in full }
        }
        let phrases: [(String, String)] = [(#"\be\.g\.,?"#, "for example,"), (#"\bi\.e\.,?"#, "that is,"), (#"\betc\."#, "et cetera."),
                                           (#"\bvs\.?(?=\s)"#, "versus"), (#"\bapprox\."#, "approximately"), (#"\bNo\.(?=\s*\d)"#, "number"),
                                           (#"\bw/(?=\s)"#, "with"), (#"\bw/o\b"#, "without"), (#"\bAM\b"#, "a m"), (#"\bPM\b"#, "p m"),
                                           (#"\bASAP\b"#, "as soon as possible"), (#"\bFYI\b"#, "for your information")]
        for (pattern, full) in phrases { s = replace(s, pattern) { _ in full } }
        let units: [(String, String)] = [("km/h", "kilometers per hour"), ("mph", "miles per hour"), ("km", "kilometers"), ("kg", "kilograms"),
                                         ("cm", "centimeters"), ("mm", "millimeters"), ("ml", "milliliters"), ("lbs", "pounds"), ("lb", "pounds"),
                                         ("ft", "feet"), ("GB", "gigabytes"), ("MB", "megabytes"), ("TB", "terabytes"), ("GHz", "gigahertz"),
                                         ("°C", "degrees Celsius"), ("°F", "degrees Fahrenheit"), ("hrs", "hours"), ("mins", "minutes")]
        for (unit, full) in units {
            s = replace(s, "(\\d)\\s?\(NSRegularExpression.escapedPattern(for: unit))(?![\\w])") { "\($0[1]) \(full)" }
        }
        return s
    }

    /// "1,234.5" (en) / "1.234,5" (others) → Double-free parts.
    private static func numberPattern(_ lang: Language) -> String {
        lang.code == "en" ? #"(\d{1,3}(?:,\d{3})+|\d+)(?:\.(\d+))?"# : #"(\d{1,3}(?:[.\u00A0\u202F ]\d{3})+|\d+)(?:,(\d+))?"#
    }

    private static func integer(_ grouped: String, _ lang: Language) -> Int? {
        Int(grouped.filter(\.isNumber))
    }

    static func currency(_ text: String, _ lang: Language) -> String {
        let symbols = lang.currencies.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern).joined(separator: "|")
        let scales = #"(?:\s?(thousand|million|billion|trillion|k|m|bn|K|M|B)\b)?"#
        let number = numberPattern(lang)
        // Prefix symbol: $12.50, € 3, $4.5 million
        var s = replace(text, "(\(symbols))\\s?\(number)\(scales)") { g in
            spellMoney(symbol: g[1], whole: g[2], fraction: g[3], scale: g[4], lang)
        }
        // Suffix symbol: 12,50 €, 20 zł
        s = replace(s, "\(number)\\s?(\(symbols))(?![\\w])") { g in
            spellMoney(symbol: g[3], whole: g[1], fraction: g[2], scale: "", lang)
        }
        return s
    }

    private static func spellMoney(symbol: String, whole: String, fraction: String, scale: String, _ lang: Language) -> String? {
        guard let names = lang.currencies[symbol], let value = integer(whole, lang) else { return nil }
        let scaleWord: String = switch scale.lowercased() {
        case "k", "thousand": "thousand"
        case "m", "million": "million"
        case "b", "bn", "billion": "billion"
        case "trillion": "trillion"
        default: ""
        }
        if !scaleWord.isEmpty {
            let amount = fraction.isEmpty ? lang.spell(value) : "\(lang.spell(value)) \(lang.point) \(lang.spellDigits(Substring(fraction)))"
            return "\(amount) \(scaleWord) \(names.many)"
        }
        var parts = ["\(lang.spell(value)) \(value == 1 ? names.one : names.many)"]
        if !fraction.isEmpty, !names.cent.isEmpty, let cents = Int(fraction.prefix(2).padding(toLength: 2, withPad: "0", startingAt: 0)), cents > 0 {
            parts.append("\(lang.spell(cents)) \(cents == 1 ? names.cent : names.cents)")
        }
        return parts.joined(separator: " \(lang.and) ")
    }

    static func percent(_ text: String, _ lang: Language) -> String {
        replace(text, "\(numberPattern(lang))\\s?%") { g in
            guard let whole = integer(g[1], lang) else { return nil }
            let spoken = g[2].isEmpty ? lang.spell(whole) : "\(lang.spell(whole)) \(lang.point) \(lang.spellDigits(Substring(g[2])))"
            return "\(spoken) \(lang.percent)"
        }
    }

    static func times(_ text: String, _ lang: Language) -> String {
        replace(text, #"\b([01]?\d|2[0-3]):([0-5]\d)(?::[0-5]\d)?\s?([AaPp])?\.?\s?(?:[Mm]\.?)?(?:\s?Uhr\b)?(?=[\s.,!?;]|$)"#) { g in
            guard let h = Int(g[1]), let m = Int(g[2]) else { return nil }
            let meridiem = g[3].lowercased()
            if lang.code == "en" {
                let minutes = m == 0 ? (meridiem.isEmpty ? "o'clock" : "") : (m < 10 ? "oh \(lang.spell(m))" : lang.spell(m))
                let suffix = meridiem.isEmpty ? "" : (meridiem == "a" ? " a m" : " p m")
                return ([lang.spell(h), minutes].filter { !$0.isEmpty }.joined(separator: " ")) + suffix
            }
            let hourWord: String = switch lang.code {
            case "de": "Uhr"
            case "pl": ""
            default: ""
            }
            if lang.code == "de" { return m == 0 ? "\(lang.spell(h)) Uhr" : "\(lang.spell(h)) \(hourWord) \(lang.spell(m))" }
            return m == 0 ? lang.spell(h) : "\(lang.spell(h)) \(lang.spell(m))"
        }
    }

    static func ordinals(_ text: String, _ lang: Language) -> String {
        guard lang.code == "en" else { return text }
        return replace(text, #"\b(\d+)(st|nd|rd|th)\b"#) { g in
            guard let n = Int(g[1]) else { return nil }
            return englishOrdinal(lang.spell(n))
        }
    }

    static func englishOrdinal(_ cardinal: String) -> String {
        let irregular = ["one": "first", "two": "second", "three": "third", "five": "fifth", "eight": "eighth",
                         "nine": "ninth", "twelve": "twelfth"]
        // Only the last word (after a space or hyphen) changes.
        let separators = CharacterSet(charactersIn: " -")
        guard let range = cardinal.rangeOfCharacter(from: separators, options: .backwards) else {
            return ordinalWord(cardinal, irregular)
        }
        return String(cardinal[..<range.upperBound]) + ordinalWord(String(cardinal[range.upperBound...]), irregular)
    }

    private static func ordinalWord(_ word: String, _ irregular: [String: String]) -> String {
        if let w = irregular[word] { return w }
        if word.hasSuffix("y") { return word.dropLast() + "ieth" }
        return word + "th"
    }

    static func years(_ text: String, _ lang: Language) -> String {
        guard lang.code == "en" else { return text }
        let cue = #"(?i)\b(in|since|by|from|until|till|to|year|of|during|before|after|circa|around|early|late|mid|january|february|march|april|may|june|july|august|september|october|november|december|\d{1,2},?)\s+(1[1-9]\d\d|20\d\d)\b(?!\s*(?:%|people|percent|dollars|\d))"#
        var s = replace(text, cue) { g in
            guard let y = Int(g[2]) else { return nil }
            return "\(g[1]) \(spellYear(y, lang))"
        }
        // Decades: 1990s, the '90s
        s = replace(s, #"\b(1[1-9]|20)(\d)0s\b"#) { g in
            guard let century = Int(g[1]), let decade = Int(g[2]) else { return nil }
            let tens = decade == 0 ? "hundreds" : englishPlural(lang.spell(decade * 10))
            return decade == 0 && century == 20 ? "two thousands" : "\(lang.spell(century)) \(tens)"
        }
        return s
    }

    static func spellYear(_ year: Int, _ lang: Language) -> String {
        if (2000...2009).contains(year) { return lang.spell(year) }
        let head = year / 100, tail = year % 100
        if tail == 0 { return "\(lang.spell(head)) hundred" }
        if tail < 10 { return "\(lang.spell(head)) oh \(lang.spell(tail))" }
        return "\(lang.spell(head)) \(lang.spell(tail))"
    }

    private static func englishPlural(_ tens: String) -> String {
        tens.hasSuffix("y") ? tens.dropLast() + "ies" : tens + "s"
    }

    static func decimals(_ text: String, _ lang: Language) -> String {
        let sep = NSRegularExpression.escapedPattern(for: String(lang.decimalSeparator))
        return replace(text, "(?<![\\d.,])(-)?(\\d+)\(sep)(\\d+)(?![\\d])") { g in
            guard let whole = Int(g[2]) else { return nil }
            let sign = g[1].isEmpty ? "" : "\(lang.minus) "
            return "\(sign)\(lang.spell(whole)) \(lang.point) \(lang.spellDigits(Substring(g[3])))"
        }
    }

    static func groupedNumbers(_ text: String, _ lang: Language) -> String {
        let pattern = lang.code == "en" ? #"\b\d{1,3}(?:,\d{3})+\b"# : #"\b\d{1,3}(?:[.\u00A0\u202F]\d{3})+\b"#
        return replace(text, pattern) { g in integer(g[0], lang).map { lang.spell($0) } }
    }

    static func plainNumbers(_ text: String, _ lang: Language) -> String {
        // Letters glued to digits ("A4", "iPhone16") are read as separate words.
        var s = text.replacingOccurrences(of: #"(?<=\p{L})(?=\d)|(?<=\d)(?=\p{L})"#, with: " ", options: .regularExpression)
        s = replace(s, #"(^|\s)-(?=\d)"#) { "\($0[1])\(lang.minus) " }
        return replace(s, #"\d+"#) { g in
            // Long digit strings (phone numbers, codes) are read digit by digit.
            if g[0].count > 9 { return lang.spellDigits(Substring(g[0])) }
            return Int(g[0]).map { lang.spell($0) }
        }
    }

    static func symbols(_ text: String, _ lang: Language) -> String {
        var s = text
        s = replace(s, #"\s*&\s*"#) { _ in " \(lang.and) " }
        s = replace(s, #"\s+\+\s+"#) { _ in " \(lang.plus) " }
        s = replace(s, #"\s+=\s+"#) { _ in " \(lang.equals) " }
        s = replace(s, #"°"#) { _ in " \(lang.degrees)" }
        s = replace(s, #"\s+@\s*"#) { _ in " \(lang.at) " }
        s = replace(s, #"(?<=\w)/(?=\w)"#) { _ in " " }
        s = replace(s, #"[*#_~^<>\\]"#) { _ in " " }
        return s
    }
}
