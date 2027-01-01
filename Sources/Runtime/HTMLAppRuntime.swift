//
//  HTMLAppRuntime.swift
//  WebBridgeKit
//
//  Trust, permission, and capability-gateway primitives for managed HTML apps.
//

import Foundation

public protocol HTMLAppRuntimeStorage: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
}

/// Optional extension for storage backends that can surface persistence errors.
/// Runtime registries use it when available so in-memory state is not advanced
/// after a failed durable write.
public protocol HTMLAppThrowingRuntimeStorage: HTMLAppRuntimeStorage {
    func setThrowing(_ data: Data?, forKey key: String) throws
}

private extension HTMLAppRuntimeStorage {
    func persist(_ data: Data?, forKey key: String) throws {
        if let throwingStorage = self as? HTMLAppThrowingRuntimeStorage {
            try throwingStorage.setThrowing(data, forKey: key)
        } else {
            set(data, forKey: key)
        }
    }
}

public final class HTMLAppUserDefaultsStorage: HTMLAppRuntimeStorage {
    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public func data(forKey key: String) -> Data? {
        userDefaults.data(forKey: key)
    }

    public func set(_ data: Data?, forKey key: String) {
        userDefaults.set(data, forKey: key)
    }
}

public struct HTMLAppTrustPolicy {
    public let requiresSignature: Bool
    private let signatureVerifier: ((HTMLAppManifest) -> Bool)?

    public static let development = HTMLAppTrustPolicy(requiresSignature: false)

    public init(requiresSignature: Bool, signatureVerifier: ((HTMLAppManifest) -> Bool)? = nil) {
        self.requiresSignature = requiresSignature
        self.signatureVerifier = signatureVerifier
    }

    public static func managed(
        signatureVerifier: @escaping (HTMLAppManifest) -> Bool
    ) -> HTMLAppTrustPolicy {
        HTMLAppTrustPolicy(requiresSignature: true, signatureVerifier: signatureVerifier)
    }

    fileprivate func accepts(_ manifest: HTMLAppManifest) -> Bool {
        guard requiresSignature else { return true }
        return signatureVerifier?(manifest) ?? false
    }
}

public enum HTMLAppTrustRegistryError: Error, Equatable, LocalizedError {
    case invalidManifest([HTMLAppManifestError])
    case signatureVerificationFailed(appID: String)
    case persistenceFailed

    public var errorDescription: String? {
        switch self {
        case .invalidManifest(let errors):
            return "Invalid HTML app manifest: \(errors.map { $0.localizedDescription }.joined(separator: ", "))"
        case .signatureVerificationFailed(let appID):
            return "HTML app manifest signature verification failed: \(appID)"
        case .persistenceFailed:
            return "Unable to persist HTML app runtime state"
        }
    }
}

public final class HTMLAppTrustRegistry {
    private let storage: HTMLAppRuntimeStorage
    private let storageKey: String
    private let lock = NSLock()
    private var manifests: [String: HTMLAppManifest]

    public init(
        storage: HTMLAppRuntimeStorage = HTMLAppUserDefaultsStorage(),
        storageKey: String = "com.webbridgekit.html-app-runtime.manifests"
    ) {
        self.storage = storage
        self.storageKey = storageKey
        manifests = Self.load(storage: storage, key: storageKey)
    }

    public func register(
        _ manifest: HTMLAppManifest,
        trustPolicy: HTMLAppTrustPolicy = .development
    ) throws {
        let validation = manifest.validate(requiringSignature: trustPolicy.requiresSignature)
        guard validation.isValid else {
            if case .invalid(let errors) = validation {
                throw HTMLAppTrustRegistryError.invalidManifest(errors)
            }
            throw HTMLAppTrustRegistryError.persistenceFailed
        }
        guard trustPolicy.accepts(manifest) else {
            throw HTMLAppTrustRegistryError.signatureVerificationFailed(appID: manifest.appID)
        }

        lock.lock()
        defer { lock.unlock() }
        var proposed = manifests
        proposed[manifest.appID] = manifest
        try persistLocked(proposed)
        manifests = proposed
    }

    public func manifest(for appID: String) -> HTMLAppManifest? {
        lock.lock()
        defer { lock.unlock() }
        return manifests[appID]
    }

    public func registeredManifests() -> [HTMLAppManifest] {
        lock.lock()
        defer { lock.unlock() }
        return manifests.values.sorted { $0.appID < $1.appID }
    }

