import XCTest
@testable import OpenHealthMacCore

final class SafeAgentMarkdownTests: XCTestCase {
    func testHeadingsBoldAndLiteralUnsupportedSyntax() {
        let document = SafeAgentMarkdownParser.parse("# 一级\n\n## 二级\n\n### 三级\n\n正文 **加粗** 与 **未闭合\n\n#### 保留\n[x](https://example.test) ![img](https://example.test/i) <a href='x'>HTML</a> https://example.test")
        XCTAssertEqual(document.blocks[0], .heading(level: 1, runs: [.plain("一级")]))
        XCTAssertEqual(document.blocks[1], .heading(level: 2, runs: [.plain("二级")]))
        XCTAssertEqual(document.blocks[2], .heading(level: 3, runs: [.plain("三级")]))
        XCTAssertEqual(document.blocks[3], .paragraph([.plain("正文 "), .bold("加粗"), .plain(" 与 "), .plain("**未闭合\n")]))
        guard case .paragraph(let runs) = document.blocks[4] else { return XCTFail("Unsupported syntax must remain text") }
        XCTAssertEqual(runs.map(\.text).joined(), "#### 保留\n[x](https://example.test) ![img](https://example.test/i) <a href='x'>HTML</a> https://example.test")
        XCTAssertFalse(document.hasFallbackBlocks)
    }

    func testListsPreserveActualNumbersAndBold() {
        let document = SafeAgentMarkdownParser.parse("- 第一项\n* **第二项**\n+ 第三项\n\n3. 开始\n8. 继续")
        let expected: [SafeMarkdownBlock] = [
            .bulletList([[.plain("第一项")], [.bold("第二项")], [.plain("第三项")]]),
            .orderedList([(number: 3, runs: [.plain("开始")]), (number: 8, runs: [.plain("继续")])])
        ]
        XCTAssertEqual(document.blocks, expected)
    }

    func testEscapedPipeAndAlignedSeparator() {
        let document = SafeAgentMarkdownParser.parse("| 指标 | 本周 |\n| :--- | ---: |\n| **a\\|b** | 0 |")
        XCTAssertEqual(document.blocks, [.table(SafeMarkdownTable(columnCount: 2,
            headers: [[.plain("指标")], [.plain("本周")]], rows: [[[.bold("a|b")], [.plain("0")]]]))])
    }

    func testMalformedTablePreservesEveryCharacterIncludingCRLF() {
        for text in ["| a | b |\r\n| --- | --- |\r\n| 一列 |\r\n",
                     "a | b\n1 | 2\n", "| a | b |\n| -- | --- |\n| 1 | 2 |\n"] {
            XCTAssertEqual(SafeAgentMarkdownParser.parse(text).blocks, [.literalBlock(text: text, reason: .malformedTable)])
        }
    }

    func testT1MalformedContinuationDowngradesWholeCRLFTableWithoutChangingBytes() {
        let source = "| a | b |\r\n| --- | --- |\r\n**一列**\r\n| 3 | 4 |"
        let document = SafeAgentMarkdownParser.parse(source)
        XCTAssertEqual(document.blocks, [.literalBlock(text: source, reason: .malformedTable)])
        guard case .literalBlock(let raw, .malformedTable) = document.blocks.first else {
            return XCTFail("The entire continuous table block must fall back together")
        }
        XCTAssertEqual(Array(raw.utf8), Array(source.utf8))
    }

    func testT2TableLeavesTrailingParagraphForNormalBoldRendering() {
        let source = "| a | b |\n| --- | --- |\n| 1 | 2 |\n正常 **领读**"
        XCTAssertEqual(SafeAgentMarkdownParser.parse(source).blocks,
                       [twoColumnTable, .paragraph([.plain("正常 "), .bold("领读")])])
    }

    func testT3TableLeavesMultilineCRLFFootnoteForNormalRendering() {
        let source = "| a | b |\r\n| --- | --- |\r\n| 1 | 2 |\r\n脚注第一行\r\n脚注 **第二行**"
        XCTAssertEqual(SafeAgentMarkdownParser.parse(source).blocks,
                       [twoColumnTable, .paragraph([.plain("脚注第一行\r\n脚注 "), .bold("第二行")])])
    }

    func testT4MalformedSeparatorDoesNotSwallowTrailingParagraph() {
        let raw = "| a | b |\n| --- |\n| 1 | 2 |\n"
        XCTAssertEqual(SafeAgentMarkdownParser.parse(raw + "正常 **领读**").blocks,
                       [.literalBlock(text: raw, reason: .malformedTable), .paragraph([.plain("正常 "), .bold("领读")])])
    }

    func testT5PipeHeaderWithoutSeparatorDoesNotSwallowTrailingParagraph() {
        XCTAssertEqual(SafeAgentMarkdownParser.parse("a | b\n正常 **领读**").blocks,
                       [.literalBlock(text: "a | b\n", reason: .malformedTable), .paragraph([.plain("正常 "), .bold("领读")])])
    }

    func testT6TableAndBufferedParagraphRemainWholeAtBlockBudget() {
        let prefix = String(repeating: "# 标题\n\n", count: 239)
        let tail = "| a | b |\n| --- | --- |\n| 1 | 2 |\n尾随段落"
        let document = SafeAgentMarkdownParser.parse(prefix + tail)
        XCTAssertEqual(document.blocks.count, 240)
        XCTAssertEqual(document.blocks.last, .literalBlock(text: tail, reason: .budgetExceeded))
    }

    private var twoColumnTable: SafeMarkdownBlock {
        .table(SafeMarkdownTable(columnCount: 2, headers: [[.plain("a")], [.plain("b")]],
                                 rows: [[[.plain("1")], [.plain("2")]]]))
    }

    func testI1ClosedLinksAndImagesStayLiteral() {
        let source = "[**链接**](https://example.test) ![**图**](https://example.test/(**c**))"
        XCTAssertEqual(SafeAgentMarkdownParser.inline(source), [.plain(source)])
    }

    func testI2ClosedQuotedTagStaysLiteral() {
        let source = "<b title=\">**原样**\">正文</b>"
        XCTAssertEqual(SafeAgentMarkdownParser.inline(source), [.plain(source)])
    }

    func testI3UnclosedBracketDoesNotDisableBold() {
        XCTAssertEqual(SafeAgentMarkdownParser.inline("[未完 **仍应加粗**"), [.plain("[未完 "), .bold("仍应加粗")])
    }

