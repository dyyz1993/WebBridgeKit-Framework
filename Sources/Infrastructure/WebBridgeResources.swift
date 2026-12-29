import Foundation

/// The bridge script and the Lucide asset catalog ship together.
enum WebBridgeResources {
    private final class BundleToken {}

    static let bundle: Bundle = {
        #if SWIFT_PACKAGE
        return .module
        #else
        return resourceBundle(framework: Bundle(for: BundleToken.self), host: .main)
        #endif
    }()

    static func resourceBundle(framework: Bundle, host: Bundle) -> Bundle {
        // CocoaPods can place the named bundle in the framework or in the host.
        for parent in [framework, host] {
            if let url = parent.url(forResource: "WebBridgeKitResources", withExtension: "bundle"),
               let nested = Bundle(url: url) {
                return nested
            }
        }
        // XcodeGen copies the resources directly into the SDK framework.
        return framework
    }

    static func bridgeScript(in bundle: Bundle = bundle) -> String? {
        guard let url = bundle.url(forResource: "WebBridge", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8),
              !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return script
    }
}
