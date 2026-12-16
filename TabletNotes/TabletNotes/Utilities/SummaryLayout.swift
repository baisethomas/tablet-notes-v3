import Foundation

/// A saved summary, split into the titled sections the Summary tab draws.
///
/// The model has written headings as "**Heading**", "## Heading" and bare
/// lines at different times, and all three are in saved data. No content is
/// ever dropped: a line that is not a heading stays in the section it is in.
struct SummaryLayout: Equatable {
    struct Section: Identifiable, Equatable {
        /// Position in the summary. Titles can repeat, so they cannot be ids.
        let id: Int
        /// Nil for text that comes before the first heading.
        let title: String?
        var lines: [String]

        var content: String { lines.joined(separator: "\n") }
    }

    let sections: [Section]

    init(parsing text: String) {
        var sections: [Section] = []
        var title: String?
        var lines: [String] = []
        var hasTopLevelHash = false

        func closeSection() {
            guard title != nil || !lines.isEmpty else { return }
            sections.append(Section(id: sections.count, title: title, lines: lines))
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            // Under a "##" heading, "###" is a sub-heading even when its name
            // is also a section name ("### Key Quotes" in Memorable Elements).
            let hashLevel = Self.hashLevel(of: line)
            let isSubheading = (hashLevel > 2 && hasTopLevelHash)
                || Self.isPartOfMemorableElements(line, openTitle: title)
            if (1...2).contains(hashLevel) { hasTopLevelHash = true }

            if !isSubheading, let heading = Self.sectionHeading(in: line) {
                closeSection()
                title = heading.title
                lines = heading.remainder.map { [Self.displayLine($0)] } ?? []
            } else {
                lines.append(Self.displayLine(rawLine))
            }
        }
        closeSection()
        self.sections = sections
    }

    /// The summary as readable text with no markdown, for the share sheet.
    var plainText: String {
        sections
            .map { [$0.title, $0.lines.isEmpty ? nil : $0.content].compactMap { $0 }.joined(separator: "\n") }
            .joined(separator: "\n\n")
    }

    // MARK: - Headings

    private static func sectionHeading(in line: String) -> (title: String, remainder: String?)? {
        guard case .section(_, let remainder)? = SummaryDocument.heading(in: line) else {
            // "#" and "##" open a section whatever they are called. "###" and
            // a bold line are sub-headings unless they name a known section.
            guard (1...2).contains(hashLevel(of: line)) else { return nil }
            let title = plainHeading(line)
            return title.isEmpty ? nil : (title, nil)
        }

        guard let remainder else { return (plainHeading(line), nil) }

        // An unmarked "Summary: ..." is a sentence, not a heading.
        guard line.hasPrefix("#") || line.hasPrefix("**"),
              let end = line.range(of: remainder, options: .backwards) else { return nil }
        return (plainHeading(String(line[..<end.lowerBound])), remainder)
    }

    /// "Key Quotes", "Impact Statements" and the like are parts of Memorable
    /// Elements when that section is open, and sections of their own otherwise.
    private static func isPartOfMemorableElements(_ line: String, openTitle: String?) -> Bool {
        guard let openTitle, isMemorableElements(openTitle),
              case .section(.memorableElements, _)? = SummaryDocument.heading(in: line) else { return false }
        return !isMemorableElements(plainHeading(line))
    }

    private static func isMemorableElements(_ title: String) -> Bool {
        title.lowercased().hasPrefix("memorable elements")
    }

    /// 2 for "## Heading", 0 for a line that is not a hash heading ("#23").
    private static func hashLevel(of line: String) -> Int {
        let level = line.prefix { $0 == "#" }.count
        return level <= 6 && line.dropFirst(level).first == " " ? level : 0
    }

    private static func plainHeading(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "#*: \t"))
    }

    // MARK: - Content lines

    static let bulletMarkers = ["- ", "* ", "+ ", "• "]

    private static func displayLine(_ rawLine: String) -> String {
        let line = rawLine.trimmingCharacters(in: .whitespaces)

        if let marker = bulletMarkers.first(where: line.hasPrefix) {
            let isNested = rawLine.first?.isWhitespace == true
            return (isNested ? "    • " : "• ") + withoutInlineMarkup(String(line.dropFirst(marker.count)))
        }

        if hashLevel(of: line) > 0 {
            return plainHeading(line)
        }
        return withoutInlineMarkup(line)
    }

    private static func withoutInlineMarkup(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
    }
}
