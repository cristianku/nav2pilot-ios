import Foundation

public struct AppStoreUpdate: Equatable {
    public let version: String
    public let url: URL

    public static func check(
        http: HttpClient,
        bundleID: String,
        storefront: String,
        installedVersion: String,
        systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) async -> AppStoreUpdate? {
        // StoreKit supplies an ISO alpha-3 country code; Apple's lookup takes alpha-2.
        guard let country = Locale(identifier: "und-\(storefront)").region?.identifier,
              country.utf8.count == 2,
              let installed = versionNumbers(installedVersion) else { return nil }
        var lookup = URLComponents()
        lookup.scheme = "https"
        lookup.host = "itunes.apple.com"
        lookup.path = "/lookup"
        lookup.queryItems = [
            URLQueryItem(name: "bundleId", value: bundleID),
            URLQueryItem(name: "country", value: country.lowercased()),
        ]
        guard let url = lookup.url else { return nil }
        let request = HttpRequest(method: "GET", url: url.absoluteString, followRedirects: false, timeoutSeconds: 8)
        guard let response = try? await http.execute(request), response.code == 200,
              let payload = try? JSONDecoder().decode(Lookup.self, from: Data(response.body.utf8)),
              let app = payload.results.first(where: { $0.bundleId == bundleID }),
              let available = versionNumbers(app.version), installed.lexicographicallyPrecedes(available),
              let minimumOS = versionNumbers(app.minimumOsVersion),
              ![systemVersion.majorVersion, systemVersion.minorVersion, systemVersion.patchVersion]
                  .lexicographicallyPrecedes(minimumOS),
              app.trackId > 0,
              let page = URL(string: "https://apps.apple.com/app/id\(app.trackId)") else { return nil }
        return AppStoreUpdate(version: app.version, url: page)
    }

    private static func versionNumbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let numbers = parts.compactMap { Int($0) }
        guard numbers.count == parts.count else { return nil }
        return numbers + Array(repeating: 0, count: 3 - numbers.count)
    }

    private struct Lookup: Decodable {
        let results: [Listing]
    }

    private struct Listing: Decodable {
        let bundleId: String
        let version: String
        let minimumOsVersion: String
        let trackId: Int
    }
}
