import Foundation

struct DiscoveredBridge: Identifiable, Equatable {
	let id: String
	let name: String
	let host: String
	let port: String
}

/// Discovers pipe-bridge instances advertised via Bonjour (`_pipe-bridge._tcp`).
@MainActor
final class BridgeDiscovery: NSObject, ObservableObject {
	@Published var services: [DiscoveredBridge] = []

	private var browser: NetServiceBrowser?
	private var resolving: [NetService] = []
	private var byName: [String: DiscoveredBridge] = [:]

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
		services = []
	}
}

extension BridgeDiscovery: NetServiceBrowserDelegate, NetServiceDelegate {
	nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
		Task { @MainActor in
			service.delegate = self
			service.resolve(withTimeout: 3)
			self.resolving.append(service)
		}
	}

	nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
		let name = service.name
		Task { @MainActor in
			self.byName.removeValue(forKey: name)
			self.publish()
		}
	}

	nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
		let name = sender.name
		let host = (sender.hostName ?? "").hasSuffix(".") ? String((sender.hostName ?? "").dropLast()) : (sender.hostName ?? "")
		let port = String(sender.port)
		Task { @MainActor in
			guard !host.isEmpty, sender.port > 0 else { return }
			self.byName[name] = DiscoveredBridge(id: name, name: name, host: host, port: port)
			self.publish()
		}
	}

	nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
		// ignore
	}

	private func publish() {
		services = byName.values.sorted { $0.name < $1.name }
	}
}