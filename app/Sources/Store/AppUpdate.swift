#if os(iOS)
import Foundation

struct AppUpdate {
    private static let lookupURL = URL(string: "https://itunes.apple.com/lookup?bundleId=dev.gustaf.fleet")!

    let version: String
    let storeURL: URL

    static func available() async -> AppUpdate? {
        #if DEBUG
        return nil
        #else
        let request = URLRequest(url: lookupURL, cachePolicy: .reloadIgnoringLocalCacheData)
        guard let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let latest = try? JSONDecoder().decode(Lookup.self, from: data).results.first,
              latest.version.compare(current, options: .numeric) == .orderedDescending
        else { return nil }

        return AppUpdate(version: latest.version, storeURL: latest.trackViewUrl)
        #endif
    }

    private struct Lookup: Decodable {
        let results: [Listing]

        struct Listing: Decodable {
            let version: String
            let trackViewUrl: URL
        }
    }
}
#endif
