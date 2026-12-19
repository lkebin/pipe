import SwiftUI

/// Minimal markdown rendering for assistant messages (inline syntax: bold,
/// italic, inline code, links). Block structure stays literal newlines — the
/// lightweight first step; swap in a block renderer later if needed.
enum MarkdownRenderer {
	private static let cache: NSCache<NSString, NSAttributedString> = {
		let c = NSCache<NSString, NSAttributedString>()
		c.countLimit = 200
		return c
	}()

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
}
