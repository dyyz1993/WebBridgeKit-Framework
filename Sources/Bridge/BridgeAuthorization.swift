import Foundation

/// Owns pending consent only for the lifetime of a single bridge.
final class BridgeAuthorization {
    /// Used synchronously when deciding whether to prompt. Pending requests
    /// retain the validated subject and document URL, never the bridge.
    struct Context {
        let bridge: WebJavaScriptBridge
        let webViewURL: () -> URL?
        let managedDocumentURL: URL?
        let consumeUserGesture: () -> Bool
    }

    private let capabilityGateway: HTMLAppCapabilityGateway
    private let gatewayIdentity: String?
    private struct PendingAuthorization {
        let subject: HTMLAppPermissionSubject
        let documentURL: URL
        let request: HTMLAppCapabilityRequest
        let completion: (Decision) -> Void
    }
    private let pendingAuthorizationsLock = NSLock()
    private var pendingAuthorizations: [String: PendingAuthorization] = [:]

    init(capabilityGateway: HTMLAppCapabilityGateway, gatewayIdentity: String?) {
        self.capabilityGateway = capabilityGateway
        self.gatewayIdentity = gatewayIdentity
    }

    enum Decision {
        case allowed
        case denied([String: Any])
    }

    func authorizeIfNeeded(
        context: Context,
        action: String,
        body: [String: Any],
        completion: @escaping (Decision) -> Void
    ) {
        guard let capability = HTMLAppBridgeCapabilityPolicy.capability(for: action, body: body) else {
            completion(.allowed)
            return
        }
        WBKGateTrace.log("policy cap=\(capability.rawValue) managedAppID=\(context.bridge.managedAppID ?? "nil")")
        let currentURL = context.webViewURL() ?? context.managedDocumentURL
        let liveURL = context.bridge.effectiveManagedDocumentURL(currentURL)
        // 分层信任模型：
        // 层级 3（网关注册应用）：managedAppID + 签名 manifest → 完整判定链
        // 层级 2（本地信任）：无网关注册 → origin 即身份 → 跳过 manifest 校验，
        //                     直接走授权面板（和浏览器权限弹窗同语义）
        let documentURL = liveURL
        guard let documentURL, let origin = HTMLAppOrigin.canonicalOrigin(forDocumentURL: documentURL) else {
            completion(.denied(Self.authorizationError(
                capability: capability,
                status: .denied,
                message: "无法识别页面来源，不能调用受保护的原生能力"
            )))
            return
        }
        // 宿主自有页面（例如 App 内的 SDK 体验室）：没有网关签名的清单，由宿主
        // 为「当前文档」担保，等价于清单里的动作声明。手势门和宿主动作白名单
        // 原样保留；授权类动作不再弹面板、不写账本（见下方 isLocalTrust 分支）。
        let vouchedByHost = context.bridge.isHostOwnedDocument?(documentURL) ?? false

        // V2 actions are signed declarations and foreground gestures. Low
        // impact actions do not create reusable privacy grants; grant-based
        // actions continue through the grant gateway below. The gesture gate
        // applies to both classes so a programmatic call can never summon a
        // consent panel.
        if let controlledAction = HTMLAppBridgeCapabilityPolicy.controlledAction(for: action) {
            let capability = HTMLAppBridgeCapabilityPolicy.capability(for: controlledAction)
            let hasTrustedGesture = context.consumeUserGesture()
            guard hasTrustedGesture else {
                completion(.denied(Self.authorizationError(
                    capability: capability,
                    status: .denied,
                    message: "请在应用前台通过页面交互发起此操作"
                )))
                return
            }
            let declaredByManifest = context.bridge.managedAppID
                .flatMap { context.bridge.trustRegistry.manifest(for: $0) }?
                .declaration(for: controlledAction, origin: origin) != nil
            guard declaredByManifest || vouchedByHost else {
                completion(.denied(Self.authorizationError(
                    capability: capability,
                    status: .denied,
                    message: "应用未在签名 Manifest 中声明此操作"
                )))
                return
            }
            if !HTMLAppBridgeCapabilityPolicy.isGrantBasedAction(controlledAction) {
                completion(.allowed)
                return
            }
        }

        let appID: String
        if let registered = context.bridge.managedAppID, context.bridge.trustRegistry.manifest(for: registered) != nil {
            appID = registered
        } else if let declared = context.bridge.declaredIdentity {
            // 页面 meta 声明身份（webbridgekit-app-id）：账本 key 升级为
            // page.{声明ID}，同 origin 下多应用授权隔离；origin 仍是四元组
            // 的一部分，跨 origin 无法冒领。"page." 前缀防止与网关注册的
            // 真实 appID 冲突。
            guard context.webViewURL() == nil
                || liveURL == nil
                || HTMLAppOrigin.canonicalOrigin(forDocumentURL: liveURL!) == origin else {
                completion(.denied(Self.authorizationError(
                    capability: capability,
                    status: .denied,
                    message: "页面声明身份与当前来源不一致"
                )))
                return
            }
            if !declared.capabilities.isEmpty && !declared.capabilities.contains(capability) {
                completion(.denied(Self.authorizationError(
                    capability: capability,
                    status: .denied,
                    message: "页面未声明需要「\(capability.displayName)」能力（webbridgekit-capabilities）"
                )))
                return
            }
            appID = declared.namespacedAppID
        } else {
            // 本地信任：origin 即身份，无需网关注册
            appID = "local.\(origin)"
        }
        // 本地信任不依赖网关身份——直接用 local/page-appID 构造 subject
        let subject: HTMLAppPermissionSubject
        if appID.hasPrefix("local.") || appID.hasPrefix("page.") {
            subject = HTMLAppPermissionSubject(
                gatewayIdentity: "local-trust",
                appID: appID,
                origin: origin
            )
        } else if let registered = permissionSubject(appID: appID, origin: origin) {
            subject = registered
        } else {
            completion(.denied(Self.authorizationError(
                capability: capability,
                status: .denied,
                message: "未配置可信网关，不能调用受保护的原生能力"
            )))
            return
        }
        let params = body["params"] as? [String: Any] ?? body
        let requestID = UUID().uuidString
        let reason = (params["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let managedDeclaration: HTMLAppActionDeclaration?
        if let controlledAction = HTMLAppBridgeCapabilityPolicy.controlledAction(for: action),
           let registeredAppID = context.bridge.managedAppID {
            managedDeclaration = context.bridge.trustRegistry.manifest(for: registeredAppID)?
                .declaration(for: controlledAction, origin: origin)
        } else {
            managedDeclaration = nil
        }
        let request = HTMLAppCapabilityRequest(
            id: requestID,
            capability: capability,
            reason: reason?.isEmpty == false ? reason! : "使用\(capability.displayName)完成当前操作",
            scope: .once,
            purposeId: managedDeclaration?.purposeId
        )
        // page.*（meta 声明身份）与 local.* 同属本地信任层：
        // 不依赖网关注册，直接走系统层检查 + 账本 + 品牌面板
        let isLocalTrust = appID.hasPrefix("local.") || appID.hasPrefix("page.")
        if isLocalTrust {
            // 防重入：同 (subject, capability) 已有 pending 授权时拒绝新请求
            // （真机实测：JS 在面板等待期间可能重发 camera 调用，导致面板/系统弹窗循环）
            if hasPendingAuthorization(subject: subject, capability: capability) {
                completion(.denied(Self.authorizationError(
                    capability: capability,
                    status: .denied,
                    message: "授权正在进行中，请先完成当前授权"
                )))
                return
            }
            // 本地信任：先检查系统层（拒绝时直接弹引导，同网关路径）
            let nativeStatus = HTMLAppRuntimeCenter.shared.systemPermissionAdapter
                .authorizationStatus(for: capability)
            if nativeStatus == .denied || nativeStatus == .restricted {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: .init("pwa.consent.systemResult"),
                        object: nil,
                        userInfo: ["granted": false]
                    )
                }
                completion(.denied(Self.authorizationError(
                    capability: capability,
                    status: .requiresSettings,
                    message: "iOS 系统权限已关闭，请前往系统设置开启"
                )))
                return
            }
            // 本地信任：跳过 gateway 的 manifest 校验，直接查账本
            // 宿主自有页面：宿主已为当前文档担保，授权面板只是宿主在问用户
            // 「是否允许宿主自己」，没有决策价值——不弹面板、不写账本，直接放行。
            // 上面 iOS 系统层的拒绝仍然拦住（用户在「设置」里关掉的能力不因
            // 宿主担保而打开）。
            if vouchedByHost {
                WBKGateTrace.log("host-owned → allowed without panel appID=\(appID)")
                completion(.allowed)
                return
            }
            if let grant = HTMLAppPermissionLedger.shared.grant(for: subject, capability: capability) {
                WBKGateTrace.log("LEDGER-HIT scope=\(grant.scope.rawValue) appID=\(appID)")
                completion(.allowed)
                return
            }
            WBKGateTrace.log("no-grant → panel appID=\(appID)")
            // 未授权：弹品牌半弹窗（topViewController 修复后 presenter 队列
            // 在 immersive 模式下也能正确定位——不再降级为 UIAlertController）
            guard let presenter = context.bridge.permissionConsentPresenter else {
                completion(.denied(Self.authorizationError(
                    capability: capability,
                    status: .denied,
                    message: "无法显示授权确认"
                )))
                return
            }
            storePendingAuthorization(PendingAuthorization(
                subject: subject,
                documentURL: documentURL,
                request: request,
                completion: completion
            ))
            presenter.requestConsent(HTMLAppPermissionConsentRequest(
                application: .init(
                    id: appID,
                    name: context.bridge.declaredIdentity?.appName ?? URL(string: origin)?.host ?? origin
                ),
                requestID: request.id,
                origin: origin,
                capability: capability,
                reason: request.reason
            )) { [weak self] selectedScope in
                self?.finishPendingAuthorization(requestID: request.id, selectedScope: selectedScope)
            }
            return
        }

        let result = capabilityGateway.requestAuthorization(subject: subject, documentURL: documentURL, request: request)
        switch (result.status, result.authorizationLayer) {
        case (.granted, _), (.notDetermined, .nativeSystem):
            completion(.allowed)
        case (.notDetermined, .htmlApp):
            guard let presenter = context.bridge.permissionConsentPresenter else {
                capabilityGateway.cancelPendingRequests(subject: subject)
                completion(.denied(Self.authorizationError(
                    capability: capability,
                    status: .denied,
                    message: "无法显示 PWA 权限确认"
                )))
                return
            }
            storePendingAuthorization(PendingAuthorization(
                subject: subject,
                documentURL: documentURL,
                request: request,
                completion: completion
            ))
            presenter.requestConsent(HTMLAppPermissionConsentRequest(
                application: .init(
                    id: appID,
                    name: context.bridge.declaredIdentity?.appName ?? URL(string: origin)?.host ?? origin
                ),
                requestID: request.id,
                origin: origin,
                capability: capability,
                reason: request.reason
            )) { [weak self] selectedScope in
                self?.finishPendingAuthorization(requestID: request.id, selectedScope: selectedScope)
            }
        default:
            completion(.denied(Self.authorizationError(
                capability: capability,
                status: result.status,
                message: result.status == .requiresSettings
                    ? "iOS 系统权限已关闭，请前往系统设置开启"
                    : "PWA 未获得该原生能力授权"
            )))
        }
    }

