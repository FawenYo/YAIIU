import Foundation

enum ServerAddress {
    /// Completes what the user typed into a base URL without a trailing slash.
    ///
    /// Public host names default to HTTPS, with or without a port, so credentials
    /// are never sent in clear text by accident. Local addresses default to HTTP,
    /// which is how a self-hosted Immich listens without a reverse proxy.
    static func normalized(_ input: String) -> String {
        var address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        while address.hasSuffix("/") { address.removeLast() }
        guard !address.isEmpty else { return "" }

        let lowercased = address.lowercased()
        if lowercased.hasPrefix("http://") || lowercased.hasPrefix("https://") { return address }

        let host = URLComponents(string: "http://" + address)?.host ?? address
        return (isLocal(host) ? "http://" : "https://") + address
    }

    private static func isLocal(_ host: String) -> Bool {
        // Single-label names such as "nas" and IP literals never have public certificates.
        guard host.contains("."), !host.contains(":") else { return true }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        let localSuffixes = [".local", ".lan", ".home", ".internal", ".home.arpa"]
        return localSuffixes.contains { host.lowercased().hasSuffix($0) }
    }
}