    /// Resolves a stored URL (e.g. a favorite) back to the registered HTML app
    /// whose signed entry URL it is. Matching ignores query and fragment — a
    /// favorite saved with launch parameters still routes back into its app.
    public func registeredApp(matching url: URL) -> HTMLAppManifest? {
        func originAndPath(_ value: String) -> String? {
            guard let parsed = URL(string: value),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let host = parsed.host?.lowercased() else { return nil }
            let port = parsed.port.map { ":\($0)" } ?? ""
            let path = parsed.path.hasSuffix("/") ? String(parsed.path.dropLast()) : parsed.path
            return "\(scheme)://\(host)\(port)\(path)"
        }
        guard let target = originAndPath(url.absoluteString) else { return nil }
        return registeredManifests().first { manifest in
            originAndPath(manifest.startURL) == target
        }
    }

    public func unregister(appID: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var proposed = manifests
        proposed.removeValue(forKey: appID)
        try persistLocked(proposed)
        manifests = proposed
    }

    public func replaceAll(
        _ replacement: [HTMLAppManifest],
        trustPolicy: HTMLAppTrustPolicy = .development
    ) throws {
        for manifest in replacement {
            let validation = manifest.validate(requiringSignature: trustPolicy.requiresSignature)
            guard validation.isValid else {
                if case .invalid(let errors) = validation {
                    throw HTMLAppTrustRegistryError.invalidManifest(errors)
                }
                throw HTMLAppTrustRegistryError.persistenceFailed
            }
            guard trustPolicy.accepts(manifest) else {
                throw HTMLAppTrustRegistryError.signatureVerificationFailed(appID: manifest.appID)
            }
        }
        let proposed = Dictionary(uniqueKeysWithValues: replacement.map { ($0.appID, $0) })
        lock.lock()
        defer { lock.unlock() }
        try persistLocked(proposed)
        manifests = proposed
    }

    private func persistLocked(_ proposed: [String: HTMLAppManifest]) throws {
        do {
            try storage.persist(try JSONEncoder().encode(proposed), forKey: storageKey)
        } catch {
            throw HTMLAppTrustRegistryError.persistenceFailed
        }
    }

    private static func load(storage: HTMLAppRuntimeStorage, key: String) -> [String: HTMLAppManifest] {
        guard let data = storage.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: HTMLAppManifest].self, from: data)) ?? [:]
    }
}

/// The identity a permission grant is bound to. Grants never carry over when
/// any component changes: switching or removing a gateway, moving the app to a
/// different origin, or re-signing under another key all produce a different
/// subject and therefore cannot reuse an existing grant.
public struct HTMLAppPermissionSubject: Codable, Equatable, Hashable, Sendable {
    public let gatewayIdentity: String
    public let appID: String
    public let origin: String

    public init(gatewayIdentity: String, appID: String, origin: String) {
        self.gatewayIdentity = gatewayIdentity
        self.appID = appID
        self.origin = origin
    }

    /// True when the subject carries the full identity. Legacy persisted grants
    /// decoded without gateway/origin components fail this check and are pruned.
    public var isFullyIdentified: Bool {
        !gatewayIdentity.isEmpty && !appID.isEmpty && !origin.isEmpty
    }

    func storageKey(capability: HTMLAppCapability, actionIdentity: String? = nil) -> String {
        let base = "\(gatewayIdentity)|\(appID)|\(origin)|\(capability.rawValue)"
        return actionIdentity.map { "\(base)|action:\($0)" } ?? base
    }
}

public struct HTMLAppPermissionGrant: Codable, Equatable, Sendable {
    public let subject: HTMLAppPermissionSubject
    public let capability: HTMLAppCapability
    public let scope: HTMLAppPermissionScope
    public let grantedAt: Date
    public let actionIdentity: String?

    public var appID: String { subject.appID }
    public var gatewayIdentity: String { subject.gatewayIdentity }
    public var origin: String { subject.origin }

    public init(
        subject: HTMLAppPermissionSubject,
        capability: HTMLAppCapability,
        scope: HTMLAppPermissionScope,
        actionIdentity: String? = nil,
        grantedAt: Date = Date()
    ) {
        self.subject = subject
        self.capability = capability
        self.scope = scope
        self.actionIdentity = actionIdentity
        self.grantedAt = grantedAt
    }