    func testI4UnclosedOuterBracketDoesNotHideInnerLinkOrFollowingBold() {
        XCTAssertEqual(SafeAgentMarkdownParser.inline("[未完 [**链接**](https://example.test) **仍应加粗**"),
                       [.plain("[未完 [**链接**](https://example.test) "), .bold("仍应加粗")])
    }

    func testI5UnclosedDestinationDoesNotDisableFollowingBold() {
        XCTAssertEqual(SafeAgentMarkdownParser.inline("[链接](https://example.test **仍应加粗**"),
                       [.plain("[链接](https://example.test "), .bold("仍应加粗")])
    }

    func testI6OrdinarySquareBracketsAllowBold() {
        XCTAssertEqual(SafeAgentMarkdownParser.inline("[本周有效 **7/7** 天]"),
                       [.plain("[本周有效 "), .bold("7/7"), .plain(" 天]")])
    }

    func testI7LessThanComparisonAllowsFollowingBold() {
        XCTAssertEqual(SafeAgentMarkdownParser.inline("小于 < 3，**仍应加粗**"),
                       [.plain("小于 < 3，"), .bold("仍应加粗")])
        for prefix in ["<60 > ", "<= 60 ", "x<y，z>w "] {
            XCTAssertEqual(SafeAgentMarkdownParser.inline(prefix + "**仍应加粗**"),
                           [.plain(prefix), .bold("仍应加粗")])
        }
    }

    func testI8TwoNumericComparisonsAllowFollowingBold() {
        XCTAssertEqual(SafeAgentMarkdownParser.inline("静息心率 < 60 且恢复 > 80，**状态稳定**"),
                       [.plain("静息心率 < 60 且恢复 > 80，"), .bold("状态稳定")])
    }

    func testI9UnclosedQuotedTagAllowsFollowingBold() {
        XCTAssertEqual(SafeAgentMarkdownParser.inline("<b title=\"未闭合引号与标签 **仍应加粗**"),
                       [.plain("<b title=\"未闭合引号与标签 "), .bold("仍应加粗")])
    }

    func testI10AdversarialUnclosedSyntaxRemainsLinearAndKeepsFinalBold() {
        for (label, prefix) in [("brackets", String(repeating: "[", count: 50_000)),
                                ("destinations", String(repeating: "[x](", count: 25_000)),
                                ("quoted tags", String(repeating: "<a title=\"", count: 25_000))] {
            let source = prefix + "**加粗**"
            let start = ContinuousClock.now
            let runs = SafeAgentMarkdownParser.inline(source)
            let elapsed = ContinuousClock.now - start
            XCTAssertEqual(runs.count, 2, label)
            XCTAssertTrue(runs.first == .plain(prefix), label)
            XCTAssertEqual(runs.last, .bold("加粗"), label)
            XCTAssertLessThan(elapsed, .milliseconds(200), label)
            print("I10 \(label): \(elapsed)")
        }
    }

    func testInlineMatchingIsLineBoundedIncludingCRLF() {
        for newline in ["\n", "\r\n", "\r"] {
            XCTAssertEqual(SafeAgentMarkdownParser.inline("[**前行**" + newline + "](dest) **后行**"),
                           [.plain("["), .bold("前行"), .plain(newline + "](dest) "), .bold("后行")])
            XCTAssertEqual(SafeAgentMarkdownParser.inline("<b title=\"未闭合" + newline + "**后行**>"),
                           [.plain("<b title=\"未闭合" + newline), .bold("后行"), .plain(">")])
        }
    }

    func testR4UnclosedTagCannotBorrowNextTagsEnd() {
        XCTAssertEqual(SafeAgentMarkdownParser.inline("<b title=unfinished **应加粗** <i>旁注</i>"),
                       [.plain("<b title=unfinished "), .bold("应加粗"), .plain(" <i>旁注</i>")])
    }

    func testR4LessThanInsideQuotedTagRemainsLiteral() {
        for source in ["<a title=\"<inside> **原样**\">正文</a>", "<a title='<inside> **原样**'>正文</a>"] {
            XCTAssertEqual(SafeAgentMarkdownParser.inline(source), [.plain(source)])
        }
    }

    func testR4ImageTitleParenthesisRemainsLiteral() {
        let source = "![**图片**](https://example.test \"说明 ( **原样**\")"
        XCTAssertEqual(SafeAgentMarkdownParser.inline(source), [.plain(source)])
    }

    func testR4SingleAndDoubleQuotedLinkTitlesDoNotChangeParenthesisPairing() {
        for source in ["[**链接**](https://example.test '说明 ( **原样**')",
                       "[**链接**](https://example.test \"含 ) 与 ( 的 **原样**\"  )",
                       "[**链接**](https://example.test/It's)",
                       "[**链接**](https://example.test \"It's fine ( **原样**\")",
                       "[**链接**](https://example.test \"含 \\\"引用\\\" ( **原样**\"\t )"] {
            XCTAssertEqual(SafeAgentMarkdownParser.inline(source), [.plain(source)])
        }
    }

    func testR4UnclosedTitleKeepsFollowingBoldAndClosedInnerLink() {
        let prefix = "[a](https://example.test \"未闭合 "
        let suffix = " [b](https://example.test \"ok\")"
        XCTAssertEqual(SafeAgentMarkdownParser.inline(prefix + "**应加粗**" + suffix),
                       [.plain(prefix), .bold("应加粗"), .plain(suffix)])
    }

    func testR4UnclosedParenthesisAndQuoteStressKeepsFinalBold() {
        let prefix = String(repeating: "( \"", count: 25_000)
        let start = ContinuousClock.now
        let runs = SafeAgentMarkdownParser.inline(prefix + "**加粗**")
        let elapsed = ContinuousClock.now - start
        XCTAssertEqual(runs.count, 2)
        XCTAssertTrue(runs.first == .plain(prefix))
        XCTAssertEqual(runs.last, .bold("加粗"))
        XCTAssertLessThan(elapsed, .milliseconds(200))
        print("R4 unclosed quoted titles: \(elapsed)")
    }

    func testR5LinksInsideQuotedProseStayLiteral() {
        for source in ["(备注 \"[**链接**](https://example.test)\")", "(备注 '![**图**](https://example.test)')"] {
            XCTAssertEqual(SafeAgentMarkdownParser.inline(source), [.plain(source)])
        }
    }

