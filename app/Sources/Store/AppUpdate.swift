#if os(iOS)
import Foundation

struct AppUpdate {
    let version: String
    let url: URL

    static func available() async -> AppUpdate? {
        #if DEBUG
        return nil
        #else
        let request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData)
        guard let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let latest = try? latest(in: data),
              latest.version.compare(current, options: .numeric) == .orderedDescending
        else { return nil }

        return latest
        #endif
    }

    // The App Store rejects an app that contains "itms-services", so only the release's own IPA is built with AD_HOC.
    #if AD_HOC
    private static let source = URL(string: "https://github.com/gustaferiksson/fleet/releases/latest/download/Fleet.plist")!

    private static func latest(in data: Data) throws -> AppUpdate? {
        try PropertyListDecoder().decode(Manifest.self, from: data).items.first.map {
            AppUpdate(version: $0.metadata.version, url: URL(string: "itms-services://?action=download-manifest&url=\(source.absoluteString)")!)
        }
    }

    private struct Manifest: Decodable {
        let items: [Item]

        struct Item: Decodable {
            let metadata: Metadata
        }

        struct Metadata: Decodable {
            let version: String

            enum CodingKeys: String, CodingKey {
                case version = "bundle-version"
            }
        }
    }
    #else
    private static let source = URL(string: "https://itunes.apple.com/lookup?bundleId=dev.gustaf.fleet")!

    private static func latest(in data: Data) throws -> AppUpdate? {
        try JSONDecoder().decode(Lookup.self, from: data).results.first.map { AppUpdate(version: $0.version, url: $0.trackViewUrl) }
    }

    private struct Lookup: Decodable {
        let results: [Listing]

        struct Listing: Decodable {
            let version: String
            let trackViewUrl: URL
        }
    }
    #endif
}
#endif
