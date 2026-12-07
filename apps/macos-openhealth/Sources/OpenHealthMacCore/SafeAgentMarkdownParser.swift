import Foundation

public enum SafeInlineRun: Equatable, Sendable {
    case plain(String), bold(String)
    public var text: String { switch self { case .plain(let text), .bold(let text): text } }
}

public enum SafeLiteralReason: Equatable, Sendable {
    case verbatim, malformedTable, oversizedTable, budgetExceeded
}

public struct SafeMarkdownTable: Equatable, Sendable {
    public let columnCount: Int
    public let headers: [[SafeInlineRun]]
    public let rows: [[[SafeInlineRun]]]
}

public enum SafeMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, runs: [SafeInlineRun])
    case paragraph([SafeInlineRun])
    case bulletList([[SafeInlineRun]])
    case orderedList([(number: Int, runs: [SafeInlineRun])])
    case table(SafeMarkdownTable)
    case literalBlock(text: String, reason: SafeLiteralReason)

    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.heading(a, x), .heading(b, y)): a == b && x == y
        case let (.paragraph(a), .paragraph(b)): a == b
        case let (.bulletList(a), .bulletList(b)): a == b
        case let (.orderedList(a), .orderedList(b)):
            a.count == b.count && zip(a, b).allSatisfy { $0.number == $1.number && $0.runs == $1.runs }
        case let (.table(a), .table(b)): a == b
        case let (.literalBlock(a, x), .literalBlock(b, y)): a == b && x == y
        default: false
        }
    }
}

public struct SafeMarkdownDocument: Equatable, Sendable {
    public let blocks: [SafeMarkdownBlock]
    public var hasFallbackBlocks: Bool {
        blocks.contains { if case .literalBlock(_, let reason) = $0 { return reason != .verbatim }; return false }
    }
    public var isEmpty: Bool { blocks.isEmpty }
    public init(blocks: [SafeMarkdownBlock] = []) { self.blocks = blocks }
}

public enum SafeMarkdownRenderMode: String, CaseIterable, Identifiable, Sendable {
    case formatted, rawSource
    public var id: String { rawValue }
}

/// 封闭的单行安全子集：行内仅有 .plain / .bold，零 URL、外链或图片属性；
/// 受保护字面原子与原文降级无字符丢失，全部扫描严格 O(n)，每行仅分类一次。
/// 支持同行闭合链接 [label](dest) / 图片 ![alt](dest)：尖括号目标、无空白平衡
/// 圆括号目标、空目标、空白分隔的单/双引号标题；图片可嵌于链接，链接不嵌套链接。
/// 同行闭合常规 HTML 开闭标签、<!DOCTYPE ...> 简单声明、HTML 注释、<scheme:...> 简单链接及裸 HTTP(S) URL 均保留字面。
/// 非目标：引用式链接、圆括号标题 [a](u (t))、跨行标签/标题、含裸 > 的 XML 指令/CDATA、
/// 邮箱与扩展尖括号自动链接、单星号或下划线斜体、HTML 实体解码及完整 CommonMark flanking 细则。
public enum SafeAgentMarkdownParser {
    public static let blockLimit = 240
    public static let columnLimit = 8
    public static let rowLimit = 60
    public static let cellLimit = 300

    private struct Line {
        let start: String.Index
        let end: String.Index
        let kind: Kind
    }
    private struct Scanner {
        let source: String
        var cursor: String.Index
        var buffered: [Line] = []
        var head = 0

        init(_ source: String) { self.source = source; cursor = source.startIndex }

        mutating func peek(at offset: Int = 0) -> Line? {
            while buffered.count - head <= offset {
                if cursor == source.endIndex { return nil }
                let start = cursor
                while cursor < source.endIndex, !source[cursor].isNewline { cursor = source.index(after: cursor) }
                let text = String(source[start..<cursor])
                if cursor < source.endIndex { cursor = source.index(after: cursor) }
                buffered.append(Line(start: start, end: cursor, kind: classify(text)))
            }
            return buffered[head + offset]
        }

        @discardableResult mutating func pop() -> Line? {
            guard let line = peek() else { return nil }
            head += 1
            if head == buffered.count { buffered.removeAll(keepingCapacity: true); head = 0 }
            return line
        }
    }
    private enum Kind {
        case blank, fence(String), heading(Int, String), bullet(String), ordered(Int, String)
        case pipe([String]), paragraph
    }