    func testR5UnclosedTitleCannotBorrowClosingParenthesis() {
        for quote in ["\"", "'"] {
            let prefix = "[a](https://example.test " + quote + "未闭合 "
            XCTAssertEqual(SafeAgentMarkdownParser.inline(prefix + "**应加粗**)"),
                           [.plain(prefix), .bold("应加粗"), .plain(")")])
        }
    }

    func testR5ImageTitleBracketsDoNotPolluteOuterLink() {
        let source = "[**外层** ![**图**](img \"说明 [\")](dest)"
        XCTAssertEqual(SafeAgentMarkdownParser.inline(source), [.plain(source)])
    }

    func testR5AngleDestinationStaysLiteralOnlyWhenClosed() {
        let source = "[**链接**](<https://example.test/a (b) **c**> \"标题\")"
        XCTAssertEqual(SafeAgentMarkdownParser.inline(source), [.plain(source)])
        XCTAssertEqual(SafeAgentMarkdownParser.inline("[a](<未闭合 **应加粗**)"),
                       [.plain("[a](<未闭合 "), .bold("应加粗"), .plain(")")])
    }

    func testR5EmptyDestinationAndMalformedTitleSuffix() {
        let source = "[**空目标**]()"
        XCTAssertEqual(SafeAgentMarkdownParser.inline(source), [.plain(source)])
        XCTAssertEqual(SafeAgentMarkdownParser.inline("! **加粗**"), [.plain("! "), .bold("加粗")])
        XCTAssertEqual(SafeAgentMarkdownParser.inline("[a](https://example.test \"标题\"多余 **应加粗**)"),
                       [.plain("[a](https://example.test \"标题\"多余 "), .bold("应加粗"), .plain(")")])
    }

    func testR5NestedImageOpenersDoNotCauseQuadraticLinkInvalidation() {
        let prefix = String(repeating: "![", count: 25_000) + String(repeating: "[x](u)", count: 25_000)
        let start = ContinuousClock.now
        let runs = SafeAgentMarkdownParser.inline(prefix + "**加粗**")
        let elapsed = ContinuousClock.now - start
        XCTAssertEqual(runs.count, 2)
        XCTAssertTrue(runs.first == .plain(prefix))
        XCTAssertEqual(runs.last, .bold("加粗"))
        XCTAssertLessThan(elapsed, .milliseconds(200))
        print("R5 image/link stack stress: \(elapsed)")
    }

    func testTableContinuationStopsAtBlankOrExplicitBlockStart() {
        let prefix = "| a | b |\n| --- | --- |\n| 1 | 2 |\n"
        for suffix in ["\n正文 **粗体**", "# 标题", "- 列表", "1. 列表", "```\n原文\n```"] {
            let document = SafeAgentMarkdownParser.parse(prefix + suffix)
            guard case .table = document.blocks.first else { return XCTFail("An explicit boundary must finish the valid table") }
            XCTAssertEqual(document.blocks.count, 2)
        }
    }

    func testProtectedInlineSyntaxPreservesInternalBoldMarkersAsPlainBytes() {
        let values = ["[**链接**](https://example.test)", "![**图**](https://example.test/image)",
                      "<b title=\"**原样**\">正文</b>", "https://example.test/**原样**"]
        for source in values + [values.joined(separator: " ")] {
            let runs = SafeAgentMarkdownParser.inline(source)
            XCTAssertEqual(runs, [.plain(source)])
            XCTAssertEqual(Array(runs.map(\.text).joined().utf8), Array(source.utf8))
        }
        XCTAssertEqual(SafeAgentMarkdownParser.inline(values[0] + " **外部粗体**"),
                       [.plain(values[0] + " "), .bold("外部粗体")])
        XCTAssertEqual(SafeAgentMarkdownParser.inline("**起 " + values[0] + " 终**"),
                       [.bold("起 "), .plain(values[0]), .bold(" 终")])
    }

    func testProtectedInlineNestingAndQuotesRemainLiteral() {
        for source in ["![a [**b**]](https://example.test/(**c**))", "<b title=\">**原样**\">",
                       "<!-- **原样** -->", "<!DOCTYPE html '**原样**'>", "<?instruction **原样**?>",
                       "<![CDATA[**原样**]]>", "<https://example.test/**原样**>", "</name-2 **原样**>",
                       "[**a\\]b**](https://example.test)"] {
            XCTAssertTrue(SafeAgentMarkdownParser.inline(source) == [.plain(source)])
        }
    }

    func testTableBudgetsFallbackWholeBlockWithoutTruncation() {
        for (columns, rows) in [(9, 1), (2, 61), (8, 38)] {
            let text = table(columns: columns, rows: rows)
            let parsed = SafeAgentMarkdownParser.parse(text)
            XCTAssertEqual(parsed.blocks, [.literalBlock(text: text, reason: .oversizedTable)])
            XCTAssertTrue(parsed.hasFallbackBlocks)
        }
    }

    func testTableAtColumnRowAndCellBoundaryStillFormats() {
        for (columns, rows) in [(8, 1), (1, 60), (5, 59)] {
            let parsed = SafeAgentMarkdownParser.parse(table(columns: columns, rows: rows))
            guard case .table(let table) = parsed.blocks.first else { return XCTFail("At-budget table must format") }
            XCTAssertEqual(table.columnCount, columns)
            XCTAssertEqual(table.rows.count, rows)
        }
    }

    func testBlockBudgetPreservesEntireRemainingSource() {
        let prefix = String(repeating: "# 标题\r\n\r\n", count: 239)
        let suffix = "# 第 240 段\r\n\r\n# 第 241 段\r\n末尾![x](file:///private)  \r\n"
        let document = SafeAgentMarkdownParser.parse(prefix + suffix)
        XCTAssertEqual(document.blocks.count, 240)
        XCTAssertEqual(document.blocks.last, .literalBlock(text: suffix, reason: .budgetExceeded))
        XCTAssertTrue(document.hasFallbackBlocks)
        XCTAssertEqual(SafeAgentMarkdownParser.parse(String(repeating: "# 一\n", count: 240)).blocks.count, 240)
        XCTAssertFalse(SafeAgentMarkdownParser.parse(String(repeating: "# 一\n\n", count: 240)).hasFallbackBlocks)
    }

    func testFencesRemainVerbatimIncludingUnclosedFence() {
        for text in ["```swift\n**literal**\n| a | b |\n```\n", "~~~\n<x>\r\nno close",
                     "````markdown\n```\n# still code\n```language\n````\n"] {
            let document = SafeAgentMarkdownParser.parse(text)
            XCTAssertEqual(document.blocks, [.literalBlock(text: text, reason: .verbatim)])
            XCTAssertFalse(document.hasFallbackBlocks)
        }
    }

