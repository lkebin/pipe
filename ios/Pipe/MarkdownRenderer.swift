import SwiftUI
import UIKit

/// Markdown rendering for assistant messages. Parsing uses Foundation's
/// built-in CommonMark/GFM parser (`AttributedString(markdown:)`), which emits
/// `presentationIntent` metadata for headings, lists, code blocks, quotes,
/// tables, dividers and inline styling. SwiftUI's `Text` only renders inline
/// attributes, so this file also walks the intent tree and renders the block
/// structure with native SwiftUI views (no third-party dependencies).
enum MarkdownRenderer {
	enum ColumnAlignment: Equatable {
		case left, center, right
	}

	struct ListItem: Equatable {
		let marker: String
		let blocks: [Block]
	}

	struct TableRow: Equatable {
		let header: Bool
		let cells: [AttributedString]
	}

	indirect enum Block: Equatable {
		case heading(level: Int, content: AttributedString)
		case paragraph(AttributedString)
		case code(language: String?, text: String)
		case list(ordered: Bool, items: [ListItem])
		case quote([Block])
		case table(columns: [ColumnAlignment], rows: [TableRow])
		case divider
	}

	private final class BlockBox: NSObject {
		let blocks: [Block]
		init(_ blocks: [Block]) { self.blocks = blocks }
	}

	private final class IntentNode {
		let kind: PresentationIntent.Kind
		let identity: Int
		var children: [IntentNode] = []
		var text = AttributedString()

		init(kind: PresentationIntent.Kind, identity: Int) {
			self.kind = kind
			self.identity = identity
		}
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

	/// Inline-only markdown (bold / italic / inline code / links), preserving
	/// whitespace and newlines. Kept for callers that only need a single
	/// attributed line; block rendering uses `parseBlocks` instead.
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
		let linkRanges = attr.runs.compactMap { run in
			run.link != nil ? run.range : nil
		}
		let codeRanges = attr.runs.compactMap { run in
			run.inlinePresentationIntent?.contains(.code) == true ? run.range : nil
		}
		for range in linkRanges {
			attr[range].foregroundColor = PipeTheme.linkColor
			attr[range].underlineStyle = .single
		}
		for range in codeRanges {
			attr[range].font = .system(.body, design: .monospaced)
			attr[range].foregroundColor = PipeTheme.inlineCodeColor
		}
		cache.setObject(NSAttributedString(attr), forKey: key)
		return attr
	}

	/// Apply inline styles that SwiftUI `Text` doesn't infer from
	/// `inlinePresentationIntent`: monospaced inline code and strikethrough.
	static func styledInline(_ attr: AttributedString, codeFont: Font) -> AttributedString {
		let linkRanges = attr.runs.compactMap { run in
			run.link != nil ? run.range : nil
		}
		let codeRanges = attr.runs.compactMap { run in
			run.inlinePresentationIntent?.contains(.code) == true ? run.range : nil
		}
		let strikeRanges = attr.runs.compactMap { run in
			run.inlinePresentationIntent?.contains(.strikethrough) == true ? run.range : nil
		}
		var out = attr
		for range in linkRanges {
			out[range].foregroundColor = PipeTheme.linkColor
			out[range].underlineStyle = .single
		}
		for range in codeRanges {
			out[range].font = codeFont
			out[range].foregroundColor = PipeTheme.inlineCodeColor
		}
		for range in strikeRanges { out[range].strikethroughStyle = .single }
		return out
	}

	static func plainText(_ attr: AttributedString) -> String {
		String(attr.characters)
	}