    private enum CodingKeys: String, CodingKey {
        case subject
        case appID = "appID"
        case capability
        case scope
        case grantedAt
        case actionIdentity
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let subject = try values.decodeIfPresent(HTMLAppPermissionSubject.self, forKey: .subject) {
            self.subject = subject
        } else {
            // Legacy grant persisted before gateway/origin identity existed.
            self.subject = HTMLAppPermissionSubject(
                gatewayIdentity: "",
                appID: try values.decode(String.self, forKey: .appID),
                origin: ""
            )
        }
        capability = try values.decode(HTMLAppCapability.self, forKey: .capability)
        scope = try values.decode(HTMLAppPermissionScope.self, forKey: .scope)
        grantedAt = try values.decode(Date.self, forKey: .grantedAt)
        actionIdentity = try values.decodeIfPresent(String.self, forKey: .actionIdentity)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(subject, forKey: .subject)
        try container.encode(capability, forKey: .capability)
        try container.encode(scope, forKey: .scope)
        try container.encode(grantedAt, forKey: .grantedAt)
        try container.encodeIfPresent(actionIdentity, forKey: .actionIdentity)
    }
}

public struct HTMLAppPermissionRevocation: Equatable, Sendable {
    public let appID: String
    public let origin: String
    public let capability: HTMLAppCapability

    public init(appID: String, origin: String, capability: HTMLAppCapability) {
        self.appID = appID
        self.origin = origin
        self.capability = capability
    }
}

public enum HTMLAppPermissionRevocationNotification {
    public static let payloadKey = "revocation"
}

public final class HTMLAppPermissionLedger {
    public static let shared = HTMLAppPermissionLedger()

    private let storage: HTMLAppRuntimeStorage
    private let storageKey: String
    private let lock = NSLock()
    private var persistentGrants: [String: HTMLAppPermissionGrant]
    private var sessionGrants: [String: HTMLAppPermissionGrant] = [:]

    public init(
        storage: HTMLAppRuntimeStorage = HTMLAppUserDefaultsStorage(),
        storageKey: String = "com.webbridgekit.html-app-runtime.permission-grants"
    ) {
        self.storage = storage
        self.storageKey = storageKey
        let loaded = Self.load(storage: storage, key: storageKey)
        // Grants without full gateway/app/origin identity must not survive an
        // upgrade: they cannot be attributed to a trustable app identity.
        persistentGrants = loaded.filter { $0.value.subject.isFullyIdentified }
    }

    @discardableResult
    public func grant(
        subject: HTMLAppPermissionSubject,
        capability: HTMLAppCapability,
        scope: HTMLAppPermissionScope,
        actionIdentity: String? = nil,
        grantedAt: Date = Date()
    ) -> HTMLAppPermissionGrant {
        let grant = HTMLAppPermissionGrant(
            subject: subject,
            capability: capability,
            scope: scope,
            actionIdentity: actionIdentity,
            grantedAt: grantedAt
        )
        let key = subject.storageKey(capability: capability, actionIdentity: actionIdentity)

        lock.lock()
        defer { lock.unlock() }
        switch scope {
        case .once:
            break
        case .appSession:
            persistentGrants.removeValue(forKey: key)
            sessionGrants[key] = grant
            persistLocked()
        case .always:
            sessionGrants.removeValue(forKey: key)
            persistentGrants[key] = grant
            persistLocked()
        }
        return grant
    }

    public func grant(
        for subject: HTMLAppPermissionSubject,
        capability: HTMLAppCapability,
        actionIdentity: String? = nil
    ) -> HTMLAppPermissionGrant? {
        let key = subject.storageKey(capability: capability, actionIdentity: actionIdentity)
        lock.lock()
        defer { lock.unlock() }
        return sessionGrants[key] ?? persistentGrants[key]
    }

    public func grants(for subject: HTMLAppPermissionSubject) -> [HTMLAppPermissionGrant] {
        lock.lock()
        defer { lock.unlock() }
        return (Array(sessionGrants.values) + Array(persistentGrants.values))
            .filter { $0.subject == subject }
            .sorted { $0.capability.rawValue < $1.capability.rawValue }
    }

    public func grants(for appID: String) -> [HTMLAppPermissionGrant] {
        lock.lock()
        defer { lock.unlock() }
        return (Array(sessionGrants.values) + Array(persistentGrants.values))
            .filter { $0.subject.appID == appID }
            .sorted { $0.capability.rawValue < $1.capability.rawValue }
    }

