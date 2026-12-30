import Foundation

/// A PhotoKit local identifier in its smallest lossless form. Nearly all of them read
/// `<UUID>/L0/001`; as strings they cost 80 heap bytes each, megabytes in a large library.
enum PhotoIdentifierKey {
    case compact(UUID)
    case verbatim(String)

    private static let suffix = "/L0/001"

    init(_ identifier: String) {
        if let uuid = Self.parse(identifier) {
            self = .compact(uuid)
        } else {
            self = .verbatim(identifier)
        }
    }

    var identifier: String {
        switch self {
        case .compact(let uuid): uuid.uuidString + Self.suffix
        case .verbatim(let identifier): identifier
        }
    }

    /// Accepts only the spelling `identifier` reproduces, so no two strings share a key.
    private static func parse(_ identifier: String) -> UUID? {
        var identifier = identifier
        return identifier.withUTF8 { text in
            guard text.count == 36 + suffix.utf8.count,
                  text[36...].elementsEqual(suffix.utf8) else { return nil }
            var uuid = UUID_NULL
            let isValid = withUnsafeMutableBytes(of: &uuid) { bytes in
                var digits = 0
                for position in 0..<36 {
                    let character = text[position]
                    if position == 8 || position == 13 || position == 18 || position == 23 {
                        guard character == UInt8(ascii: "-") else { return false }
                        continue
                    }
                    let value: UInt8
                    switch character {
                    case UInt8(ascii: "0")...UInt8(ascii: "9"): value = character - UInt8(ascii: "0")
                    case UInt8(ascii: "A")...UInt8(ascii: "F"): value = character - UInt8(ascii: "A") + 10
                    default: return false
                    }
                    bytes[digits / 2] = bytes[digits / 2] << 4 | value
                    digits += 1
                }
                return true
            }
            return isValid ? UUID(uuid: uuid) : nil
        }
    }
}

/// Sync status by local identifier.
struct PhotoStatusTable: Equatable {
    private var compact: [UUID: PhotoSyncStatus] = [:]
    private var verbatim: [String: PhotoSyncStatus] = [:]

    var count: Int { compact.count + verbatim.count }

    subscript(key: PhotoIdentifierKey) -> PhotoSyncStatus? {
        get {
            switch key {
            case .compact(let uuid): compact[uuid]
            case .verbatim(let identifier): verbatim[identifier]
            }
        }
        set {
            switch key {
            case .compact(let uuid): compact[uuid] = newValue
            case .verbatim(let identifier): verbatim[identifier] = newValue
            }
        }
    }

    subscript(identifier: String) -> PhotoSyncStatus? {
        get { self[PhotoIdentifierKey(identifier)] }
        set { self[PhotoIdentifierKey(identifier)] = newValue }
    }

    mutating func merge(_ updates: [String: PhotoSyncStatus]) {
        for (identifier, status) in updates { self[identifier] = status }
    }
}

/// Local identifiers in display order. Elements are built on access; use `key(at:)`
/// for lookups that do not need the string.
struct PhotoIdentifierList: RandomAccessCollection {
    private var uuids: [UUID] = []
    /// Identifiers with no compact form, by position; `uuids` holds a filler there.
    private var verbatim: [Int: String] = [:]

    init() {}

    init(_ identifiers: some Sequence<String>) {
        for identifier in identifiers { append(identifier) }
    }

    var startIndex: Int { 0 }
    var endIndex: Int { uuids.count }

    subscript(position: Int) -> String { key(at: position).identifier }

    func key(at position: Int) -> PhotoIdentifierKey {
        if !verbatim.isEmpty, let identifier = verbatim[position] { return .verbatim(identifier) }
        return .compact(uuids[position])
    }

    func firstIndex(of identifier: String) -> Int? {
        switch PhotoIdentifierKey(identifier) {
        case .compact(let uuid):
            uuids.indices.first { uuids[$0] == uuid && verbatim[$0] == nil }
        case .verbatim(let identifier):
            verbatim.first { $0.value == identifier }?.key
        }
    }

    mutating func reserveCapacity(_ capacity: Int) {
        uuids.reserveCapacity(capacity)
    }

    mutating func append(_ identifier: String) {
        append(PhotoIdentifierKey(identifier))
    }

    mutating func append(_ key: PhotoIdentifierKey) {
        switch key {
        case .compact(let uuid):
            uuids.append(uuid)
        case .verbatim(let identifier):
            verbatim[uuids.count] = identifier
            uuids.append(UUID(uuid: UUID_NULL))
        }
    }
}

/// Photos added to and removed from the library between two fetches.
struct PhotoOrderChange {
    /// Positions before the change.
    let removed: IndexSet
    /// By position after the change.
    let inserted: [Int: (identifier: String, creationDate: Date)]

    func applied(to identifiers: PhotoIdentifierList, _ creationDates: [Date]) -> (PhotoIdentifierList, [Date]) {
        let count = identifiers.count - removed.count + inserted.count
        var newIdentifiers = PhotoIdentifierList()
        var newDates: [Date] = []
        newIdentifiers.reserveCapacity(count)
        newDates.reserveCapacity(count)
        var kept = identifiers.indices.lazy.filter { !removed.contains($0) }.makeIterator()
        for position in 0..<max(0, count) {
            if let photo = inserted[position] {
                newIdentifiers.append(photo.identifier)
                newDates.append(photo.creationDate)
            } else if let index = kept.next() {
                newIdentifiers.append(identifiers.key(at: index))
                newDates.append(creationDates[index])
            }
        }
        return (newIdentifiers, newDates)
    }
}
