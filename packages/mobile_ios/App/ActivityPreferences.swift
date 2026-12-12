import Foundation

/// Device-local shortcuts. Store only stable identities, never names, credentials or artwork.
struct CompanionShortcuts: Codable, Equatable {
    static let key = "chatList.companionShortcuts"
    var favorite: CompanionIdentity?
    var pins: [CompanionIdentity] = []
    var showOnPhone = false

    var ordered: [CompanionIdentity] { [favorite].compactMap { $0 } + pins }
    var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    static func read(_ data: Data) -> Self {
        (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    mutating func toggleFavorite(_ id: CompanionIdentity) {
        favorite = favorite == id ? nil : id
        pins.removeAll { $0 == id }
    }

    mutating func togglePin(_ id: CompanionIdentity) {
        guard favorite != id else { return }
        if pins.contains(id) { pins.removeAll { $0 == id } }
        else if pins.count < 2 { pins.append(id) }
    }
}
