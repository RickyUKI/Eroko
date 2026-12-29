import Foundation

public enum AppUpdateHost {
    // LiveContainer sets LC_HOME_PATH at runtime, then loads the guest as Bundle.main.
    // Both its private and shared app layouts require the guest's own LCAppInfo.plist.
    public static let liveContainerURL: URL? = {
        #if os(iOS)
        let hostHome = getenv("LC_HOME_PATH").flatMap { String(validatingCString: $0) }
        return resolveLiveContainerURL(hostHome: hostHome, bundleURL: Bundle.main.bundleURL)
        #else
        return nil
        #endif
    }()

    static func resolveLiveContainerURL(hostHome: String?, bundleURL: URL) -> URL? {
        guard let hostHome, hostHome.hasPrefix("/"), hostHome != "/",
              bundleURL.isFileURL, bundleURL.pathExtension == "app" else { return nil }
        let marker = bundleURL.appendingPathComponent("LCAppInfo.plist")
        guard (try? marker.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }

        // Only the primary host installs updates. An install URL sent to the active
        // guest is intercepted, so request the host UI without an installation payload.
        return URL(string: "livecontainer://livecontainer-launch?bundle-name=ui")
    }
}
