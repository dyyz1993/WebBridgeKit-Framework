import Foundation

/// Report declarations and grants without prompting or consuming a gesture.
struct BridgeCapabilitySnapshot {
    let manifest: HTMLAppManifest?
    let origin: String?
    let subject: HTMLAppPermissionSubject?
    let pageAllowed: Bool
    let vouchedByHost: Bool
    let nativeAuthorizationProvider: HTMLAppNativeAuthorizationProviding
    let permissionLedger: HTMLAppPermissionLedger

    func dictionary() -> [String: Any] {
        var actions: [String: Any] = [:]
        for action in HTMLAppControlledAction.allCases {
            let supported = WebBridgeHostCapabilityPolicy.nativeActionAllowlist?.contains(action.rawValue) ?? true
            let declaration = origin.flatMap { manifest?.declaration(for: action, origin: $0) }
            let declared = (pageAllowed && declaration != nil && subject != nil) || vouchedByHost
            let requiresGrant = HTMLAppBridgeCapabilityPolicy.isGrantBasedAction(action)
            var appPermission = requiresGrant ? "notDetermined" : "notRequired"
            var systemPermission = "notRequired"
            var scope: String?
            if vouchedByHost && supported {
                appPermission = requiresGrant ? "granted" : "notRequired"
                scope = requiresGrant ? "session" : nil
                if action == .getLocation || action == .audioLevel {
                    systemPermission = nativeAuthorizationProvider.authorizationStatus(
                        for: HTMLAppBridgeCapabilityPolicy.capability(for: action)
                    ).rawValue
                }
            } else if declared && supported && requiresGrant, let declaration, let subject {
                let capability = HTMLAppBridgeCapabilityPolicy.capability(for: action)
                if let grant = permissionLedger.grant(for: subject, capability: capability, actionIdentity: declaration.purposeId),
                   grant.scope == .always {
                    appPermission = "granted"
                    scope = grant.scope.rawValue
                }
                if action == .getLocation || action == .audioLevel {
                    systemPermission = nativeAuthorizationProvider.authorizationStatus(for: capability).rawValue
                }
            } else if !declared || !supported {
                appPermission = "unavailable"
                systemPermission = "unavailable"
            }
            var info: [String: Any] = ["supported": supported, "declared": declared, "appPermission": appPermission,
                                       "systemPermission": systemPermission, "requiresUserGesture": true]
            if let scope { info["grantScope"] = scope }
            actions[action.rawValue] = info
        }
        // Capability-backed media actions (not V2 controlled actions): a page
        // discovers support from this entry instead of sniffing the user agent.
        for action in HTMLAppBridgeCapabilityPolicy.mediaActions {
            let supported = WebBridgeHostCapabilityPolicy.nativeActionAllowlist?.contains(action) ?? true
            let capability = HTMLAppBridgeCapabilityPolicy.capability(for: action, body: [:])
            let declared = (pageAllowed && capability.map { manifest?.capabilities.contains($0) } == true) || vouchedByHost
            var info: [String: Any] = ["supported": supported, "declared": declared, "requiresUserGesture": true]
            if let capability {
                info["capability"] = capability.rawValue
                var appPermission = "unavailable"
                var systemPermission = "unavailable"
                if vouchedByHost && supported {
                    appPermission = "granted"
                    systemPermission = nativeAuthorizationProvider.authorizationStatus(for: capability).rawValue
                } else if declared && supported, let subject {
                    appPermission = permissionLedger.grant(for: subject, capability: capability) != nil
                        ? "granted" : "notDetermined"
                    systemPermission = nativeAuthorizationProvider.authorizationStatus(for: capability).rawValue
                }
                info["appPermission"] = appPermission
                info["systemPermission"] = systemPermission
            }
            if action == WebMediaPickerHandler.action {
                info["protocol"] = "1"
                info["maxCount"] = WebMediaPickerHandler.maximumCount
                info["formats"] = WebImageTranscoder.supportedFormats()
                info["maxDimensionChoices"] = [0, 1280, 1920, 2560]
            }
            if action == WebVideoPickerHandler.action {
                info["protocol"] = "1"
                info["maxCount"] = WebVideoPickerHandler.maximumCount
                info["formats"] = WebVideoFormat.allCases.map(\.rawValue)
                info["presets"] = WebVideoTranscodeOptions.Preset.allCases.map(\.rawValue)
            }
            if action == WebCaptureHandler.action {
                info["protocol"] = "1"
                // `webp` is listed only when the host adopted the encoder.
                info["formats"] = WebCaptureHandler.availableFormats()
                info["maxDimensionChoices"] = WebCaptureHandler.maxDimensionChoices.sorted()
                info["defaultFormat"] = WebCaptureHandler.defaultFormat.rawValue
                info["annotates"] = true
                // Build 186+: the editor also returns typed notes and the
                // composed "notes under the picture" variant (see
                // docs/api/capture-screenshot-v1.md). Older hosts omit this.
                info["notes"] = WebCaptureHandler.annotatedEditor != nil
                info["notesModes"] = WebCaptureNotesMode.allCases.map(\.rawValue)
            }
            actions[action] = info
        }
        return ["schemaVersion": "1", "actions": actions]
    }
}