    func testEmptyAndLongUnmatchedBoldAreSafe() {
        XCTAssertTrue(SafeAgentMarkdownParser.parse(" \r\n\n").isEmpty)
        let input = "**" + String(repeating: "外链https://example.test/ ", count: 20_000)
        XCTAssertEqual(SafeAgentMarkdownParser.inline(input), [.plain(input)])
    }

    private func table(columns: Int, rows: Int) -> String {
        let header = "|" + Array(repeating: " 值 ", count: columns).joined(separator: "|") + "|\n"
        let separator = "|" + Array(repeating: " --- ", count: columns).joined(separator: "|") + "|\n"
        return header + separator + String(repeating: header, count: rows)
    }
}

final class WeeklyReviewModelTests: XCTestCase {
    @MainActor func testLiveSQLCipherWeeklyTrendsDecodePresentationPrivacyAndOptionalHRV() async throws {
        let backend = try InsightsBackendFixture(weeklyReview: true)
        try await backend.connect()
        let member = try XCTUnwrap(backend.weeklyWithHRV)
        let withoutHRV = try XCTUnwrap(backend.weeklyWithoutHRV)
        let reader = try XCTUnwrap(backend.reader)
        let admin = try XCTUnwrap(backend.admin)
        let wire = try await reader.weeklyReviewTrends(memberID: member, weekID: "2026-W49")
        let card = try WeeklyTrendCardPresentation(response: wire)
        XCTAssertEqual(wire.memberId, member)
        XCTAssertEqual(wire.timezone, "UTC")
        XCTAssertEqual(wire.asOfDate, "2026-12-04")
        XCTAssertTrue(wire.period.isPartial)
        XCTAssertEqual(wire.period.elapsedDays, 5)
        XCTAssertTrue(card.isPartialReportWeek)
        XCTAssertEqual(card.reportWeekElapsedDays, 5)
        XCTAssertEqual(card.tiles.count, 5)
        XCTAssertEqual(card.tiles.last?.metricType, "night_hrv_ms")
        XCTAssertEqual(card.tiles.last?.reportWeekPoint.value, 42)
        let steps = try XCTUnwrap(card.tiles.first)
        XCTAssertEqual(steps.reportWeekPoint.observedDays, 5)
        XCTAssertEqual(steps.reportWeekPoint.elapsedDays, 5)
        XCTAssertEqual(steps.pointByWeekId["2026-W43"]?.state, .missing)
        XCTAssertNil(steps.pointByWeekId["2026-W43"]?.value)
        XCTAssertEqual(steps.pointByWeekId["2026-W43"]?.observedDays, 0)
        XCTAssertEqual(steps.pointByWeekId["2026-W44"]?.state, .naturalZero)
        XCTAssertEqual(steps.pointByWeekId["2026-W44"]?.value, 0)
        XCTAssertEqual(steps.pointByWeekId["2026-W44"]?.observedDays, 7)
        XCTAssertEqual(steps.baseline.status, .ready)
        XCTAssertEqual(steps.baseline.observedDays, 28)
        XCTAssertNotNil(steps.baseline.value)
        XCTAssertFalse(card.hideScoresMode)

        let fourWire = try await reader.weeklyReviewTrends(memberID: withoutHRV, weekID: "2026-W49")
        let fourCard = try WeeklyTrendCardPresentation(response: fourWire)
        XCTAssertEqual(fourCard.tiles.map(\.metricType), ["steps", "exercise_minutes", "sleep_duration_h", "resting_heart_rate_bpm"])
        XCTAssertEqual(fourWire.metrics.count, 4)

        _ = try await admin.send(MemberPreferences.self,
            .savePreferences(memberId: member, preferences: MemberPreferences(hideScoresMode: true)))
        let hiddenWire = try await reader.weeklyReviewTrends(memberID: member, weekID: "2026-W49")
        let hiddenCard = try WeeklyTrendCardPresentation(response: hiddenWire)
        XCTAssertTrue(hiddenWire.hideScoresMode)
        XCTAssertTrue(hiddenCard.hideScoresMode)
        XCTAssertTrue(hiddenWire.metrics.allSatisfy { $0.baseline4W.status == .hidden && $0.baseline4W.value == nil })
        XCTAssertTrue(hiddenCard.tiles.allSatisfy { $0.baseline.status == .hidden && $0.baseline.value == nil })
        XCTAssertEqual(hiddenWire.metrics.map(\.points), wire.metrics.map(\.points))
        XCTAssertEqual(hiddenCard.tiles.map(\.points), card.tiles.map(\.points))
        XCTAssertEqual(hiddenCard.tiles.map { $0.baseline.observedDays }, card.tiles.map { $0.baseline.observedDays })
    }

    func testStrictAnchorUsesISOWeekNotRecordDate() throws {
        let anchor = try XCTUnwrap(WeeklyReviewAnchor.parse(from: WeeklyFixtures.record(week: "2026-W49")))
        XCTAssertEqual(anchor.startDate, "2026-11-30")
        XCTAssertEqual(anchor.endDate, "2026-12-06")
        XCTAssertEqual(anchor.isoYear, 2026)
        XCTAssertEqual(anchor.isoWeek, 49)
        let crossYear = try XCTUnwrap(WeeklyReviewAnchor.parse(weekId: "2020-W53"))
        XCTAssertEqual(crossYear.endDate, "2021-01-03")
        XCTAssertEqual(WeeklyReviewAnchor.parse(weekId: "2026-W01")?.startDate, "2025-12-29")
    }

    func testInvalidAnchorAndNonWeeklyRecordsNeverMatch() {
        for key in ["weekly_review_2026_W00", "weekly_review_2026_W54", "weekly_review_2025_W53",
                    "weekly_review_2026_W9", "xweekly_review_2026_W49", "weekly_review_2026_W49_suffix",
                    "weekly_review_２０２６_W49", "weekly_review_0001_W01", "weekly_review_2026_W49\n"] {
            XCTAssertNil(WeeklyReviewAnchor.parse(from: WeeklyFixtures.record(key: key)), key)
        }
        XCTAssertNil(WeeklyReviewAnchor.parse(from: WeeklyFixtures.record(type: .dailyBrief)))
        XCTAssertNil(WeeklyReviewAnchor.parse(from: WeeklyFixtures.record(key: "morning_outlook_2026-12-07")))
    }