    public func allGrants() -> [HTMLAppPermissionGrant] {
        lock.lock()
        defer { lock.unlock() }
        return (Array(sessionGrants.values) + Array(persistentGrants.values))
            .sorted { $0.subject.storageKey(capability: $0.capability, actionIdentity: $0.actionIdentity) < $1.subject.storageKey(capability: $1.capability, actionIdentity: $1.actionIdentity) }
    }

    // Compatibility helpers for hosts/tests that have not yet supplied a
    // gateway identity. New integrations should always use HTMLAppPermissionSubject.
    @discardableResult
    public func grant(
        appID: String,
        origin: String,
        capability: HTMLAppCapability,
        scope: HTMLAppPermissionScope,
        grantedAt: Date = Date()
    ) -> HTMLAppPermissionGrant {
        grant(
            subject: HTMLAppPermissionSubject(gatewayIdentity: "test-gateway", appID: appID, origin: origin),
            capability: capability,
            scope: scope,
            grantedAt: grantedAt
        )
    }

    public func grant(
        for appID: String,
        origin: String,
        capability: HTMLAppCapability
    ) -> HTMLAppPermissionGrant? {
        grant(
            for: HTMLAppPermissionSubject(gatewayIdentity: "test-gateway", appID: appID, origin: origin),
            capability: capability
        )
    }

    public func revoke(appID: String, origin: String, capability: HTMLAppCapability) {
        // 调用方（网页授权管理页）只知道 appID/origin/capability 三元组；
        // gatewayIdentity 可能是 local-trust、已配置网关或 test-gateway——
        // 按三元组匹配删除，不要猜身份拼 key（2026-08-23 实证：硬编码
        // "test-gateway" 导致本地信任授权的撤销静默无效）。
        lock.lock()
        let matches: (HTMLAppPermissionGrant) -> Bool = { grant in
            grant.subject.appID == appID
                && grant.subject.origin == origin
                && grant.capability == capability
        }
        let before = sessionGrants.count + persistentGrants.count
        sessionGrants = sessionGrants.filter { !matches($0.value) }
        persistentGrants = persistentGrants.filter { !matches($0.value) }
        let removed = before - (sessionGrants.count + persistentGrants.count)
        persistLocked()
        lock.unlock()

        guard removed > 0 else { return }
        postRevocation(HTMLAppPermissionRevocation(
            appID: appID,
            origin: origin,
            capability: capability
        ))
    }

    public func replaceAll(_ grants: [HTMLAppPermissionGrant]) throws {
        var proposedPersistent: [String: HTMLAppPermissionGrant] = [:]
        var proposedSession: [String: HTMLAppPermissionGrant] = [:]
        for grant in grants {
            let key = grant.subject.storageKey(capability: grant.capability, actionIdentity: grant.actionIdentity)
            switch grant.scope {
            case .once: continue
            case .appSession: proposedSession[key] = grant
            case .always: proposedPersistent[key] = grant
            }
        }
        let data = try JSONEncoder().encode(proposedPersistent)
        lock.lock()
        defer { lock.unlock() }
        do {
            try storage.persist(data, forKey: storageKey)
        } catch {
            throw HTMLAppTrustRegistryError.persistenceFailed
        }
        persistentGrants = proposedPersistent
        sessionGrants = proposedSession
    }

    public func revoke(subject: HTMLAppPermissionSubject, capability: HTMLAppCapability, actionIdentity: String? = nil) {
        lock.lock()
        var removedGrants: [HTMLAppPermissionGrant] = []
        if let actionIdentity {
            let key = subject.storageKey(capability: capability, actionIdentity: actionIdentity)
            removedGrants.append(
                contentsOf: [sessionGrants.removeValue(forKey: key), persistentGrants.removeValue(forKey: key)].compactMap { $0 }
            )
        } else {
            // 无 actionIdentity 的撤销语义 = 撤销该 (subject, capability) 的
            // 全部授权变体。v2 声明授权的 key 带 "|action:" 后缀，只删裸 key
            // 会让权限中心的撤销对这类授权静默无效（2026-10-21 实测）。
            let plainKey = subject.storageKey(capability: capability)
            let actionPrefix = plainKey + "|action:"
            for key in Array(sessionGrants.keys) where key == plainKey || key.hasPrefix(actionPrefix) {
                if let grant = sessionGrants.removeValue(forKey: key) { removedGrants.append(grant) }
            }
            for key in Array(persistentGrants.keys) where key == plainKey || key.hasPrefix(actionPrefix) {
                if let grant = persistentGrants.removeValue(forKey: key) { removedGrants.append(grant) }
            }
        }
        if !removedGrants.isEmpty { persistLocked() }
        lock.unlock()

        guard !removedGrants.isEmpty else { return }
        postRevocation(HTMLAppPermissionRevocation(
            appID: subject.appID,
            origin: subject.origin,
            capability: capability
        ))
    }

