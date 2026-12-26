#if os(iOS)
import Foundation

struct AppUpdate {
    private static let manifestURL = URL(string: "https://github.com/gustaferiksson/fleet/releases/latest/download/Fleet.plist")!
    static let installURL = URL(string: "itms-services://?action=download-manifest&url=\(manifestURL.absoluteString)")!

    let version: String

    static func available() async -> AppUpdate? {
        #if DEBUG
        return nil
        #else
        let request = URLRequest(url: manifestURL, cachePolicy: .reloadIgnoringLocalCacheData)
        guard let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let manifest = try? PropertyListDecoder().decode(Manifest.self, from: data),
              let latest = manifest.items.first?.metadata.version,
              latest.compare(current, options: .numeric) == .orderedDescending
        else { return nil }

        return AppUpdate(version: latest)
        #endif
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
}
#endif
