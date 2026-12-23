import Foundation

/// Who may use the web API, and what the config page may show.
public enum WebAccess {
    /// Whether a request may proceed. `/` is the page itself, which holds no data; everything
    /// else needs the token, from this Mac too.
    public static func allows(path: String, apiKey: String?, authorization: String?, token: String) -> Bool {
        if path == "/" { return true }
        guard !token.isEmpty, let given = apiKey ?? authorization.map({ $0.replacingOccurrences(of: "Bearer ", with: "") })
        else { return false }
        let a = Array(given.utf8), b = Array(token.utf8)
        // Compare every byte, so timing does not tell how much of a guess was right.
        return a.count == b.count && zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Settings that are credentials or, like the calendar feed address, contain one.
    static let secrets = [["passphrase"], ["chat_token"], ["claude_api_key"], ["kpi", "api_key"], ["kpi", "db_url"], ["canvas", "ics_url"]]

    /// The config with every secret blanked.
    public static func redacted(_ config: [String: Any]) -> [String: Any] {
        secrets.reduce(config) { value($1, in: $0) == nil ? $0 : setting($1, to: "", in: $0) }
    }

    /// An edited config with the stored secret wherever the edit left one blank or out.
    public static func restored(_ edited: [String: Any], from stored: [String: Any]) -> [String: Any] {
        secrets.reduce(edited) { config, path in
            guard (value(path, in: config) as? String ?? "").isEmpty, let kept = value(path, in: stored) else { return config }
            return setting(path, to: kept, in: config)
        }
    }

    private static func value(_ path: [String], in config: [String: Any]) -> Any? {
        path.count == 1 ? config[path[0]] : (config[path[0]] as? [String: Any]).flatMap { value(Array(path.dropFirst()), in: $0) }
    }

    /// Leaves the config alone if the section the setting belongs to was removed.
    private static func setting(_ path: [String], to new: Any, in config: [String: Any]) -> [String: Any] {
        var config = config
        if path.count == 1 {
            config[path[0]] = new
        } else if let section = config[path[0]] as? [String: Any] {
            config[path[0]] = setting(Array(path.dropFirst()), to: new, in: section)
        }
        return config
    }
}