    /// 清空全部授权（UI 测试重置账本用）
    public func revokeAll() {
        lock.lock()
        defer { lock.unlock() }
        sessionGrants.removeAll()
        persistentGrants.removeAll()
        persistLocked()
    }

    public func revokeAll(appID: String) {
        lock.lock()
        defer { lock.unlock() }
        sessionGrants = sessionGrants.filter { $0.value.subject.appID != appID }
        persistentGrants = persistentGrants.filter { $0.value.subject.appID != appID }
        persistLocked()
    }

    /// Drops every grant issued under one gateway identity. Used when a gateway
    /// is removed; switching gateways also calls this for the previous identity.
    public func removeGrants(gatewayIdentity: String) {
        lock.lock()
        defer { lock.unlock() }
        sessionGrants = sessionGrants.filter { $0.value.subject.gatewayIdentity != gatewayIdentity }
        persistentGrants = persistentGrants.filter { $0.value.subject.gatewayIdentity != gatewayIdentity }
        persistLocked()
    }

    /// Clears "while using" grants for one container subject. Closing the PWA
    /// container must call this; backgrounding the app must not.
    public func endSession(for subject: HTMLAppPermissionSubject) {
        lock.lock()
        defer { lock.unlock() }
        sessionGrants = sessionGrants.filter { $0.value.subject != subject }
        persistLocked()
    }

    /// Drops grants for capabilities the current manifest no longer declares.
    /// Must run after a manifest update removes a capability.
    public func syncGrants(with manifest: HTMLAppManifest, gatewayIdentity: String, origin: String) {
        let prefix = "\(gatewayIdentity)|\(manifest.appID)|\(origin)|"
        lock.lock()
        func keep(_ entry: (key: String, value: HTMLAppPermissionGrant)) -> Bool {
            guard entry.key.hasPrefix(prefix) else { return true }
            if let actionIdentity = entry.value.actionIdentity {
                // 授权的作用域由用户在面板上选择，不是 manifest 声明的默认值。
                // 用户选「始终允许」而声明是 .always/.once 时，重新注册 manifest
                // 不得把这条持久授权判为过期清掉（2026-10-22：重启后授权丢失）。
                return manifest.capabilitiesV2.contains {
                    $0.purposeId == actionIdentity && $0.origins.contains(origin) &&
                    HTMLAppBridgeCapabilityPolicy.capability(for: $0.action) == entry.value.capability
                }
            }
            let declaresV2 = manifest.capabilitiesV2.contains {
                HTMLAppBridgeCapabilityPolicy.capability(for: $0.action) == entry.value.capability
            }
            return manifest.declares(entry.value.capability) || declaresV2
        }
        let revoked = (Array(sessionGrants.values) + Array(persistentGrants.values)).filter {
            $0.subject.gatewayIdentity == gatewayIdentity &&
                $0.subject.appID == manifest.appID &&
                $0.subject.origin == origin &&
                !keep((key: $0.subject.storageKey(capability: $0.capability, actionIdentity: $0.actionIdentity), value: $0))
        }
        sessionGrants = sessionGrants.filter(keep)
        persistentGrants = persistentGrants.filter(keep)
        persistLocked()
        lock.unlock()
        revoked.forEach {
            postRevocation(HTMLAppPermissionRevocation(
                appID: $0.appID,
                origin: $0.origin,
                capability: $0.capability
            ))
        }
    }

    /// Ends only container-scoped grants for one managed PWA document context.
    /// Persistent `.always` grants and grants owned by another app/origin remain.
    public func revokeSessionGrants(subject: HTMLAppPermissionSubject) {
        lock.lock()
        let revoked = sessionGrants.values.filter {
            $0.subject == subject
        }
        sessionGrants = sessionGrants.filter {
            $0.value.subject != subject
        }
        persistLocked()
        lock.unlock()

        revoked.forEach {
            postRevocation(HTMLAppPermissionRevocation(
                appID: $0.appID,
                origin: $0.origin,
                capability: $0.capability
            ))
        }
    }

