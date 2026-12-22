// Finds rooms hosted by EchoSync on other Macs, and announces this Mac's own (Bonjour).

import Foundation

@MainActor
final class RoomFinder: NSObject, ObservableObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    struct Room: Identifiable, Equatable { var name: String; var address: String; var id: String { name } }
    static let type = "_speaker-room._tcp."

    @Published private(set) var rooms: [Room] = []

    private var browser: NetServiceBrowser?
    private var found: [NetService] = []

    func start() {
        guard browser == nil else { return }
        let b = NetServiceBrowser()
        b.delegate = self
        b.searchForServices(ofType: Self.type, inDomain: "local.")
        browser = b
    }

    func stop() {
        browser?.stop()
        browser = nil
        found.forEach { $0.stop() }
        (found, rooms) = ([], [])
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        found.append(service)
        service.delegate = self
        service.resolve(withTimeout: 10)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        found.removeAll { $0.name == service.name }
        rooms.removeAll { $0.name == service.name }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let host = sender.hostName else { return }
        let room = Room(name: sender.name, address: "\(host.hasSuffix(".") ? String(host.dropLast()) : host):\(sender.port)")
        rooms = (rooms.filter { $0.name != room.name } + [room]).sorted { $0.name < $1.name }
    }
}