	// MARK: - Block parsing (Foundation CommonMark/GFM → intent tree → blocks)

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
		let attr: AttributedString
		do {
			attr = try AttributedString(
				markdown: source,
				options: .init(
					allowsExtendedAttributes: true,
					interpretedSyntax: .full,
					failurePolicy: .returnPartiallyParsedIfPossible
				)
			)
		} catch {
			return [.paragraph(AttributedString(source))]
		}
		return buildBlocks(from: attr)
	}

	private static func buildBlocks(from attr: AttributedString) -> [Block] {
		// Virtual root whose `children` mirror the top-level block sequence.
		let root = IntentNode(kind: .paragraph, identity: 0)
		var nodes: [Int: IntentNode] = [:]
		var rawParagraph: IntentNode?
		var nextSyntheticIdentity = -1

		for run in attr.runs {
			var slice = AttributedString(attr[run.range])
			// Keep only inline attributes on leaf text; block structure lives in
			// the tree below.
			for inlineRun in slice.runs {
				slice[inlineRun.range].presentationIntent = nil
			}
			guard let intent = run.presentationIntent, !intent.components.isEmpty else {
				// Raw HTML / unknown blocks: group consecutive runs into a paragraph.
				if rawParagraph == nil {
					let node = IntentNode(kind: .paragraph, identity: nextSyntheticIdentity)
					nextSyntheticIdentity -= 1
					root.children.append(node)
					rawParagraph = node
				}
				rawParagraph?.text.append(slice)
				continue
			}
			rawParagraph = nil
			// `components` is ordered innermost → outermost; walk outer → inner so
			// parents are created before their children.
			var parent = root
			for component in intent.components.reversed() {
				let node: IntentNode
				if let existing = nodes[component.identity] {
					node = existing
				} else {
					node = IntentNode(kind: component.kind, identity: component.identity)
					nodes[component.identity] = node
					parent.children.append(node)
				}
				parent = node
			}
			parent.text.append(slice)
		}
		return convert(root.children)
	}

	private static func convert(_ nodes: [IntentNode]) -> [Block] {
		var blocks: [Block] = []
		for node in nodes {
			switch node.kind {
			case .paragraph:
				blocks.append(.paragraph(node.text))
			case .header(let level):
				blocks.append(.heading(level: level, content: node.text))
			case .codeBlock(let languageHint):
				var code = String(node.text.characters)
				if code.hasSuffix("\n") { code.removeLast() }
				blocks.append(.code(language: languageHint, text: code))
			case .blockQuote:
				blocks.append(.quote(convert(node.children)))
			case .orderedList:
				blocks.append(.list(ordered: true, items: listItems(node.children, ordered: true)))
			case .unorderedList:
				blocks.append(.list(ordered: false, items: listItems(node.children, ordered: false)))
			case .thematicBreak:
				blocks.append(.divider)
			case .table(let columns):
				blocks.append(tableBlock(node, columns: columns))
			case .listItem, .tableHeaderRow, .tableRow, .tableCell:
				// Defensive fallback if a container appears without its parent.
				blocks.append(contentsOf: convert(node.children))
			default:
				blocks.append(contentsOf: convert(node.children))
			}
		}
		return blocks
	}

	private static func listItems(_ nodes: [IntentNode], ordered: Bool) -> [ListItem] {
		var items: [ListItem] = []
		for node in nodes {
			guard case .listItem(let ordinal) = node.kind else { continue }
			var blocks = convert(node.children)
			var marker = ordered ? "\(ordinal)." : "•"
			// GFM task list: `- [ ] todo` / `- [x] done` (parser leaves the
			// checkbox as literal text at the start of the first paragraph).
			if case .paragraph(let attr)? = blocks.first {
				let text = String(attr.characters)
				let lower = text.lowercased()
				if lower.hasPrefix("[ ] ") || lower.hasPrefix("[x] ") {
					marker = lower.hasPrefix("[x] ") ? "☑" : "☐"
					let rest = String(text.dropFirst(4))
					blocks[0] = .paragraph(AttributedString(rest))
				}
			}
			items.append(ListItem(marker: marker, blocks: blocks))
		}
		return items
	}

	private static func tableBlock(_ node: IntentNode, columns: [PresentationIntent.TableColumn]) -> Block {
		var alignments = columns.map { mapAlignment($0.alignment) }
		var rows: [TableRow] = []
		for child in node.children {
			let header: Bool
			switch child.kind {
			case .tableHeaderRow: header = true
			case .tableRow: header = false
			default: continue
			}
			var cells: [AttributedString] = []
			for cell in child.children {
				guard case .tableCell = cell.kind else { continue }
				cells.append(cell.text)
			}
			rows.append(TableRow(header: header, cells: cells))
		}
		let columnCount = max(alignments.count, rows.map { $0.cells.count }.max() ?? 0)
		while alignments.count < columnCount { alignments.append(.left) }
		if columnCount > 0 {
			rows = rows.map { row in
				guard row.cells.count < columnCount else { return row }
				return TableRow(header: row.header,
								cells: row.cells + Array(repeating: AttributedString(), count: columnCount - row.cells.count))
			}
		}
		return .table(columns: alignments, rows: rows)
	}

	private static func mapAlignment(_ alignment: PresentationIntent.TableColumn.Alignment) -> ColumnAlignment {
		switch alignment {
		case .left: return .left
		case .center: return .center
		case .right: return .right
		default: return .left
		}
	}
}

// MARK: - SwiftUI block rendering