    private func postRevocation(_ revocation: HTMLAppPermissionRevocation) {
        NotificationCenter.default.post(
            name: .htmlAppPermissionDidRevoke,
            object: self,
            userInfo: [HTMLAppPermissionRevocationNotification.payloadKey: revocation]
        )
    }

    private func persistLocked() {
        guard let data = try? JSONEncoder().encode(persistentGrants) else { return }
        storage.set(data, forKey: storageKey)
    }

    private static func load(storage: HTMLAppRuntimeStorage, key: String) -> [String: HTMLAppPermissionGrant] {
        guard let data = storage.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: HTMLAppPermissionGrant].self, from: data)) ?? [:]
    }
}

/// Adapts iOS system authorization for HTML app capabilities. The synchronous
/// status check gates the first-layer panel (denied/restricted short-circuit);
/// `requestAuthorization` triggers the actual system prompt after the user
/// accepts the WebBridgeKit panel.
public protocol HTMLAppNativeAuthorizationProviding: AnyObject {
    func authorizationStatus(for capability: HTMLAppCapability) -> HTMLAppCapabilityResult.Status
    func requestAuthorization(
        for capability: HTMLAppCapability,
        completion: @escaping (HTMLAppCapabilityResult.Status) -> Void
    )
}

extension HTMLAppNativeAuthorizationProviding {
    /// Providers without an interactive system prompt simply re-report status.
    public func requestAuthorization(
        for capability: HTMLAppCapability,
        completion: @escaping (HTMLAppCapabilityResult.Status) -> Void
    ) {
        completion(authorizationStatus(for: capability))
    }
}

public final class HTMLAppCapabilityGateway {
    private struct PendingRequest {
        let subject: HTMLAppPermissionSubject
        let capability: HTMLAppCapability
        let documentOrigin: String
    }

    public let permissionLedger: HTMLAppPermissionLedger
    private let trustRegistry: HTMLAppTrustRegistry
    private let nativeAuthorizationProvider: HTMLAppNativeAuthorizationProviding
    private let lock = NSLock()
    private var pendingRequests: [String: PendingRequest] = [:]

    public init(
        trustRegistry: HTMLAppTrustRegistry,
        permissionLedger: HTMLAppPermissionLedger,
        nativeAuthorizationProvider: HTMLAppNativeAuthorizationProviding
    ) {
        self.trustRegistry = trustRegistry
        self.permissionLedger = permissionLedger
        self.nativeAuthorizationProvider = nativeAuthorizationProvider
    }

    public func manifest(for appID: String) -> HTMLAppManifest? {
        trustRegistry.manifest(for: appID)
    }

