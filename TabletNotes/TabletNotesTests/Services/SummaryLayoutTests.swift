import Foundation
import Testing
@testable import TabletNotes

// TAB-154: the Summary tab printed "## Key Points" and "- " as typed.
struct SummaryLayoutTests {
    private let hashSummary = """
    ## Main Scripture Text
    None stated

    ## Key Points
    - **Trust** God's hands
      - even in the dark

    ## Scripture References
    - Romans 8:28
    """

    @Test func hashHeadingsBecomeSectionsAndBulletsAreDrawn() {
        let sections = SummaryLayout(parsing: hashSummary).sections

        #expect(sections.map(\.title) == ["Main Scripture Text", "Key Points", "Scripture References"])
        #expect(sections.map(\.lines) == [
            ["None stated"],
            ["• Trust God's hands", "    • even in the dark"],
            ["• Romans 8:28"]
        ])
    }

    @Test func boldHeadingsGiveTheSameLayoutAsHashHeadings() {
        let bold = """
        **Main Scripture Text**
        None stated

        **Key Points**
        - **Trust** God's hands
          - even in the dark

        **Scripture References**
        - Romans 8:28
        """
        #expect(SummaryLayout(parsing: bold) == SummaryLayout(parsing: hashSummary))
    }

    // The server strips a leading "**" from the summary, so the first heading
    // of many saved summaries is "Main Scripture Text**".
    @Test func firstHeadingThatLostItsOpeningStarsIsStillAHeading() {
        let sections = SummaryLayout(parsing: "Main Scripture Text**\nJohn 3:16").sections
        #expect(sections.map(\.title) == ["Main Scripture Text"])
        #expect(sections.map(\.lines) == [["John 3:16"]])
    }

    @Test func inlineHeadingKeepsTheTextOnItsLine() {
        let sections = SummaryLayout(parsing: "**Brief Summary:** Hope **holds**.\n## Application: Pray daily.").sections
        #expect(sections.map(\.title) == ["Brief Summary", "Application"])
        #expect(sections.map(\.lines) == [["Hope holds."], ["Pray daily."]])
    }

    @Test func subheadingsStayInsideTheirSection() {
        let sections = SummaryLayout(parsing: "## Key Points\n### Hope holds\nText\n**Love acts**\nMore").sections
        #expect(sections.map(\.title) == ["Key Points"])
        #expect(sections.map(\.lines) == [["Hope holds", "Text", "Love acts", "More"]])
    }

    @Test func subheadingNamedLikeASectionStaysInsideItsSection() {
        let nested = SummaryLayout(parsing: "## Memorable Elements\n### Key Quotes\n- Hope holds").sections
        #expect(nested.map(\.title) == ["Memorable Elements"])
        #expect(nested.map(\.lines) == [["Key Quotes", "• Hope holds"]])

        // With no "##" in the summary, "###" is the section level.
        let flat = SummaryLayout(parsing: "### Key Points\nA\n### Scripture References\nB").sections
        #expect(flat.map(\.title) == ["Key Points", "Scripture References"])
    }

    // The server turns "### Key Quotes" into "**Key Quotes**".
    @Test func partsOfMemorableElementsStayInsideIt() {
        let sections = SummaryLayout(parsing: """
        **Memorable Elements (Comprehensive)**
        **Key Quotes**
        - Hope holds
        **Impact Statements:** Love acts.
        **Scripture References**
        - Romans 8:28
        """).sections
        #expect(sections.map(\.title) == ["Memorable Elements (Comprehensive)", "Scripture References"])
        #expect(sections.first?.lines == ["Key Quotes", "• Hope holds", "Impact Statements: Love acts."])
    }

    @Test func partsOfMemorableElementsAreSectionsWithoutIt() {
        let sections = SummaryLayout(parsing: "**Key Quotes**\nA\n**Impact Statements**\nB").sections
        #expect(sections.map(\.title) == ["Key Quotes", "Impact Statements"])
    }

    // The old parser dropped everything before the first heading, which is the
    // whole summary when the model wrote prose with a bold phrase in it.
    @Test func proseWithoutHeadingsIsKept() {
        let sections = SummaryLayout(parsing: "Summary: a **warm** talk.\nIt ended in prayer.").sections
        #expect(sections.map(\.title) == [nil])
        #expect(sections.map(\.lines) == [["Summary: a warm talk.", "It ended in prayer."]])
    }

    @Test func repeatedTitlesKeepDistinctIds() {
        let sections = SummaryLayout(parsing: "## Key Points\nA\n## Key Points\nB").sections
        #expect(sections.map(\.id) == [0, 1])
        #expect(sections.map(\.content) == ["A", "B"])
    }

    @Test func sharedTextHasNoMarkdown() {
        #expect(SummaryLayout(parsing: hashSummary).plainText == """
        Main Scripture Text
        None stated

        Key Points
        • Trust God's hands
            • even in the dark

        Scripture References
        • Romans 8:28
        """)
    }

    @Test func listPreviewHasNoMarkdown() {
        let preview = Sermon.makeSummaryPreview(from: "## Brief Summary\nHope **holds**.\n### Psalm #23")
        #expect(preview == "Brief Summary Hope holds. Psalm #23")
        #expect(Sermon.makeSummaryPreview(from: "## Key Points\n- Hope - real hope\n  * Trust") == "Key Points Hope - real hope Trust")
        // Previews already saved were flattened with the marks still in them.
        #expect(Sermon.makeSummaryPreview(from: "## Brief Summary Hope ## Key Points") == "Brief Summary Hope Key Points")
    }
}
