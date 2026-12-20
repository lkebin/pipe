import SwiftUI

/// Markdown rendering for assistant messages: block structure (headings, lists,
/// fenced code, blockquotes, dividers) as SwiftUI views, with inline syntax
/// (bold, italic, inline code, links) handled by AttributedString.
enum MarkdownRenderer {
	indirect enum Block: Equatable {
		case heading(level: Int, text: String)
		case paragraph(String)
		case code(language: String?, text: String)
		case listItem(level: Int, marker: String, text: String)
		case quote([Block])
		case divider
	}

	private final class BlockBox: NSObject {
		let blocks: [Block]
		init(_ blocks: [Block]) { self.blocks = blocks }
	}

	private static let cache: NSCache<NSString, NSAttributedString> = {
		let c = NSCache<NSString, NSAttributedString>()
		c.countLimit = 200
		return c
	}()

	private static let blockCache: NSCache<NSString, BlockBox> = {
		let c = NSCache<NSString, BlockBox>()
		c.countLimit = 200
		return c
	}()

	/// Inline markdown (bold / italic / inline code / links), preserving
	/// whitespace and newlines. Used inside block renderers and tests.
	static func render(_ source: String) -> AttributedString {
		let key = source as NSString
		if let cached = cache.object(forKey: key) {
			return AttributedString(cached)
		}
		var attr: AttributedString
		do {
			attr = try AttributedString(
				markdown: source,
				options: .init(
					allowsExtendedAttributes: true,
					interpretedSyntax: .inlineOnlyPreservingWhitespace,
					failurePolicy: .returnPartiallyParsedIfPossible
				)
			)
		} catch {
			attr = AttributedString(source)
		}
		let codeRanges = attr.runs.compactMap { run in
			run.inlinePresentationIntent?.contains(.code) == true ? run.range : nil
		}
		for range in codeRanges {
			attr[range].font = .system(.body, design: .monospaced)
		}
		cache.setObject(NSAttributedString(attr), forKey: key)
		return attr
	}

	// MARK: - Block parsing

	static func parseBlocks(_ source: String) -> [Block] {
		let key = source as NSString
		if let cached = blockCache.object(forKey: key) {
			return cached.blocks
		}
		let blocks = parse(source)
		blockCache.setObject(BlockBox(blocks), forKey: key)
		return blocks
	}

	private static func parse(_ source: String) -> [Block] {
		let lines = source.components(separatedBy: "\n")
		var blocks: [Block] = []
		var listIndents: [Int] = []
		var i = 0

		func append(_ block: Block) {
			blocks.append(block)
			if case .listItem = block {} else { listIndents.removeAll() }
		}

		while i < lines.count {
			let line = lines[i]
			let trimmed = line.trimmingCharacters(in: .whitespaces)
			if trimmed.isEmpty {
				i += 1
				continue
			}

			// Fenced code block (``` or ~~~).
			let unindented = String(line.drop(while: { $0 == " " || $0 == "\t" }))
			if unindented.hasPrefix("```") || unindented.hasPrefix("~~~") {
				let fence = unindented.hasPrefix("```") ? "```" : "~~~"
				let lang = String(unindented.dropFirst(3)).trimmingCharacters(in: .whitespaces)
				var codeLines: [String] = []
				i += 1
				while i < lines.count {
					let t = String(lines[i].drop(while: { $0 == " " || $0 == "\t" }))
					if t.hasPrefix(fence) {
						i += 1
						break
					}
					codeLines.append(lines[i])
					i += 1
				}
				append(.code(language: lang.isEmpty ? nil : lang, text: codeLines.joined(separator: "\n")))
				continue
			}

			if let (level, text) = heading(line) {
				append(.heading(level: level, text: text))
				i += 1
				continue
			}

			if isDivider(trimmed) {
				append(.divider)
				i += 1
				continue
			}

			// Blockquote: collect consecutive "> " lines and parse recursively.
			if trimmed.hasPrefix(">") {
				var quoteLines: [String] = []
				while i < lines.count {
					let t = lines[i].trimmingCharacters(in: .whitespaces)
					if t.hasPrefix(">") {
						var s = t.dropFirst()
						if s.hasPrefix(" ") { s = s.dropFirst() }
						quoteLines.append(String(s))
						i += 1
					} else {
						break
					}
				}
				append(.quote(parse(quoteLines.joined(separator: "\n"))))
				continue
			}

			if let item = listItem(line) {
				let indent = item.indent
				let level: Int
				if listIndents.isEmpty {
					listIndents = [indent]
					level = 0
				} else if indent > listIndents.last! {
					listIndents.append(indent)
					level = listIndents.count - 1
				} else {
					while listIndents.count > 1 && indent < listIndents.last! { listIndents.removeLast() }
					if indent > listIndents.last! { listIndents.append(indent) }
					level = max(0, listIndents.count - 1)
				}
				var text = item.text
				i += 1
				// Lazy continuation lines belonging to this item.
				while i < lines.count {
					let t = lines[i].trimmingCharacters(in: .whitespaces)
					if t.isEmpty || isBlockStart(lines[i]) { break }
					text += "\n" + t
					i += 1
				}
				append(.listItem(level: level, marker: item.marker, text: text))
				continue
			}

			// Paragraph: consecutive plain lines until blank or another block.
			var paraLines = [line]
			i += 1
			while i < lines.count {
				let t = lines[i].trimmingCharacters(in: .whitespaces)
				if t.isEmpty || isBlockStart(lines[i]) { break }
				paraLines.append(lines[i])
				i += 1
			}
			append(.paragraph(paraLines.joined(separator: "\n")))
		}
		return blocks
	}