    /// First authorization pass. Returns `.notDetermined` with the `.htmlApp`
    /// layer only when a branded consent panel should be presented. The iOS
    /// system prompt happens later, inside `resolveUserConsent`, so the
    /// WebBridgeKit panel is always the first thing the user sees.
    public func requestAuthorization(
        subject: HTMLAppPermissionSubject,
        documentURL: URL,
        request: HTMLAppCapabilityRequest
    ) -> HTMLAppCapabilityResult {
        guard let manifest = trustRegistry.manifest(for: subject.appID) else {
            return result(for: request, status: .denied, failureReason: .appNotRegistered)
        }
        guard manifest.allows(documentURL: documentURL) else {
            return result(for: request, status: .denied, failureReason: .originMismatch)
        }
        guard let documentOrigin = HTMLAppOrigin.canonicalOrigin(forDocumentURL: documentURL),
              documentOrigin == subject.origin,
              subject.isFullyIdentified else {
            return result(for: request, status: .denied, failureReason: .originMismatch)
        }

        let declaration = Self.declaration(
            for: request,
            manifest: manifest,
            origin: subject.origin
        ) ?? request.purposeId.flatMap { purposeID -> HTMLAppActionDeclaration? in
            manifest.capabilitiesV2.first { $0.purposeId == purposeID }
        }
        if let declaration,
           !declaration.origins.contains(subject.origin)
            || HTMLAppBridgeCapabilityPolicy.capability(for: declaration.action) != request.capability {
            return result(for: request, status: .denied, failureReason: .undeclaredCapability)
        }

        // A system-level refusal cannot be fixed by an in-app panel; surface it
        // directly so the host can offer the iOS Settings handoff instead.
        let nativeStatus = nativeAuthorizationProvider.authorizationStatus(for: request.capability)
        switch nativeStatus {
        case .denied:
            return result(
                for: request,
                status: .requiresSettings,
                failureReason: .systemDenied,
                authorizationLayer: .nativeSystem
            )
        case .restricted:
            return result(
                for: request,
                status: .restricted,
                failureReason: .systemRestricted,
                authorizationLayer: .nativeSystem
            )
        default:
            break
        }

        if let grant = permissionLedger.grant(for: subject, capability: request.capability, actionIdentity: request.purposeId) {
            // 只有持久的「始终允许」能免询问放行。「仅这一次」是一次性事实，
            // 下次调用必须重新弹面板（2026-10-21 用户验收的硬性要求），
            // 不能沿用旧账本记录直接放行或直接拒绝。
            //
            // 注意：授权范围是用户在面板上选的，不是签名声明的默认值。
            // 此前这里要求 grant.scope == declaration?.scope，声明为
            // .once/.appSession 而用户选了「始终允许」时，会把用户刚授予的
            // 持久授权判定为不匹配并主动撤销 —— 真机上表现为「始终允许」
            // 立刻失效、下次还弹面板（2026-10-22 用户实测）。声明只用于
            // 校验能力是否被声明，不再参与 scope 比对。
            if grant.scope == .always {
                return result(for: request, status: .granted, scope: grant.scope)
            }
        }

        // Grant-based V2 actions must still match a signed declaration before
        // we allow a consent panel at all.
        if let actionDeclaration = Self.declaration(
            for: request,
            manifest: manifest,
            origin: subject.origin
        ) {
            lock.lock()
            pendingRequests[pendingKey(subject: subject, requestID: request.id)] = PendingRequest(
                subject: subject,
                capability: request.capability,
                documentOrigin: documentOrigin
            )
            lock.unlock()
            return result(for: request, status: .notDetermined, authorizationLayer: .htmlApp)
        } else {
            return result(for: request, status: .denied, failureReason: .undeclaredCapability, authorizationLayer: .htmlApp)
        }
    }

    /// Completes a pending consent request. On acceptance this triggers the
    /// iOS system authorization (which may show the system prompt) before the
    /// grant is recorded, so a system refusal never leaves a stale grant.
    public func resolveUserConsent(
        subject: HTMLAppPermissionSubject,
        documentURL: URL,
        request: HTMLAppCapabilityRequest,
        approvedScope: HTMLAppPermissionScope,
        granted: Bool,
        completion: @escaping (HTMLAppCapabilityResult) -> Void
    ) {
        let key = pendingKey(subject: subject, requestID: request.id)
        lock.lock()
        let pendingRequest = pendingRequests[key]
        lock.unlock()

        // A grant-based V2 action must still match a signed declaration at
        // consent resolution time. Legacy capabilities are not accepted here.
        if let manifest = trustRegistry.manifest(for: subject.appID),
           Self.declaration(for: request, manifest: manifest, origin: subject.origin) == nil {
            cancelPendingRequest(key: key)
            completion(result(for: request, status: .denied, failureReason: .undeclaredCapability, authorizationLayer: .htmlApp))
            return
        }

        guard granted else {
            cancelPendingRequest(key: key)
            completion(result(for: request, status: .denied, failureReason: .userCancelled, authorizationLayer: .htmlApp))
            return
        }

        guard let pendingRequest,
              pendingRequest.subject == subject,
              pendingRequest.capability == request.capability,
              pendingRequest.documentOrigin == HTMLAppOrigin.canonicalOrigin(forDocumentURL: documentURL) else {
            cancelPendingRequest(key: key)
            completion(result(for: request, status: .denied, failureReason: .userCancelled, authorizationLayer: .htmlApp))
            return
        }

        guard let manifest = trustRegistry.manifest(for: subject.appID),
              manifest.allows(documentURL: documentURL),
              case .accepted = request.validate(against: manifest) else {
            cancelPendingRequest(key: key)
            completion(result(for: request, status: .denied, failureReason: .originMismatch, authorizationLayer: .htmlApp))
            return
        }
        let currentDeclaration = Self.declaration(
            for: request,
            manifest: manifest,
            origin: subject.origin
        ) ?? request.purposeId.flatMap { purposeID -> HTMLAppActionDeclaration? in
            manifest.capabilitiesV2.first { $0.purposeId == purposeID }
        }
        if let currentDeclaration,
           !currentDeclaration.origins.contains(subject.origin)
            || HTMLAppBridgeCapabilityPolicy.capability(for: currentDeclaration.action) != request.capability {
            cancelPendingRequest(key: key)
            completion(result(for: request, status: .denied, failureReason: .originMismatch, authorizationLayer: .htmlApp))
            return
        }

        nativeAuthorizationProvider.requestAuthorization(for: request.capability) { [weak self] nativeStatus in
            guard let self else { return }
            self.lock.lock()
            let stillPending = self.pendingRequests.removeValue(forKey: key) != nil
            guard stillPending else {
                self.lock.unlock()
                completion(self.result(for: request, status: .denied, failureReason: .userCancelled, authorizationLayer: .htmlApp))
                return
            }
            switch nativeStatus {
            case .granted:
                // 用户在面板里的选择是授权范围的最终事实；签名声明里的
                // scope 只是申请时的默认展示，不能覆盖用户选的「允许一次」
                // （否则一次授权会被悄悄升级成持久授权）。
                let grant = self.permissionLedger.grant(
                    subject: subject,
                    capability: request.capability,
                    scope: approvedScope,
                    actionIdentity: currentDeclaration?.purposeId
                )
                self.lock.unlock()
                completion(self.result(for: request, status: .granted, scope: grant.scope))
            case .denied:
                self.lock.unlock()
                completion(self.result(
                    for: request,
                    status: .requiresSettings,
                    failureReason: .systemDenied,
                    authorizationLayer: .nativeSystem
                ))
            case .restricted:
                self.lock.unlock()
                completion(self.result(
                    for: request,
                    status: .restricted,
                    failureReason: .systemRestricted,
                    authorizationLayer: .nativeSystem
                ))
            default:
                self.lock.unlock()
                completion(self.result(
                    for: request,
                    status: .notDetermined,
                    failureReason: .systemNotDetermined,
                    authorizationLayer: .nativeSystem
                ))
            }
        }
    }