    func testFrozenWireDecodingMissingZeroAndLineSegments() throws {
        let wire = try WeeklyFixtures.response()
        XCTAssertEqual(wire.metrics[0].baseline4W.observedDays, 28)
        XCTAssertTrue(wire.metrics[0].baseline4W.includesPreviousWeek)
        let card = try WeeklyTrendCardPresentation(response: wire)
        let tile = try XCTUnwrap(card.tiles.first)
        XCTAssertEqual(tile.points.count, 12)
        XCTAssertNil(tile.points[2].value)
        XCTAssertEqual(tile.points[3].value, 0)
        XCTAssertEqual(tile.points[3].state, .naturalZero)
        XCTAssertEqual(tile.points[0].lineSegment, tile.points[1].lineSegment)
        XCTAssertGreaterThan(tile.points[3].lineSegment, tile.points[1].lineSegment)
        XCTAssertEqual(tile.points[3].lineSegment, tile.points[4].lineSegment)
        XCTAssertEqual(tile.xAxisWeekIds, ["2026-W38", "2026-W42", "2026-W46", "2026-W49"])
        XCTAssertEqual(tile.validWeekCount, 11)
        XCTAssertEqual(tile.yDomain.lowerBound, 0)
        XCTAssertTrue(tile.accessibilitySummary.contains("1 周实测为零，1 周缺测"))
    }

    func testIndependentDomainsIncludeBaselineAndNaturalZero() throws {
        let card = try WeeklyTrendCardPresentation(response: WeeklyFixtures.response())
        let sleep = try XCTUnwrap(card.tiles.first { $0.metricType == "sleep_duration_h" })
        let rhr = try XCTUnwrap(card.tiles.first { $0.metricType == "resting_heart_rate_bpm" })
        XCTAssertGreaterThan(sleep.yDomain.lowerBound, 0)
        XCTAssertGreaterThanOrEqual(sleep.yDomain.upperBound - sleep.yDomain.lowerBound, 1.5)
        XCTAssertGreaterThan(rhr.yDomain.lowerBound, 0)
        XCTAssertGreaterThanOrEqual(rhr.yDomain.upperBound - rhr.yDomain.lowerBound, 8)
        XCTAssertEqual(WeeklyTrendCardPresentation.domain(metric: "sleep_duration_h", points: card.tiles[0].points, baseline: nil).lowerBound, 0)
        XCTAssertEqual(WeeklyTrendCardPresentation.domain(metric: "steps", points: [], baseline: nil), 0...1)
    }

    func testHideScoresAndHiddenBaselineNeverRecomputedOrIncludedInDomain() throws {
        for hide in [true, false] {
            let card = try WeeklyTrendCardPresentation(response: WeeklyFixtures.response(hidden: hide, baselineStatus: "hidden", baselineValue: 999_999))
            XCTAssertEqual(card.hideScoresMode, hide)
            XCTAssertTrue(card.tiles.allSatisfy { $0.baseline.status == .hidden && $0.baseline.value == nil })
            XCTAssertTrue(card.tiles.allSatisfy { $0.yDomain.upperBound < 999_999 })
            XCTAssertFalse(card.tiles[0].accessibilitySummary.contains("999"))
            XCTAssertTrue(card.tiles[0].accessibilitySummary.contains("隐藏分数模式"))
            XCTAssertEqual(card.tiles[0].points[3].value, 0)
        }
    }

    func testInsufficientBaselinePartialWeekOptionalHRVAndAllMissing() throws {
        let partial = try WeeklyTrendCardPresentation(response: WeeklyFixtures.response(partial: true, baselineStatus: "insufficient_data", hrv: true))
        XCTAssertTrue(partial.isPartialReportWeek)
        XCTAssertEqual(partial.reportWeekElapsedDays, 4)
        XCTAssertEqual(partial.tiles.count, 5)
        XCTAssertEqual(partial.tiles.last?.displayLabel, "夜间 HRV")
        XCTAssertEqual(partial.tiles.last?.denominatorUnit, .nights)
        XCTAssertEqual(partial.tiles[0].reportWeekPoint.shortWeekLabel, "W49*")
        XCTAssertTrue(partial.tiles[0].accessibilitySummary.contains("截至 2026-12-03 已过 4 天"))
        XCTAssertNil(partial.tiles[0].baseline.value)
        let missing = try WeeklyTrendCardPresentation(response: WeeklyFixtures.response(allMissing: true))
        XCTAssertTrue(missing.allMetricsMissing)
        XCTAssertTrue(missing.tiles.allSatisfy { $0.validWeekCount == 0 })
    }

    func testMissingElapsedDaysIsDecodeFailureAndDuplicateWeeksFailLocally() throws {
        var object = try WeeklyFixtures.object()
        var metrics = object["metrics"] as! [[String: Any]]
        var points = metrics[0]["points"] as! [[String: Any]]
        points[0]["elapsed_days"] = nil; metrics[0]["points"] = points; object["metrics"] = metrics
        XCTAssertThrowsError(try WireJSON.decode(WeeklyReviewTrendsResponse.self, from: JSONSerialization.data(withJSONObject: object)))
        object = try WeeklyFixtures.object()
        var weeks = object["weeks"] as! [[String: Any]]; weeks[1] = weeks[0]; object["weeks"] = weeks
        let wire = try WireJSON.decode(WeeklyReviewTrendsResponse.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try WeeklyTrendCardPresentation(response: wire))
    }