	private static func isBlockStart(_ line: String) -> Bool {
		let trimmed = line.trimmingCharacters(in: .whitespaces)
		if trimmed.isEmpty { return true }
		let unindented = String(line.drop(while: { $0 == " " || $0 == "\t" }))
		if unindented.hasPrefix("```") || unindented.hasPrefix("~~~") { return true }
		if heading(line) != nil { return true }
		if isDivider(trimmed) { return true }
		if trimmed.hasPrefix(">") { return true }
		if listItem(line) != nil { return true }
		return false
	}

	/// ATX heading: one to six `#` at line start. A space after the hashes is
	/// optional so CJK text like `#标题` also renders as a heading.
	private static func heading(_ line: String) -> (Int, String)? {
		let trimmed = line.trimmingCharacters(in: .whitespaces)
		guard trimmed.hasPrefix("#") else { return nil }
		let hashes = trimmed.prefix(while: { $0 == "#" }).count
		guard hashes >= 1 && hashes <= 6 else { return nil }
		var content = String(trimmed.dropFirst(hashes)).trimmingCharacters(in: .whitespaces)
		guard !content.isEmpty else { return nil }
		// Strip optional closing hashes preceded by whitespace (`## Title ##`).
		if let r = content.range(of: #"\s+#+\s*$"#, options: .regularExpression) {
			content = String(content[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
		}
		guard !content.isEmpty else { return nil }
		return (hashes, content)
	}

	private static func isDivider(_ trimmed: String) -> Bool {
		let compact = trimmed.filter { !$0.isWhitespace }
		guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
		return compact.allSatisfy { $0 == first }
	}

	private static func listItem(_ line: String) -> (indent: Int, marker: String, text: String)? {
		var indent = 0
		var idx = line.startIndex
		while idx < line.endIndex {
			let ch = line[idx]
			if ch == " " { indent += 1; idx = line.index(after: idx) }
			else if ch == "\t" { indent += 4; idx = line.index(after: idx) }
			else { break }
		}
		let rest = line[idx...]
		guard let first = rest.first else { return nil }

		var marker = ""
		var content: Substring
		if first == "-" || first == "*" || first == "+" {
			let after = rest.index(after: rest.startIndex)
			guard after < rest.endIndex, rest[after] == " " || rest[after] == "\t" else { return nil }
			content = rest[rest.index(after: after)...]
			marker = "•"
		} else if first.isNumber {
			let digits = rest.prefix(while: { $0.isNumber })
			let afterDigits = rest.index(rest.startIndex, offsetBy: digits.count)
			guard afterDigits < rest.endIndex, rest[afterDigits] == "." || rest[afterDigits] == ")" else { return nil }
			let afterMarker = rest.index(after: afterDigits)
			guard afterMarker < rest.endIndex, rest[afterMarker] == " " || rest[afterMarker] == "\t" else { return nil }
			content = rest[rest.index(after: afterMarker)...]
			marker = "\(digits)."
		} else {
			return nil
		}
		let text = content.trimmingCharacters(in: .whitespaces)
		// Task list checkboxes.
		if text.hasPrefix("[ ] ") || text.lowercased().hasPrefix("[x] ") {
			let checked = text.lowercased().hasPrefix("[x] ")
			marker = checked ? "☑" : "☐"
			return (indent, marker, String(text.dropFirst(4)))
		}
		return (indent, marker, text)
	}
}

// MARK: - SwiftUI block rendering

struct MarkdownView: View {
	let source: String

	var body: some View {
		let blocks = MarkdownRenderer.parseBlocks(source)
		VStack(alignment: .leading, spacing: 6) {
			ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
				MarkdownBlockView(block: block)
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
	}
}

private struct MarkdownBlockView: View {
	let block: MarkdownRenderer.Block

	var body: some View {
		switch block {
		case .heading(let level, let text):
			Text(MarkdownRenderer.render(text))
				.font(headingFont(level))
				.fontWeight(.bold)
				.fixedSize(horizontal: false, vertical: true)
		case .paragraph(let text):
			Text(MarkdownRenderer.render(text))
				.font(.body)
				.fixedSize(horizontal: false, vertical: true)
		case .code(let language, let code):
			VStack(alignment: .leading, spacing: 4) {
				if let language {
					Text(language)
						.font(.caption2.monospaced())
						.foregroundStyle(.secondary)
				}
				ScrollView(.horizontal, showsIndicators: false) {
					Text(code)
						.font(.system(.footnote, design: .monospaced))
						.padding(8)
				}
				.background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
			}
		case .listItem(let level, let marker, let text):
			HStack(alignment: .firstTextBaseline, spacing: 6) {
				Text(marker)
					.font(.body.monospacedDigit())
					.foregroundStyle(.secondary)
					.frame(minWidth: 18, alignment: .trailing)
				Text(MarkdownRenderer.render(text))
					.font(.body)
					.fixedSize(horizontal: false, vertical: true)
					.frame(maxWidth: .infinity, alignment: .leading)
			}
			.padding(.leading, CGFloat(min(level, 4)) * 16)
		case .quote(let blocks):
			VStack(alignment: .leading, spacing: 6) {
				ForEach(Array(blocks.enumerated()), id: \.offset) { _, inner in
					MarkdownBlockView(block: inner)
				}
			}
			.padding(.leading, 10)
			.overlay(alignment: .leading) {
				Rectangle()
					.fill(Color.secondary.opacity(0.35))
					.frame(width: 3)
			}
		case .divider:
			Divider()
		}
	}

	private func headingFont(_ level: Int) -> Font {
		switch level {
		case 1: return .title2
		case 2: return .title3
		case 3: return .headline
		default: return .subheadline
		}
	}
}
