import Foundation

/// The running app's user-visible name from its bundle (CFBundleDisplayName,
/// else CFBundleName), so a renamed copy such as FiloBroot2 names itself
/// correctly in windows, alerts and menus.
enum AppName {
    static let current: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let name = info[key] as? String, !name.isEmpty { return name }
        }
        return "FiloBroot"
    }()
}
