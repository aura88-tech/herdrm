import Foundation
import Observation

/// Looks for a newer build on the host the phone already connects to.
///
/// `scripts/codemagic-deploy.sh` publishes each build to `~/herdrm-ota` on the herdr
/// machine, served over the tailnet (`tailscale serve --https=10050`): the `.ipa`, a
/// `manifest.plist` and `latest.json`. The phone asks each saved host for `latest.json`;
/// a higher build number shows a banner that opens the over-the-air install. Off the
/// tailnet the request just fails and nothing shows.
@MainActor
@Observable
final class MobileUpdateChecker {
    struct Available: Equatable {
        let build: Int
        let version: String
        /// `itms-services://…`, which iOS opens as an install prompt.
        let installURL: URL
    }

    static let port = 10050

    private(set) var available: Available?
    @ObservationIgnored private var checking = false

    private struct Feed: Decodable {
        let build: Int
        let version: String
        let manifest: String
    }

    var installedBuild: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    }

    func check(hosts: [String]) async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        var seen = Set<String>()
        for host in hosts where !host.isEmpty && seen.insert(host).inserted {
            if let found = await fetch(host: host) {
                available = found.build > installedBuild ? found : nil
                return
            }
        }
    }

    private func fetch(host: String) async -> Available? {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.port = Self.port
        parts.path = "/latest.json"
        guard let url = parts.url else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let feed = try? JSONDecoder().decode(Feed.self, from: data),
              // Only a manifest from the same host the feed came from.
              let manifest = URL(string: feed.manifest), manifest.scheme == "https",
              manifest.host == host,
              var install = URLComponents(string: "itms-services://")
        else { return nil }
        install.queryItems = [
            URLQueryItem(name: "action", value: "download-manifest"),
            URLQueryItem(name: "url", value: manifest.absoluteString),
        ]
        guard let installURL = install.url else { return nil }
        return Available(build: feed.build, version: feed.version, installURL: installURL)
    }
}
