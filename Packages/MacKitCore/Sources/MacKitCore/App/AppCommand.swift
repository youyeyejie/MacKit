import Foundation

enum AppCommand: String {
    case clean, wallpaper, bongo

    init?(url: URL) {
        guard url.scheme?.lowercased() == "mackit",
            let host = url.host?.lowercased(), let command = Self(rawValue: host),
            url.user == nil, url.password == nil, url.port == nil,
            url.query == nil, url.fragment == nil,
            url.path.isEmpty || url.path == "/"
        else { return nil }
        self = command
    }
}