struct MarkdownView: View {
	let source: String

	var body: some View {
		let blocks = MarkdownRenderer.parseBlocks(source)
		VStack(alignment: .leading, spacing: 8) {
			ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
				MarkdownBlockView(block: block)
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.foregroundStyle(PipeTheme.bodyColor)
	}
}

private struct MarkdownBlockView: View {
	let block: MarkdownRenderer.Block

	var body: some View {
		switch block {
		case .heading(let level, let content):
			Text(MarkdownRenderer.styledInline(content, codeFont: .system(size: headingCodeSize(level), design: .monospaced)))
				.font(headingFont(level))
				.fontWeight(.bold)
				.foregroundStyle(PipeTheme.headingColor)
				.fixedSize(horizontal: false, vertical: true)
		case .paragraph(let content):
			Text(MarkdownRenderer.styledInline(content, codeFont: .system(.body, design: .monospaced)))
				.font(.body)
				.fixedSize(horizontal: false, vertical: true)
		case .code(let language, let code):
			VStack(alignment: .leading, spacing: 4) {
				if let language {
					Text(language)
						.font(.caption2.monospaced())
						.foregroundStyle(PipeTheme.mutedColor)
				}
				ScrollView(.horizontal, showsIndicators: false) {
					Text(code)
						.font(.system(.footnote, design: .monospaced))
						.foregroundStyle(PipeTheme.codeBlockColor)
						.padding(8)
				}
				.background(PipeTheme.panelColor, in: RoundedRectangle(cornerRadius: 8))
				.overlay(
					RoundedRectangle(cornerRadius: 8)
						.stroke(PipeTheme.borderColor.opacity(0.6), lineWidth: 0.5)
				)
			}
		case .list(let ordered, let items):
			MarkdownListView(ordered: ordered, items: items)
		case .quote(let blocks):
			VStack(alignment: .leading, spacing: 6) {
				ForEach(Array(blocks.enumerated()), id: \.offset) { _, inner in
					MarkdownBlockView(block: inner)
				}
			}
			.padding(.leading, 10)
			.overlay(alignment: .leading) {
				Rectangle()
					.fill(PipeTheme.quoteBorderColor)
					.frame(width: 3)
			}
			.foregroundStyle(PipeTheme.quoteColor)
			.italic()
		case .table(let columns, let rows):
			MarkdownTableView(columns: columns, rows: rows)
		case .divider:
			Rectangle()
				.fill(PipeTheme.dividerColor)
				.frame(height: 1)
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

	private func headingCodeSize(_ level: Int) -> CGFloat {
		switch level {
		case 1: return 20
		case 2: return 18
		case 3: return 16
		default: return 14
		}
	}
}

private struct MarkdownListView: View {
	let ordered: Bool
	let items: [MarkdownRenderer.ListItem]

	var body: some View {
		VStack(alignment: .leading, spacing: 5) {
			ForEach(Array(items.enumerated()), id: \.offset) { _, item in
				HStack(alignment: .firstTextBaseline, spacing: 6) {
					Text(item.marker)
						.font(ordered ? .body.monospacedDigit() : .body)
						.foregroundStyle(PipeTheme.listBulletColor)
						.frame(minWidth: 18, alignment: .trailing)
					VStack(alignment: .leading, spacing: 5) {
						ForEach(Array(item.blocks.enumerated()), id: \.offset) { _, inner in
							MarkdownBlockView(block: inner)
						}
					}
					.frame(maxWidth: .infinity, alignment: .leading)
				}
			}
		}
	}
}

private struct MarkdownTableView: View {
	let columns: [MarkdownRenderer.ColumnAlignment]
	let rows: [MarkdownRenderer.TableRow]

	var body: some View {
		let widths = columnWidths
		ScrollView(.horizontal, showsIndicators: true) {
			MarkdownTableLayout(columnWidths: widths, rowCount: rows.count) {
				ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
					ForEach(0..<widths.count, id: \.self) { col in
						let cell = col < row.cells.count ? row.cells[col] : AttributedString()
						MarkdownTableCell(attr: cell, header: row.header,
										  alignment: col < columns.count ? columns[col] : .left)
					}
				}
			}
			.clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
			.overlay(
				RoundedRectangle(cornerRadius: 6, style: .continuous)
					.stroke(PipeTheme.borderColor, lineWidth: 0.5)
			)
		}
	}

	/// Give every column an explicit width so multi-line cells wrap at a known
	/// width before measuring heights. (Without a concrete width inside a
	/// horizontal ScrollView, cells measure single-line heights and then wrap
	/// to several lines, making rows overlap.)
	private var columnWidths: [CGFloat] {
		var widths = [CGFloat](repeating: 72, count: max(columns.count, 1))
		let regular = UIFont.systemFont(ofSize: 13)
		let semibold = UIFont.systemFont(ofSize: 13, weight: .semibold)
		for row in rows {
			let font = row.header ? semibold : regular
			for (col, cell) in row.cells.enumerated() where col < widths.count {
				let text = MarkdownRenderer.plainText(cell)
				let widestLine = text.split(separator: "\n", omittingEmptySubsequences: false)
					.map { (String($0) as NSString).size(withAttributes: [.font: font]).width }
					.max() ?? 0
				let desired = ceil(widestLine) + 24 // horizontal padding + breathing room
				widths[col] = max(widths[col], min(240, max(72, desired)))
			}
		}
		return widths
	}
}

/// Lays out table cells row-major with fixed column widths. Each row gets the
/// height of its tallest cell, and every cell is then placed with that exact
/// row size so its background/borders fill the full row (keeping row borders
/// aligned across all columns).
private struct MarkdownTableLayout: Layout {
	typealias Cache = Void
	let columnWidths: [CGFloat]
	let rowCount: Int

