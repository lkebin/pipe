import SwiftUI
import UIKit

/// Light/dark palette derived from pi's built-in themes (`light.json` /
/// `dark.json`, resolved from OKHSL to sRGB). Every token is a dynamic
/// `UIColor`, so SwiftUI and UIKit pick the right value for the current
/// appearance automatically.
enum PipeTheme {
	private static func make(light: UInt32, dark: UInt32) -> UIColor {
		UIColor { traits in
			traits.userInterfaceStyle == .dark ? rgb(dark) : rgb(light)
		}
	}

	private static func rgb(_ hex: UInt32) -> UIColor {
		UIColor(
			red: CGFloat((hex >> 16) & 0xFF) / 255.0,
			green: CGFloat((hex >> 8) & 0xFF) / 255.0,
			blue: CGFloat(hex & 0xFF) / 255.0,
			alpha: 1
		)
	}

	// General interface
	static let body = make(light: 0x3B3F41, dark: 0xDEE0E1)      // text
	static let muted = make(light: 0x677176, dark: 0x9DA5A9)     // muted
	static let dim = make(light: 0x879095, dark: 0x7E888E)       // dim
	static let accent = make(light: 0x7459B4, dark: 0xA798D7)    // violet / accent
	static let link = make(light: 0x2F7899, dark: 0x69ADD0)      // blue / mdLink
	static let success = make(light: 0x337E58, dark: 0x68B78D)   // green
	static let error = make(light: 0xC8253D, dark: 0xEA7F81)     // red
	static let warning = make(light: 0x8F6802, dark: 0xCD9A22)   // yellow
	static let border = make(light: 0x9AA2A7, dark: 0x768186)    // borderMuted

	// Chat surfaces
	static let userBubble = make(light: 0xDFE7EC, dark: 0x213B49)     // userMessageBg (blueBg)
	static let toolPending = make(light: 0xE4E5E6, dark: 0x34383A)    // toolPendingBg
	static let toolSuccess = make(light: 0xDEE9E1, dark: 0x254131)    // toolSuccessBg
	static let toolError = make(light: 0xEEE2E1, dark: 0x5B282A)      // toolErrorBg

	// Markdown role aliases (pi md* tokens)
	static let heading = warning          // mdHeading
	static let inlineCode = accent        // mdCode
	static let codeBlock = success        // mdCodeBlock
	static let quote = muted              // mdQuote
	static let quoteBorder = muted        // mdQuoteBorder
	static let divider = muted            // mdHr
	static let listBullet = accent        // mdListBullet
	static let panel = toolPending

	// SwiftUI colors
	static var bodyColor: Color { Color(uiColor: body) }
	static var mutedColor: Color { Color(uiColor: muted) }
	static var dimColor: Color { Color(uiColor: dim) }
	static var accentColor: Color { Color(uiColor: accent) }
	static var linkColor: Color { Color(uiColor: link) }
	static var successColor: Color { Color(uiColor: success) }
	static var errorColor: Color { Color(uiColor: error) }
	static var warningColor: Color { Color(uiColor: warning) }
	static var borderColor: Color { Color(uiColor: border) }
	static var userBubbleColor: Color { Color(uiColor: userBubble) }
	static var toolPendingColor: Color { Color(uiColor: toolPending) }
	static var toolSuccessColor: Color { Color(uiColor: toolSuccess) }
	static var toolErrorColor: Color { Color(uiColor: toolError) }
	static var headingColor: Color { Color(uiColor: heading) }
	static var inlineCodeColor: Color { Color(uiColor: inlineCode) }
	static var codeBlockColor: Color { Color(uiColor: codeBlock) }
	static var quoteColor: Color { Color(uiColor: quote) }
	static var quoteBorderColor: Color { Color(uiColor: quoteBorder) }
	static var dividerColor: Color { Color(uiColor: divider) }
	static var listBulletColor: Color { Color(uiColor: listBullet) }
	static var panelColor: Color { Color(uiColor: panel) }
}
