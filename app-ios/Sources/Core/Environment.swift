import Foundation

enum AppEnvironment {
    static var apiURL: URL {
        guard let url = URL(string: setting("API_URL")),
              let scheme = url.scheme, ["http", "https"].contains(scheme),
              url.host != nil else {
            fatalError("API_URL is not an http(s) URL. Run env-manager gen --local or bun run env:ios.")
        }
        return url
    }

    static var ownerToken: String {
        let token = setting("OWNER_TOKEN")
        if token.isEmpty {
            fatalError("Missing OWNER_TOKEN. Run bun run env:ios before a Release build.")
        }
        return token
    }

    static var procrastimateProjectID: String? {
        let value = setting("PROCRASTIMATE_PROJECT_ID")
        return value.isEmpty ? nil : value
    }

    static var sentryDSN: String? {
        let value = setting("SENTRY_DSN_IOS")
        return value.isEmpty ? nil : value
    }

    static func mediaURL(forKey key: String) -> URL {
        var url = apiURL.appending(path: "api/media")
        for component in key.split(separator: "/") {
            url = url.appending(path: String(component))
        }
        return url
    }

    private static func setting(_ key: String) -> String {
        ((Bundle.main.object(forInfoDictionaryKey: key) as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