	func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
		guard !columnWidths.isEmpty, !subviews.isEmpty else { return .zero }
		let heights = measuredRowHeights(subviews)
		return CGSize(width: columnWidths.reduce(0, +), height: heights.reduce(0, +))
	}

	func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
		guard !columnWidths.isEmpty, !subviews.isEmpty else { return }
		let heights = measuredRowHeights(subviews)
		var index = 0
		var y = bounds.minY
		for row in 0..<rowCount {
			let height = row < heights.count ? heights[row] : 0
			var x = bounds.minX
			for col in 0..<columnWidths.count {
				guard index < subviews.count else { return }
				let width = columnWidths[col]
				subviews[index].place(
					at: CGPoint(x: x, y: y),
					anchor: .topLeading,
					proposal: ProposedViewSize(width: width, height: height)
				)
				x += width
				index += 1
			}
			y += height
		}
	}

	private func measuredRowHeights(_ subviews: Subviews) -> [CGFloat] {
		let cols = columnWidths.count
		guard cols > 0 else { return [] }
		var heights = [CGFloat](repeating: 0, count: rowCount)
		for (index, subview) in subviews.enumerated() {
			let row = index / cols
			let col = index % cols
			guard row < heights.count, col < cols else { continue }
			let size = subview.sizeThatFits(ProposedViewSize(width: columnWidths[col], height: nil))
			heights[row] = max(heights[row], size.height)
		}
		return heights
	}
}

private struct MarkdownTableCell: View {
	let attr: AttributedString
	let header: Bool
	let alignment: MarkdownRenderer.ColumnAlignment

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			cellText
				.fontWeight(header ? .semibold : .regular)
				.multilineTextAlignment(alignment.textAlignment)
				.lineSpacing(2)
				.fixedSize(horizontal: false, vertical: true)
				.frame(maxWidth: .infinity, alignment: alignment.frameAlignment)
			Spacer(minLength: 0)
		}
		.padding(.horizontal, 10)
		.padding(.top, 9)
		.padding(.bottom, 9)
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
		// Explicit Rectangle: avoid any implicit rounded-corner background
		// treatment on interior cells (only the outer table clips to corners).
		.background(Rectangle().fill(header ? PipeTheme.panelColor : Color.clear))
		.overlay(alignment: .trailing) {
			Rectangle().fill(PipeTheme.borderColor).frame(width: 0.5)
		}
		.overlay(alignment: .bottom) {
			Rectangle().fill(PipeTheme.borderColor).frame(height: 0.5)
		}
	}

	private var cellText: Text {
		let styled = MarkdownRenderer.styledInline(attr, codeFont: .system(.footnote, design: .monospaced))
		return Text(styled).font(.footnote)
	}
}

private extension MarkdownRenderer.ColumnAlignment {
	var horizontalAlignment: HorizontalAlignment {
		switch self {
		case .left: return .leading
		case .center: return .center
		case .right: return .trailing
		}
	}

	var textAlignment: TextAlignment {
		switch self {
		case .left: return .leading
		case .center: return .center
		case .right: return .trailing
		}
	}

	var frameAlignment: Alignment {
		switch self {
		case .left: return .leading
		case .center: return .center
		case .right: return .trailing
		}
	}
}