    func testEndpointUsesOnlyDesktopMemberAndWeekAndMapsHTTPFailures() async throws {
        let request = try DesktopClient(config: WeeklyFixtures.config(), transport: FixtureTransport())
            .request(for: .weeklyReviewTrends, query: DesktopQuery(from: "ignored", memberId: WeeklyFixtures.owner, weekId: "2026-W49"))
        XCTAssertEqual(request.url?.path, "/local/v2/weekly-review-trends")
        XCTAssertEqual(Set(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!.map(\.name)), ["member_id", "week_id"])
        for (code, body, expected) in [(404, "{}", DesktopError.notFound), (429, #"{"error":"busy"}"#, .busy),
                                       (429, #"{"error":"rate_limited"}"#, .rateLimited),
                                       (503, #"{"error":"local_storage_unavailable"}"#, .localStorageUnavailable)] {
            let client = try DesktopClient(config: WeeklyFixtures.config(), transport: FixtureTransport(
                responses: ["/local/v2/weekly-review-trends": body], statusCode: code))
            do { _ = try await client.weeklyReviewTrends(memberID: WeeklyFixtures.owner, weekID: "2026-W49"); XCTFail("Expected local failure") }
            catch { XCTAssertEqual(error as? DesktopError, expected) }
        }
    }
}

@MainActor final class WeeklyReviewWorkspaceTests: XCTestCase {
    func testArchiveSameIDRevivesTrendAfterSupersedingDelayedRecordsRefresh() async throws {
        let transport = WeeklyTransport()
        let model = try await makeModel(transport)
        try await loaded(model, week: "2026-W49")
        let selectedID = try XCTUnwrap(model.selectedRecordId)
        let snapshot = model.records
        await transport.delayNextRecords()
        model.requestRefresh()
        let refresh = Task { await model.refresh() }
        try await wait { await transport.recordsDelayed }
        XCTAssertEqual(model.selectedWeeklyTrendState, .idle)
        await model.viewAgentScheduleArchive(recordID: selectedID, slot: .weeklyReview, localDate: "2026-12-07")
        try await loaded(model, week: "2026-W49")
        await transport.releaseRecords()
        await refresh.value
        XCTAssertEqual(model.selectedRecordId, selectedID)
        XCTAssertEqual(model.records, snapshot)
        let count = await transport.trendCount
        XCTAssertEqual(count, 2)
    }

    func testArchiveMissRevivesPreservedTrendAfterSupersedingDelayedRecordsRefresh() async throws {
        let transport = WeeklyTransport()
        let model = try await makeModel(transport)
        try await loaded(model, week: "2026-W49")
        let selectedID = model.selectedRecordId
        let snapshot = model.records
        await transport.setArchiveRecords([])
        await transport.delayNextRecords()
        model.requestRefresh()
        let refresh = Task { await model.refresh() }
        try await wait { await transport.recordsDelayed }
        XCTAssertEqual(model.selectedWeeklyTrendState, .idle)
        await model.viewAgentScheduleArchive(recordID: "missing-archive", slot: .weeklyReview, localDate: "2026-12-07")
        try await loaded(model, week: "2026-W49")
        await transport.releaseRecords()
        await refresh.value
        XCTAssertEqual(model.selectedRecordId, selectedID)
        XCTAssertEqual(model.records, snapshot)
        XCTAssertTrue(model.agentScheduleRecordNotice?.contains("未找到") == true)
        let count = await transport.trendCount
        XCTAssertEqual(count, 2)
    }

    func testNonWeeklySelectionMakesZeroRequestsAndSynchronizesMarkdown() async throws {
        let transport = WeeklyTransport()
        await transport.setRecords([WeeklyFixtures.record(key: "evening_review_2026-12-07", text: "# 内容 **安全**")])
        let model = try await makeModel(transport)
        XCTAssertNil(model.selectedWeeklyReviewAnchor)
        XCTAssertEqual(model.selectedWeeklyTrendState, .idle)
        XCTAssertEqual(model.selectedRecordMarkdownDocument.blocks, [.heading(level: 1, runs: [.plain("内容 "), .bold("安全")])])
        let count = await transport.trendCount
        XCTAssertEqual(count, 0)
    }

    func testSameLengthSameDateRecordReplacementInvalidatesMarkdownCache() async throws {
        let transport = WeeklyTransport()
        await transport.setRecords([WeeklyFixtures.record(key: "ordinary", text: "# 甲甲")])
        let model = try await makeModel(transport)
        await transport.setRecords([WeeklyFixtures.record(key: "ordinary", text: "# 乙乙")])
        model.requestRefresh(scope: .page(.records)); await model.refresh()
        XCTAssertEqual(model.selectedRecordMarkdownDocument.blocks, [.heading(level: 1, runs: [.plain("乙乙")])])
        XCTAssertFalse(model.selectedRecordMarkdownDocument.blocks.contains(.heading(level: 1, runs: [.plain("甲甲")])))
    }

    func testLRUHitsTouchesAndEvictsAtSixEntries() async throws {
        let transport = WeeklyTransport()
        await transport.setRecords((43...49).reversed().map { WeeklyFixtures.record(week: "2026-W\($0)") })
        let model = try await makeModel(transport)
        try await wait { if case .loaded = model.selectedWeeklyTrendState { true } else { false } }
        for week in (44...48).reversed() {
            model.selectedRecordId = WeeklyFixtures.id("2026-W\(week)")
            try await loaded(model, week: "2026-W\(week)")
        }
        var count = await transport.trendCount
        XCTAssertEqual(count, 6)
        model.selectedRecordId = WeeklyFixtures.id("2026-W49")
        try await loaded(model, week: "2026-W49") // refresh its recency
        model.selectedRecordId = WeeklyFixtures.id("2026-W43")
        try await loaded(model, week: "2026-W43")
        count = await transport.trendCount
        XCTAssertEqual(count, 7)
        model.selectedRecordId = WeeklyFixtures.id("2026-W49")
        try await loaded(model, week: "2026-W49")
        count = await transport.trendCount
        XCTAssertEqual(count, 7)
        model.selectedRecordId = WeeklyFixtures.id("2026-W48") // least recent was evicted
        try await loaded(model, week: "2026-W48")
        count = await transport.trendCount
        XCTAssertEqual(count, 8)
    }

    func test404AndFailureRemainLocalAndRetryDoesNotOwnRecordList() async throws {
        let transport = WeeklyTransport()
        await transport.setCode(404)
        let model = try await makeModel(transport)
        try await wait { model.selectedWeeklyTrendState == .unavailable }
        let records = model.records
        XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
        await transport.setCode(503)
        model.retryWeeklyReviewTrends()
        try await wait { if case .failed = model.selectedWeeklyTrendState { true } else { false } }
        XCTAssertEqual(model.records, records)
        XCTAssertNil(model.error)
        await transport.setCode(200)
        model.retryWeeklyReviewTrends()
        try await loaded(model, week: "2026-W49")
        XCTAssertEqual(model.records, records)
        let count = await transport.recordCount
        XCTAssertEqual(count, 1)
    }

    func testExplicitRefreshClearsCacheButScheduleOnlyRefreshDoesNot() async throws {
        let transport = WeeklyTransport()
        let model = try await makeModel(transport)
        try await loaded(model, week: "2026-W49")
        model.requestRefresh(scope: .agentSchedule); await model.refresh()
        var count = await transport.trendCount
        XCTAssertEqual(count, 1)
        model.requestRefresh(scope: .section); await model.refresh()
        try await loaded(model, week: "2026-W49")
        count = await transport.trendCount
        XCTAssertEqual(count, 2)
    }

    func testPreferenceChangeCancelsUnhiddenResponseAndRefetchesFromServer() async throws {
        let transport = WeeklyTransport()
        let model = try await makeModel(transport)
        try await loaded(model, week: "2026-W49")
        await transport.delayNextTrend()
        model.retryWeeklyReviewTrends()
        try await wait { await transport.delayed }
        try await model.saveMemberPreferences(MemberPreferences(hideScoresMode: true))
        try await wait { if case .loaded(let card) = model.selectedWeeklyTrendState { card.hideScoresMode } else { false } }
        await transport.release()
        for _ in 0..<20 { await Task.yield() }
        guard case .loaded(let card) = model.selectedWeeklyTrendState else { return XCTFail("Expected hidden response") }
        XCTAssertTrue(card.hideScoresMode)
        XCTAssertTrue(card.tiles.allSatisfy { $0.baseline.value == nil })
    }

    func testLateWeekAndMemberResponsesCannotOverwriteSelectionOrCache() async throws {
        let transport = WeeklyTransport()
        await transport.setRecords([WeeklyFixtures.record(), WeeklyFixtures.record(week: "2026-W48")])
        let model = try await makeModel(transport)
        try await loaded(model, week: "2026-W49")
        await transport.delayNextTrend()
        model.retryWeeklyReviewTrends()
        try await wait { await transport.delayed }
        model.selectedRecordId = WeeklyFixtures.id("2026-W48")
        try await loaded(model, week: "2026-W48")
        let snapshot = model.records
        await transport.release()
        for _ in 0..<20 { await Task.yield() }
        try await loaded(model, week: "2026-W48")
        XCTAssertEqual(model.records, snapshot)
        model.selectMember(WeeklyFixtures.other); await model.refresh()
        try await loaded(model, week: "2026-W49")
        let count = await transport.trendCount
        XCTAssertEqual(count, 4)
        model.selectMember(WeeklyFixtures.owner); await model.refresh()
        try await loaded(model, week: "2026-W49")
        let finalCount = await transport.trendCount
        XCTAssertEqual(finalCount, 5)
    }

    func testLateMemberResponseCannotRepopulateClearedCache() async throws {
        let transport = WeeklyTransport()
        let model = try await makeModel(transport)
        try await loaded(model, week: "2026-W49")
        await transport.delayNextTrend()
        model.retryWeeklyReviewTrends()
        try await wait { await transport.delayed }
        model.selectMember(WeeklyFixtures.other); await model.refresh()
        try await loaded(model, week: "2026-W49")
        let snapshot = model.records
        await transport.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.selectedMemberId, WeeklyFixtures.other)
        XCTAssertEqual(model.records, snapshot)
        model.selectMember(WeeklyFixtures.owner); await model.refresh()
        try await loaded(model, week: "2026-W49")
        let count = await transport.trendCount
        XCTAssertEqual(count, 4, "Late cancelled owner response must not restore the cleared cache")
    }

    func testRuntimeConfigurationEpochInvalidatesSameMemberAndWeek() async throws {
        let transport = WeeklyTransport()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let configURL = temp.appendingPathComponent("desktop-read.json")
        func saveConfig(port: Int) throws {
            let data = try JSONSerialization.data(withJSONObject: ["protocol": "oha-desktop-read-v2",
                "origin": "http://127.0.0.1:\(port)", "token": Fixtures.token, "token_id": "synthetic", "issued_at": "2026-12-07T00:00:00Z"])
            try data.write(to: configURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        }
        try saveConfig(port: 18789)
        let model = WorkspaceModel(setupEnvironment: ["OHA_DESKTOP_CONFIG": configURL.path],
                                   setupHome: temp, transportProvider: { transport })
        model.section = .agentRecords; await model.refresh()
        try await loaded(model, week: "2026-W49")
        await transport.delayNextTrend(); model.retryWeeklyReviewTrends()
        try await wait { await transport.delayed }
        try saveConfig(port: 18790)
        await model.refreshFully()
        try await loaded(model, week: "2026-W49")
        await transport.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
        let count = await transport.trendCount
        XCTAssertEqual(count, 3)
    }

    private func makeModel(_ transport: WeeklyTransport) async throws -> WorkspaceModel {
        let config = try WeeklyFixtures.config()
        let adminConfig = try DesktopAdminConfig(protocolName: "oha-desktop-admin-v1", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let model = WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) },
            adminClientProvider: { DesktopAdminClient(config: adminConfig, transport: transport) })
        model.section = .agentRecords
        await model.refresh()
        XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
        return model
    }
    private func loaded(_ model: WorkspaceModel, week: String) async throws {
        try await wait { if case .loaded(let card) = model.selectedWeeklyTrendState { card.reviewWeekId == week } else { false } }
    }
    private func wait(_ predicate: () async -> Bool) async throws {
        for _ in 0..<1000 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Timed out waiting for isolated trend task")
    }
}

private enum WeeklyFixtures {
    static let owner = "00000000-0000-0000-0000-000000000001"
    static let other = "00000000-0000-0000-0000-000000000002"
    static func id(_ week: String) -> String { "record-\(week)" }
    static func config() throws -> DesktopConfig {
        try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
    }
    static func record(week: String = "2026-W49", key: String? = nil, type: AgentRecordType = .monitoringRecord,
                       text: String = "# 周复盘") -> AgentRecord {
        AgentRecord(recordId: id(week), recordType: type, localDate: "2026-12-07",
            recordKey: key ?? "weekly_review_\(week.replacingOccurrences(of: "-", with: "_"))", title: "周复盘",
            summaryMarkdown: text, payloadJson: [:], modelLabel: "Agent", createdAt: "2026-12-07T00:00:00Z", updatedAt: "2026-12-07T00:00:00Z")
    }
    static func response(hidden: Bool = false, partial: Bool = false, baselineStatus: String = "ready",
                         baselineValue: Double? = nil, hrv: Bool = false, allMissing: Bool = false) throws -> WeeklyReviewTrendsResponse {
        try WireJSON.decode(WeeklyReviewTrendsResponse.self, from: JSONSerialization.data(withJSONObject:
            object(hidden: hidden, partial: partial, baselineStatus: baselineStatus, baselineValue: baselineValue, hrv: hrv, allMissing: allMissing)))
    }
    static func object(week: String = "2026-W49", member: String = owner, hidden: Bool = false, partial: Bool = false,
                       baselineStatus: String = "ready", baselineValue: Double? = nil,
                       hrv: Bool = false, allMissing: Bool = false) throws -> [String: Any] {
        let anchor = WeeklyReviewAnchor.parse(weekId: week)!
        var calendar = Calendar(identifier: .iso8601); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let monday = calendar.date(from: DateComponents(weekday: 2, weekOfYear: anchor.isoWeek, yearForWeekOfYear: anchor.isoYear))!
        let weeks: [[String: Any]] = (0..<12).map { index in
            let date = calendar.date(byAdding: .day, value: (index - 11) * 7, to: monday)!
            let id = String(format: "%04d-W%02d", calendar.component(.yearForWeekOfYear, from: date), calendar.component(.weekOfYear, from: date))
            let a = WeeklyReviewAnchor.parse(weekId: id)!
            return ["week_id": id, "start_date": a.startDate, "end_date": a.endDate,
                    "period_days": 7, "elapsed_days": partial && index == 11 ? 4 : 7,
                    "is_report_week": index == 11, "is_partial": partial && index == 11]
        }
        let types = ["steps", "exercise_minutes", "sleep_duration_h", "resting_heart_rate_bpm"] + (hrv ? ["night_hrv_ms"] : [])
        let metrics: [[String: Any]] = types.map { type in
            let isActivity = type == "steps" || type == "exercise_minutes"
            let value: Double = type == "steps" ? 7420 : type == "exercise_minutes" ? 34 : type == "sleep_duration_h" ? 7.2 : 61.5
            let points: [[String: Any]] = weeks.enumerated().map { index, week in
                var p = week; p["period_days"] = nil
                let missing = allMissing || index == 2
                let zero = !missing && isActivity && index == 3
                p["state"] = missing ? "missing" : zero ? "natural_zero" : "positive"
                p["value"] = missing ? NSNull() : zero ? 0.0 : value
                p["observed_days"] = missing ? 0 : p["elapsed_days"]
                return p
            }
            let status = hidden ? "hidden" : allMissing ? "insufficient_data" : baselineStatus
            let baselineWireValue: Any = status == "ready" || baselineValue != nil ? (baselineValue ?? value) as Any : NSNull()
            return ["metric_type": type, "label": type, "unit": "wire_unit", "aggregation": "daily_mean",
                    "denominator_unit": type == "sleep_duration_h" || type == "night_hrv_ms" ? "nights" : "days",
                    "baseline_4w": ["status": status, "value": baselineWireValue,
                                    "observed_days": status == "insufficient_data" ? 3 : 28,
                                    "window_start": "2026-11-02", "window_end": "2026-11-29", "includes_previous_week": true, "min_observed_days": 7],
                    "points": points]
        }
        var period = weeks[11]; period["is_report_week"] = nil
        return ["member_id": member, "review_week_id": week, "timezone": "Asia/Shanghai",
                "as_of_date": partial ? "2026-12-03" : anchor.endDate, "hide_scores_mode": hidden,
                "period": period, "weeks": weeks, "metrics": metrics, "data_note": WeeklyTrendCardPresentation.defaultDataNote]
    }
}

private actor WeeklyTransport: DesktopTransport {
    private var records = [WeeklyFixtures.record()]
    private var archiveRecords: [AgentRecord]?
    private var delaysRecords = false
    private var recordsContinuation: CheckedContinuation<Void, Never>?
    private var hidden = false
    private var code = 200
    private var delayNext = false
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var trendCount = 0
    private(set) var recordCount = 0
    var delayed: Bool { continuation != nil }
    var recordsDelayed: Bool { recordsContinuation != nil }
    func setRecords(_ records: [AgentRecord]) { self.records = records }
    func setArchiveRecords(_ records: [AgentRecord]) { archiveRecords = records }
    func delayNextRecords() { delaysRecords = true }
    func releaseRecords() { recordsContinuation?.resume(); recordsContinuation = nil }
    func setCode(_ code: Int) { self.code = code }
    func delayNextTrend() { delayNext = true }
    func release() { continuation?.resume(); continuation = nil }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems ?? []
        let member = query.first { $0.name == "member_id" }?.value ?? WeeklyFixtures.owner
        var status = 200
        let data: Data
        switch url.path {
        case "/local/v2/weekly-review-trends":
            trendCount += 1; status = code
            let week = query.first { $0.name == "week_id" }?.value ?? "2026-W49"
            data = try JSONSerialization.data(withJSONObject: WeeklyFixtures.object(week: week, member: member, hidden: hidden))
            if delayNext {
                delayNext = false
                await withCheckedContinuation { continuation = $0 } // deliberately ignores cancellation
            }
        case "/local/v2/members":
            data = try JSONSerialization.data(withJSONObject: ["items": [WeeklyFixtures.owner, WeeklyFixtures.other].enumerated().map { index, id in
                ["member_id": id, "slug": "member\(index)", "display_name": "成员", "role": index == 0 ? "owner" : "member",
                 "is_primary": index == 0, "device_count": 1, "last_ingested_at": "2026-12-07T00:00:00Z", "agent_token_count": 1, "webhook_status": "disabled"] as [String: Any]
            }])
        case "/local/v2/records":
            recordCount += 1
            let isArchive = query.contains { $0.name == "from" }
            let items = isArchive ? archiveRecords ?? records : records
            data = try JSONSerialization.data(withJSONObject: ["items": items.map { record in
                ["record_id": record.id, "record_type": record.recordType.rawValue, "local_date": record.localDate,
                 "record_key": record.recordKey, "title": record.title, "summary_markdown": record.summaryMarkdown,
                 "payload_json": [:], "model_label": "Agent", "created_at": record.createdAt, "updated_at": record.updatedAt] as [String: Any]
            }, "limit": 30, "has_more": false])
            if !isArchive && delaysRecords {
                delaysRecords = false
                await withCheckedContinuation { recordsContinuation = $0 }
            }
        case "/local/v2/status": data = Fixtures.data(Fixtures.status)
        case "/local/v2/overview": data = Fixtures.data(Fixtures.overview)
        case "/local/v2/metrics/catalog": data = Fixtures.data(Fixtures.catalog)
        case let path where path.hasSuffix("/preferences"):
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            hidden = body["hide_scores_mode"] as? Bool ?? false
            data = try JSONSerialization.data(withJSONObject: body)
        default: data = Data("{}".utf8); status = 404
        }
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