    public static func parse(_ source: String) -> SafeMarkdownDocument {
        var scanner = Scanner(source)
        var blocks: [SafeMarkdownBlock] = []
        while let first = scanner.peek() {
            if case .blank = first.kind { scanner.pop(); continue }
            scanner.pop()
            var end = first.end
            let block: SafeMarkdownBlock
            switch first.kind {
            case .blank: continue
            case .fence(let marker):
                let character = marker.first!
                let markerLength = marker.prefix(while: { $0 == character }).count
                while let line = scanner.pop() {
                    end = line.end
                    let closes: Bool
                    if case .fence(let candidate) = line.kind {
                        closes = candidate.count >= markerLength && candidate.allSatisfy { $0 == character }
                    }
                    else { closes = false }
                    if closes { break }
                }
                block = .literalBlock(text: String(source[first.start..<end]), reason: .verbatim)
            case .heading(let level, let text):
                block = .heading(level: level, runs: inline(text))
            case .bullet(let firstText):
                var items = [inline(firstText)]
                while let line = scanner.peek(), case .bullet(let text) = line.kind {
                    items.append(inline(text)); end = line.end; scanner.pop()
                }
                block = .bulletList(items)
            case .ordered(let firstNumber, let firstText):
                var items: [(number: Int, runs: [SafeInlineRun])] = [(firstNumber, inline(firstText))]
                while let line = scanner.peek(), case .ordered(let number, let text) = line.kind {
                    items.append((number, inline(text))); end = line.end; scanner.pop()
                }
                block = .orderedList(items)
            case .pipe(let headers):
                var offset = 0
                var lastPipeCount = 0
                tableCluster: while let line = scanner.peek(at: offset) {
                    switch line.kind {
                    case .pipe: lastPipeCount = offset + 1
                    case .paragraph: break
                    default: break tableCluster
                    }
                    offset += 1
                }
                var rows: [[String]] = []
                var rowCount = 0
                var cells = headers.count
                var malformed = false
                var oversized = headers.count > columnLimit
                var hasSeparator = false
                // Own only through the cluster's final pipe row. Interior continuations
                // invalidate the whole table; trailing paragraphs remain queued unchanged.
                for rowIndex in 0..<lastPipeCount {
                    guard let line = scanner.pop() else { break }
                    switch line.kind {
                    case .pipe(let row):
                        if rowIndex == 0 && row.allSatisfy(isSeparator) {
                            hasSeparator = true
                            malformed = row.count != headers.count
                            oversized = oversized || row.count > columnLimit
                        } else {
                            rowCount += 1; cells += row.count
                            malformed = malformed || row.count != headers.count
                            oversized = oversized || row.count > columnLimit || rowCount > rowLimit || cells > cellLimit
                            if !oversized { rows.append(row) }
                        }
                    case .paragraph:
                        malformed = true
                    default: break
                    }
                    end = line.end
                }
                if oversized || malformed || !hasSeparator {
                    block = .literalBlock(text: String(source[first.start..<end]),
                                          reason: oversized ? .oversizedTable : .malformedTable)
                } else {
                    block = .table(SafeMarkdownTable(columnCount: headers.count,
                        headers: headers.map(inline), rows: rows.map { $0.map(inline) }))
                }
            case .paragraph:
                while let line = scanner.peek(), case .paragraph = line.kind { end = line.end; scanner.pop() }
                // Preserve internal line endings; no Markdown engine receives this text.
                block = .paragraph(inline(String(source[first.start..<end])))
            }
            if blocks.count == blockLimit - 1 {
                while let line = scanner.peek(), case .blank = line.kind { scanner.pop() }
                if scanner.peek() != nil {
                    blocks.append(.literalBlock(text: String(source[first.start...]), reason: .budgetExceeded))
                    break
                }
            }
            blocks.append(block)
        }
        return SafeMarkdownDocument(blocks: blocks)
    }

