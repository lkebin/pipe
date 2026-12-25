import Foundation
import Darwin

struct DiscoveredBridge: Identifiable, Equatable {
	let id: String
	let name: String
	let host: String
	let port: String
}

/// Discovers pipe-bridge instances advertised via Bonjour (`_pipe-bridge._tcp`)
/// and resolves them to a LAN IPv4 address (preferred over the `.local` name).
@MainActor
final class BridgeDiscovery: NSObject, ObservableObject {
	@Published var services: [DiscoveredBridge] = []

	private var browser: NetServiceBrowser?
	private var resolving: [NetService] = []
	private var byName: [String: DiscoveredBridge] = [:]
	private var removalTasks: [String: Task<Void, Never>] = [:]

	func start() {
		stop()
		let b = NetServiceBrowser()
		b.delegate = self
		b.searchForServices(ofType: "_pipe-bridge._tcp.", inDomain: "local.")
		browser = b
	}

	func stop() {
		browser?.stop()
		browser = nil
		resolving.forEach { $0.stop() }
		resolving = []
		byName = [:]
		removalTasks.values.forEach { $0.cancel() }
		removalTasks = [:]
		services = []
	}
}

extension BridgeDiscovery: NetServiceBrowserDelegate, NetServiceDelegate {
	nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
		Task { @MainActor in
			// Re-appeared (e.g. bridge re-registration): cancel pending removal.
			guard self.browser != nil else { return }
			self.removalTasks[service.name]?.cancel()
			self.removalTasks[service.name] = nil
			service.delegate = self
			service.resolve(withTimeout: 3)
			self.resolving.append(service)
		}
	}

	nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
		let name = service.name
		Task { @MainActor in
			guard self.byName[name] != nil else { return }
			// The bridge re-registers every 15s (brief goodbye+announce). Delay the
			// removal a few seconds so the list doesn't flicker.
			self.removalTasks[name]?.cancel()
			self.removalTasks[name] = Task { @MainActor in
				try? await Task.sleep(nanoseconds: 3_000_000_000)
				guard !Task.isCancelled else { return }
				self.byName.removeValue(forKey: name)
				self.removalTasks[name] = nil
				self.publish()
			}
		}
	}

	nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
		let name = sender.name
		let port = String(sender.port)
		let hostName = (sender.hostName ?? "").hasSuffix(".") ? String((sender.hostName ?? "").dropLast()) : (sender.hostName ?? "")
		let ip = Self.bestIPv4(from: sender.addresses) ?? hostName
		Task { @MainActor in
			self.resolving.removeAll { $0 === sender }
			guard !ip.isEmpty, sender.port > 0 else { return }
			self.byName[name] = DiscoveredBridge(id: name, name: name, host: ip, port: port)
			self.publish()
		}
	}

	nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
		Task { @MainActor in
			self.resolving.removeAll { $0 === sender }
		}
	}

	/// Best non-link-local IPv4 from the resolved addresses (private ranges preferred).
	private nonisolated static func bestIPv4(from addresses: [Data]?) -> String? {
		guard let addresses else { return nil }
		var candidates: [String] = []
		for data in addresses {
			let ip: String? = data.withUnsafeBytes { raw -> String? in
				guard let base = raw.baseAddress else { return nil }
				let family = base.assumingMemoryBound(to: sockaddr.self).pointee.sa_family
				guard family == sa_family_t(AF_INET) else { return nil }
				let addr = base.assumingMemoryBound(to: sockaddr_in.self).pointee
				var sin = addr.sin_addr
				var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
				guard inet_ntop(AF_INET, &sin, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
				return String(cString: buf)
			}
			if let ip, !ip.hasPrefix("169.254."), ip != "0.0.0.0" {
				candidates.append(ip)
			}
		}
		guard !candidates.isEmpty else { return nil }
		// Prefer RFC1918 addresses: 192.168.x.x > 10.x.x.x > 172.16-31.x.x
		if let ip = candidates.first(where: { $0.hasPrefix("192.168.") }) { return ip }
		if let ip = candidates.first(where: { $0.hasPrefix("10.") }) { return ip }
		if let ip = candidates.first(where: { $0.hasPrefix("172.") }) { return ip }
		return candidates.first
	}

	private func publish() {
		services = byName.values.sorted { $0.name < $1.name }
	}
}