    private static func declaration(
        for request: HTMLAppCapabilityRequest,
        manifest: HTMLAppManifest,
        origin: String
    ) -> HTMLAppActionDeclaration? {
        let action: HTMLAppControlledAction?
        switch request.capability {
        case .clipboard: action = .clipboard
        case .location: action = .getLocation
        case .motion: action = .sensors
        case .microphone: action = .audioLevel
        case .localPeer: action = .localPeer
        default: action = nil
        }
        return action.flatMap { manifest.declaration(for: $0, origin: origin) }
    }

    private func cancelPendingRequest(key: String) {
        lock.lock()
        pendingRequests.removeValue(forKey: key)
        lock.unlock()
    }

    /// Safely drops pending consent requests, e.g. when the PWA navigates to a
    /// different origin or the container is destroyed. The coordinator is
    /// responsible for completing any UI-side callbacks itself.
    public func cancelPendingRequests(subject: HTMLAppPermissionSubject) {
        lock.lock()
        defer { lock.unlock() }
        let prefix = "\(subject.gatewayIdentity)|\(subject.appID)|\(subject.origin)|"
        pendingRequests = pendingRequests.filter { !$0.key.hasPrefix(prefix) }
    }

    public func revokeAuthorization(subject: HTMLAppPermissionSubject, capability: HTMLAppCapability) {
        permissionLedger.revoke(subject: subject, capability: capability)
        cancelPendingRequests(subject: subject)
    }

    public func revokeAllAuthorizations(appID: String) {
        permissionLedger.revokeAll(appID: appID)
    }

    /// Ends the container session: clears "while using" grants and pending
    /// consent requests for this subject without touching persistent grants.
    public func endSession(subject: HTMLAppPermissionSubject) {
        permissionLedger.endSession(for: subject)
        cancelPendingRequests(subject: subject)
    }

    private func pendingKey(subject: HTMLAppPermissionSubject, requestID: String) -> String {
        "\(subject.gatewayIdentity)|\(subject.appID)|\(subject.origin)|\(requestID)"
    }

    private func result(
        for request: HTMLAppCapabilityRequest,
        status: HTMLAppCapabilityResult.Status,
        scope: HTMLAppPermissionScope? = nil,
        failureReason: HTMLAppCapabilityResult.FailureReason? = nil,
        authorizationLayer: HTMLAppCapabilityResult.AuthorizationLayer? = nil
    ) -> HTMLAppCapabilityResult {
        HTMLAppCapabilityResult(
            id: request.id,
            capability: request.capability,
            status: status,
            scope: scope,
            authorizationLayer: authorizationLayer,
            failureReason: failureReason
        )
    }
}