    private func hasPendingAuthorization(subject: HTMLAppPermissionSubject, capability: HTMLAppCapability) -> Bool {
        pendingAuthorizationsLock.lock()
        defer { pendingAuthorizationsLock.unlock() }
        return pendingAuthorizations.values.contains { pending in
            pending.subject == subject && pending.request.capability == capability
        }
    }

    private func storePendingAuthorization(_ pending: PendingAuthorization) {
        pendingAuthorizationsLock.lock()
        pendingAuthorizations[pending.request.id] = pending
        pendingAuthorizationsLock.unlock()
    }

    private func takePendingAuthorization(requestID: String) -> PendingAuthorization? {
        pendingAuthorizationsLock.lock()
        let pending = pendingAuthorizations.removeValue(forKey: requestID)
        pendingAuthorizationsLock.unlock()
        return pending
    }

    private func finishPendingAuthorization(
        requestID: String,
        selectedScope: HTMLAppPermissionScope?
    ) {
        guard let pending = takePendingAuthorization(requestID: requestID) else { return }
        guard let selectedScope else {
            capabilityGateway.cancelPendingRequests(subject: pending.subject)
            pending.completion(.denied(Self.authorizationError(
                capability: pending.request.capability,
                status: .denied,
                message: "用户已取消授权"
            )))
            return
        }

        let selectedRequest = HTMLAppCapabilityRequest(
            id: pending.request.id,
            capability: pending.request.capability,
            reason: pending.request.reason,
            scope: selectedScope,
            purposeId: pending.request.purposeId
        )

        // 本地信任：跳过 gateway（无 manifest），请求系统权限 + 落账本
        if pending.subject.appID.hasPrefix("local.") || pending.subject.appID.hasPrefix("page.") {
            HTMLAppRuntimeCenter.shared.systemPermissionAdapter.requestAuthorization(
                for: selectedRequest.capability
            ) { systemStatus in
                let granted = systemStatus == .granted
                if granted {
                    _ = HTMLAppPermissionLedger.shared.grant(
                        subject: pending.subject,
                        capability: selectedRequest.capability,
                        scope: selectedScope
                    )
                }
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: .init("pwa.consent.systemResult"),
                        object: nil,
                        userInfo: ["granted": granted]
                    )
                }
                // 延迟一拍让面板 dismiss 动画完成，否则 handler 的
                // present (UIImagePickerController) 会与面板 dismiss 冲突
                // （真机卡死：相机出来→消失→面板又弹→点不动）
                if granted {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        pending.completion(.allowed)
                    }
                } else {
                    pending.completion(.denied(Self.authorizationError(
                        capability: pending.request.capability,
                        status: .requiresSettings,
                        message: "iOS 系统权限已关闭，请前往系统设置开启"
                    )))
                }
            }
            return
        }

        capabilityGateway.resolveUserConsent(
            subject: pending.subject,
            documentURL: pending.documentURL,
            request: selectedRequest,
            approvedScope: selectedScope,
            granted: true
        ) { resolved in
            DispatchQueue.main.async {
                // 面板保持到了系统弹窗——现在按结果收起或切引导态
                NotificationCenter.default.post(
                    name: .init("pwa.consent.systemResult"),
                    object: nil,
                    userInfo: ["granted": resolved.status == .granted]
                )
            }
            if resolved.status == .granted {
                pending.completion(.allowed)
            } else {
                pending.completion(.denied(Self.authorizationError(
                    capability: pending.request.capability,
                    status: resolved.status,
                    message: resolved.status == .requiresSettings
                        ? "iOS 系统权限已关闭，请前往系统设置开启"
                        : "原生能力授权失败"
                )))
            }
        }
    }

    func cancelPendingRequests(subject: HTMLAppPermissionSubject) {
        capabilityGateway.cancelPendingRequests(subject: subject)
    }

    func cancelPendingAuthorizations(appID: String, presenter: HTMLAppPermissionConsentPresenting?) {
        pendingAuthorizationsLock.lock()
        let cancelled = pendingAuthorizations.values.filter { $0.subject.appID == appID }
        cancelled.forEach { pendingAuthorizations.removeValue(forKey: $0.request.id) }
        pendingAuthorizationsLock.unlock()

        cancelled.forEach { pending in
            capabilityGateway.cancelPendingRequests(subject: pending.subject)
            presenter?.cancelConsent(
                appID: pending.subject.appID,
                requestID: pending.request.id
            )
            pending.completion(.denied(Self.authorizationError(
                capability: pending.request.capability,
                status: .denied,
                message: "PWA 已关闭或页面来源已变更"
            )))
        }
    }

    static func authorizationError(
        capability: HTMLAppCapability,
        status: HTMLAppCapabilityResult.Status,
        message: String
    ) -> [String: Any] {
        [
            "success": false,
            "error": message,
            "code": "PWA_CAPABILITY_DENIED",
            "capability": capability.rawValue,
            "status": status.rawValue
        ]
    }

    func permissionSubject(appID: String, origin: String) -> HTMLAppPermissionSubject? {
        let activeGatewayIdentity = gatewayIdentity ?? HTMLAppRuntimeCenter.shared.gatewayIdentity
        guard !activeGatewayIdentity.isEmpty else { return nil }
        return HTMLAppPermissionSubject(
            gatewayIdentity: activeGatewayIdentity,
            appID: appID,
            origin: origin
        )
    }
}

/// 权限判定链 trace。Debug 构建写宿主 /tmp 供模拟器排障；Release 保留
/// 无操作实现，让同一套授权路径能安全地通过归档编译。
enum WBKGateTrace {
    static func log(_ line: String) {
        #if DEBUG
        let path = "/tmp/wbk-gate-trace.log"
        let stamped = "\(Date().timeIntervalSince1970) [WBKGate] \(line)\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(stamped.data(using: .utf8)!)
            handle.closeFile()
        } else {
            try? stamped.write(toFile: path, atomically: true, encoding: .utf8)
        }
        #endif
    }
}