    private static func classify(_ text: String) -> Kind {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .blank }
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { return .fence(trimmed) }
        let hashes = trimmed.prefix(while: { $0 == "#" }).count
        if (1...3).contains(hashes), trimmed.dropFirst(hashes).first == " " {
            return .heading(hashes, String(trimmed.dropFirst(hashes + 1)))
        }
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            return .bullet(String(trimmed.dropFirst(2)))
        }
        let digits = trimmed.prefix(while: { $0.isASCII && $0.isNumber })
        if !digits.isEmpty, let number = Int(digits), trimmed.dropFirst(digits.count).hasPrefix(". ") {
            return .ordered(number, String(trimmed.dropFirst(digits.count + 2)))
        }
        if let cells = tableCells(trimmed) { return .pipe(cells) }
        return .paragraph
    }

    private static func isSeparator(_ cell: String) -> Bool {
        var core = cell.trimmingCharacters(in: .whitespaces)[...]
        if core.first == ":" { core = core.dropFirst() }
        if core.last == ":" { core = core.dropLast() }
        return core.count >= 3 && core.allSatisfy { $0 == "-" }
    }

    private static func tableCells(_ text: String) -> [String]? {
        var cells: [String] = []
        var cell = ""
        var escaped = false
        var hasPipe = false
        var trailingDelimiter = false
        for character in text {
            if escaped {
                if character != "|" { cell.append("\\") }
                cell.append(character); escaped = false; trailingDelimiter = false
            } else if character == "\\" { escaped = true; trailingDelimiter = false }
            else if character == "|" {
                cells.append(cell.trimmingCharacters(in: .whitespaces)); cell = ""
                hasPipe = true; trailingDelimiter = true
            } else { cell.append(character); trailingDelimiter = false }
        }
        if escaped { cell.append("\\") }
        guard hasPipe else { return nil }
        if !trailingDelimiter { cells.append(cell.trimmingCharacters(in: .whitespaces)) }
        if text.first == "|", cells.first == "" { cells.removeFirst() }
        return cells.isEmpty ? [""] : cells
    }

    public static func inline(_ text: String) -> [SafeInlineRun] {
        let chars = Array(text)
        let n = chars.count
        var asciiCodes = [UInt8](repeating: 0, count: n)
        var characterKinds = [UInt8](repeating: 0, count: n)
        var escapedCharacters = [Bool](repeating: false, count: n)
        var escaped = false
        var hasLinkOpener = false
        for i in chars.indices {
            let character = chars[i]
            let ascii = character.asciiValue
            asciiCodes[i] = ascii ?? 0
            if ascii == 91 { hasLinkOpener = true }
            // Cache Unicode-aware line/space classification once for every pass.
            let isNewline: Bool
            let isWhitespace: Bool
            if let ascii {
                isNewline = ascii >= 10 && ascii <= 13
                isWhitespace = ascii == 32 || (ascii >= 9 && ascii <= 13)
            } else {
                isNewline = character.isNewline
                isWhitespace = character.isWhitespace
            }
            characterKinds[i] = (isNewline ? 1 : 0) | (isWhitespace ? 2 : 0)
            if isNewline { escaped = false }
            else if escaped { escapedCharacters[i] = true; escaped = false }
            else if ascii == 92 { escaped = true }
        }

        // Within each whitespace-delimited word, a suffix ends at the first
        // unmatched ')' or the balanced word end. Height slots are reused once.
        // Text without '[' needs no link-only tables or destination scan.
        let linkTableCount = hasLinkOpener ? n : 0
        var bareAfterDest = [Int](repeating: -1, count: linkTableCount)
        var firstAtHeight = [Int](repeating: -1, count: hasLinkOpener ? 2 * n + 5 : 0)
        var heights = [Int](repeating: 0, count: hasLinkOpener ? n + 1 : 0)
        let base = n + 2
        var segmentStart = hasLinkOpener ? 0 : n
        while segmentStart < n {
            if characterKinds[segmentStart] & 2 != 0 { segmentStart += 1; continue }
            var segmentEnd = segmentStart
            heights[0] = 0
            var height = 0
            var minHeight = 0
            var maxHeight = 0
            while segmentEnd < n, characterKinds[segmentEnd] & 2 == 0 {
                if !escapedCharacters[segmentEnd] {
                    if asciiCodes[segmentEnd] == 40 { height += 1; maxHeight = max(maxHeight, height) }
                    else if asciiCodes[segmentEnd] == 41 { height -= 1; minHeight = min(minHeight, height) }
                }
                segmentEnd += 1
                heights[segmentEnd - segmentStart] = height
            }
            let length = segmentEnd - segmentStart
            let finalHeight = height
            for k in (0..<length).reversed() {
                firstAtHeight[heights[k + 1] + base] = segmentStart + k + 1
                let startHeight = heights[k]
                let drop = firstAtHeight[startHeight - 1 + base]
                if drop != -1 { bareAfterDest[segmentStart + k] = drop - 1 }
                else if finalHeight == startHeight { bareAfterDest[segmentStart + k] = segmentEnd }
            }
            for height in (minHeight - 1)...maxHeight { firstAtHeight[height + base] = -1 }
            segmentStart = segmentEnd
        }

        var nextDoubleQuote = [Int](repeating: -1, count: linkTableCount)
        var nextSingleQuote = [Int](repeating: -1, count: linkTableCount)
        var nextNonSpace = [Int](repeating: -1, count: linkTableCount)
        var nextUnescapedLT = [Int](repeating: -1, count: linkTableCount)
        var nextUnescapedGT = [Int](repeating: -1, count: linkTableCount)
        var doubleQuote = -1
        var singleQuote = -1
        var nonSpace = -1
        var unescapedLT = -1
        var unescapedGT = -1

        var matchingTagEnd = [Int](repeating: -1, count: n)
        var after0 = -1
        var after1 = -1
        var after2 = -1
        var nearestCommentEnd = -1
        var canFinishName = false
        var canFinishNameAfterNext = false
        // Reverse transfer tables encode the nearest valid end for each incoming
        // quote state. Name-suffix validity also advances once, without scanning names.
        for p in chars.indices.reversed() {
            if characterKinds[p] & 1 != 0 {
                doubleQuote = -1; singleQuote = -1; nonSpace = -1
                unescapedLT = -1; unescapedGT = -1
                after0 = -1; after1 = -1; after2 = -1; nearestCommentEnd = -1
                canFinishName = false; canFinishNameAfterNext = false
                continue
            }
            let ascii = asciiCodes[p]
            if hasLinkOpener {
                if !escapedCharacters[p] {
                    if ascii == 34 { doubleQuote = p }
                    if ascii == 39 { singleQuote = p }
                    if ascii == 60 { unescapedLT = p }
                    if ascii == 62 { unescapedGT = p }
                }
                if ascii != 32 && ascii != 9 { nonSpace = p }
                nextDoubleQuote[p] = doubleQuote
                nextSingleQuote[p] = singleQuote
                nextNonSpace[p] = nonSpace
                nextUnescapedLT[p] = unescapedLT
                nextUnescapedGT[p] = unescapedGT
            }
            switch ascii {
            case 62: after0 = p + 1
            case 34: swap(&after0, &after1)
            case 39: swap(&after0, &after2)
            default: break
            }
            if ascii == 45, p + 2 < n, chars[p + 1] == "-", chars[p + 2] == ">" {
                nearestCommentEnd = p + 3
            }
            if ascii == 60, p + 1 < n {
                if p + 3 < n, chars[p + 1] == "!", chars[p + 2] == "-", chars[p + 3] == "-",
                   nearestCommentEnd >= p + 7 {
                    matchingTagEnd[p] = nearestCommentEnd
                } else if after0 != -1 {
                    let next = chars[p + 1]
                    let opening = isASCIILetter(next) && canFinishName
                    let closing = next == "/" && p + 2 < n && isASCIILetter(chars[p + 2]) && canFinishNameAfterNext
                    let declaration = next == "!" && p + 2 < n && (isASCIILetter(chars[p + 2]) || chars[p + 2] == "[")
                    if opening || closing || declaration || next == "?" { matchingTagEnd[p] = after0 }
                }
                after0 = -1
            }
            let nameCharacter = (ascii >= 65 && ascii <= 90) || (ascii >= 97 && ascii <= 122)
                || (ascii >= 48 && ascii <= 57) || ascii == 45
            let currentCanFinishName = nameCharacter ? canFinishName
                : ascii == 62 || ascii == 47 || ascii == 58 || characterKinds[p] & 2 != 0
            canFinishNameAfterNext = canFinishName
            canFinishName = currentCanFinishName
        }

        var linkEnd = [Int](repeating: -1, count: linkTableCount)
        var openBrackets: [(index: Int, isImage: Bool)] = []
        var minActiveLinkIndex = 0
        var i = hasLinkOpener ? 0 : n
        while i < n {
            if characterKinds[i] & 1 != 0 { openBrackets.removeAll(keepingCapacity: true); i += 1; continue }
            if escapedCharacters[i] { i += 1; continue }
            let ascii = asciiCodes[i]
            if ascii == 60, matchingTagEnd[i] != -1 { i = matchingTagEnd[i]; continue }
            if ascii == 91 {
                let isImage = i > 0 && asciiCodes[i - 1] == 33 && !escapedCharacters[i - 1]
                openBrackets.append((i, isImage))
                i += 1
                continue
            }
            if ascii == 93, let opener = openBrackets.popLast() {
                if !opener.isImage && opener.index < minActiveLinkIndex { i += 1; continue }
                var endParen = -1
                if i + 1 < n, asciiCodes[i + 1] == 40 {
                    let destination = i + 2 < n ? nextNonSpace[i + 2] : -1
                    if destination != -1 {
                        if asciiCodes[destination] == 41 && !escapedCharacters[destination] {
                            endParen = destination + 1
                        } else {
                            var afterDest = -1
                            if asciiCodes[destination] == 60 && !escapedCharacters[destination] {
                                let gt = destination + 1 < n ? nextUnescapedGT[destination + 1] : -1
                                let lt = destination + 1 < n ? nextUnescapedLT[destination + 1] : -1
                                if gt != -1 && (lt == -1 || gt < lt) { afterDest = gt + 1 }
                            } else { afterDest = bareAfterDest[destination] }
                            if afterDest != -1 {
                                let title = afterDest < n ? nextNonSpace[afterDest] : -1
                                if title != -1 {
                                    if asciiCodes[title] == 41 && !escapedCharacters[title] { endParen = title + 1 }
                                    else if title > afterDest && !escapedCharacters[title],
                                            asciiCodes[title] == 34 || asciiCodes[title] == 39 {
                                        let quote = title + 1 < n
                                            ? (asciiCodes[title] == 34 ? nextDoubleQuote[title + 1] : nextSingleQuote[title + 1]) : -1
                                        if quote != -1 {
                                            let closing = quote + 1 < n ? nextNonSpace[quote + 1] : -1
                                            if closing != -1, asciiCodes[closing] == 41, !escapedCharacters[closing] {
                                                endParen = closing + 1
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if endParen != -1 {
                    linkEnd[opener.isImage ? opener.index - 1 : opener.index] = endParen
                    if !opener.isImage { minActiveLinkIndex = endParen }
                    i = endParen
                    continue
                }
            }
            i += 1
        }

        var runs: [SafeInlineRun] = []
        var pendingBoldRuns: [SafeInlineRun] = []
        var buffer = ""
        var inBold = false
        var index = 0
        while index < n {
            let character = chars[index]
            let ascii = asciiCodes[index]
            var end = -1
            if hasLinkOpener, !escapedCharacters[index], ascii == 33 || ascii == 91 { end = linkEnd[index] }
            if end == -1, ascii == 60, !escapedCharacters[index] { end = matchingTagEnd[index] }
            if end == -1, ascii == 104 || ascii == 72 {
                let length = httpPrefixLength(chars, at: index)
                if length > 0 {
                    end = index + length
                    while end < n, characterKinds[end] & 2 == 0 { end += 1 }
                }
            }
            if end != -1 {
                let literal = String(chars[index..<end])
                if inBold {
                    if !buffer.isEmpty { pendingBoldRuns.append(.bold(buffer)); buffer = "" }
                    pendingBoldRuns.append(.plain(literal))
                } else { buffer.append(contentsOf: literal) }
                index = end
            } else if ascii == 42, index + 1 < n, chars[index + 1] == "*" {
                if inBold {
                    if !buffer.isEmpty { pendingBoldRuns.append(.bold(buffer)) }
                    runs.append(contentsOf: pendingBoldRuns)
                    pendingBoldRuns.removeAll(keepingCapacity: true)
                } else if !buffer.isEmpty { runs.append(.plain(buffer)) }
                buffer = ""; inBold.toggle(); index += 2
            } else { buffer.append(character); index += 1 }
        }
        if inBold { buffer = "**" + pendingBoldRuns.map(\.text).joined() + buffer }
        if !buffer.isEmpty { runs.append(.plain(buffer)) }
        return runs
    }

    private static func isASCIILetter(_ character: Character) -> Bool {
        guard let value = character.asciiValue else { return false }
        return (value >= 65 && value <= 90) || (value >= 97 && value <= 122)
    }

    private static func httpPrefixLength(_ chars: [Character], at index: Int) -> Int {
        guard index + 6 < chars.count,
              chars[index + 1] == "t" || chars[index + 1] == "T",
              chars[index + 2] == "t" || chars[index + 2] == "T",
              chars[index + 3] == "p" || chars[index + 3] == "P" else { return 0 }
        if chars[index + 4] == ":", chars[index + 5] == "/", chars[index + 6] == "/" { return 7 }
        if index + 7 < chars.count, chars[index + 4] == "s" || chars[index + 4] == "S",
           chars[index + 5] == ":", chars[index + 6] == "/", chars[index + 7] == "/" {
            return 8
        }
        return 0
    }
}
