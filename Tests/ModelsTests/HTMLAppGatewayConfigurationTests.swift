//
//  HTMLAppGatewayConfigurationTests.swift
//  WebBridgeKitTests
//

import XCTest
@testable import WebBridgeKit

final class HTMLAppGatewayConfigurationTests: XCTestCase {

    private final class MemoryStorage: HTMLAppRuntimeStorage {
        private var values: [String: Data] = [:]

        func data(forKey key: String) -> Data? {
            values[key]
        }

        func set(_ data: Data?, forKey key: String) {
            values[key] = data
        }
    }

    func testImportsGatewayFromJSONPayload() throws {
        let payload = """
        {
          "id": "inventory",
          "name": "Inventory Gateway",
          "baseURL": "https://gateway.example.com",
          "manifestPath": "/api/v1/manifest",
          "publicKeyID": "gateway-key-1",
          "publicKey": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        }
        """

        let gateway = try HTMLAppGatewayConfiguration.importPayload(payload)

        XCTAssertEqual(gateway.id, "inventory")
        XCTAssertEqual(gateway.manifestURL?.absoluteString, "https://gateway.example.com/api/v1/manifest")
        XCTAssertEqual(gateway.publicKeyID, "gateway-key-1")
    }

    func testCanonicalJSONAndURLProduceEquivalentConfigurations() throws {
        let key = Data(repeating: 7, count: 32).base64EncodedString()
        let json = """
        {
          "schemaVersion": "1",
          "id": "inventory",
          "displayName": "Inventory Gateway",
          "baseURL": "https://gateway.example.com",
          "healthEndpoint": "/health",
          "manifestEndpoint": "/api/v1/manifest",
          "publicKeyId": "gateway-key-1",
          "publicKey": "\(key)"
        }
        """
        let url = "webbridgekit://gateway?schemaVersion=1&id=inventory&displayName=Inventory%20Gateway&baseURL=https%3A%2F%2Fgateway.example.com&healthEndpoint=%2Fhealth&manifestEndpoint=%2Fapi%2Fv1%2Fmanifest&publicKeyId=gateway-key-1&publicKey=\(key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)"

        XCTAssertEqual(
            try HTMLAppGatewayConfiguration.importPayload(json),
            try HTMLAppGatewayConfiguration.importPayload(url)
        )
    }

    func testRejectsSecretBearingJSONAndURLPayloads() {
        let secretFields = ["privateKey", "apiSecret", "token", "password", "adminToken"]
        for field in secretFields {
            let json = """
            {"name":"Unsafe","baseURL":"https://gateway.example.com","\(field)":"secret"}
            """
            XCTAssertThrowsError(try HTMLAppGatewayConfiguration.importPayload(json)) { error in
                XCTAssertEqual(error as? HTMLAppGatewayConfigurationImportError, .forbiddenSecretField(field))
            }
            let url = "webbridgekit://gateway?name=Unsafe&url=https%3A%2F%2Fgateway.example.com&\(field)=secret"
            XCTAssertThrowsError(try HTMLAppGatewayConfiguration.importPayload(url))
        }
        XCTAssertThrowsError(try HTMLAppGatewayConfiguration.importPayload(
            #"{"name":"Unsafe","baseURL":"https://gateway.example.com","metadata":{"password":"secret"}}"#
        ))
    }

    func testRejectsMissingCanonicalFieldsAndUnknownSchema() {
        XCTAssertThrowsError(try HTMLAppGatewayConfiguration.importPayload(
            #"{"schemaVersion":"2","displayName":"Future","baseURL":"https://gateway.example.com"}"#
        )) { error in
            XCTAssertEqual(error as? HTMLAppGatewayConfigurationImportError, .unsupportedSchemaVersion("2"))
        }
        XCTAssertThrowsError(try HTMLAppGatewayConfiguration.importPayload(
            #"{"schemaVersion":"1","baseURL":"https://gateway.example.com"}"#
        )) { error in
            XCTAssertEqual(error as? HTMLAppGatewayConfigurationImportError, .missingRequiredField("displayName"))
        }
    }

    func testRejectsMalformedEd25519PublicKey() {
        let gateway = HTMLAppGatewayConfiguration(
            name: "Bad key",
            baseURL: "https://gateway.example.com",
            publicKeyID: "prod-1",
            publicKey: Data(repeating: 1, count: 31).base64EncodedString()
        )
        XCTAssertEqual(gateway.validate(), .invalid(.invalidPublicKey))
    }

    func testImportsGatewayFromScannedURLAndRejectsDuplicateParameters() throws {
        let payload = "webbridgekit://gateway?name=Inventory%20Gateway&url=https%3A%2F%2Fgateway.example.com&manifestPath=%2Fmanifest"
        let gateway = try HTMLAppGatewayConfiguration.importPayload(payload)

        XCTAssertEqual(gateway.name, "Inventory Gateway")
        XCTAssertEqual(gateway.baseURL, "https://gateway.example.com")
        XCTAssertThrowsError(try HTMLAppGatewayConfiguration.importPayload(
            "webbridgekit://gateway?name=One&name=Two&url=https%3A%2F%2Fgateway.example.com"
        ))
    }

    func testHostSuppliedOfficialGatewayIsProductionValidAndContainsNoSecret() {
        let gateway = HTMLAppGatewayConfiguration(
            id: "host-official",
            name: "Host Official Service",
            baseURL: "https://gateway.example.com",
            healthPath: "/health",
            manifestPath: "/api/v1/html-apps",
            publicKeyID: "gw-2026-09-15",
            publicKey: "M3FVnjzVa8bjFQ-VtDov_mvYrik6c-DGSaRm-wdcLzY"
        )

        XCTAssertTrue(gateway.validate().isValid)
        XCTAssertEqual(gateway.baseURL, "https://gateway.example.com")
        XCTAssertEqual(gateway.healthPath, "/health")
        XCTAssertEqual(gateway.manifestPath, "/api/v1/html-apps")
        XCTAssertNotNil(gateway.publicKeyID)
        XCTAssertNotNil(gateway.publicKey)
    }

    func testRejectsInsecureAndAllowsOnlyExplicitDevelopmentLocalhost() {
        let insecure = HTMLAppGatewayConfiguration(
            name: "Insecure",
            baseURL: "http://gateway.example.com"
        )
        let localhost = HTMLAppGatewayConfiguration(
            name: "Local",
            baseURL: "http://localhost:8080"
        )

        XCTAssertEqual(insecure.validate(), .invalid(.insecureBaseURL))
        XCTAssertEqual(localhost.validate(), .invalid(.insecureBaseURL))
        XCTAssertTrue(localhost.validate(allowsDevelopmentHTTP: true).isValid)
    }

    func testEndpointQueriesPreserveTheConfiguredOrigin() throws {
        for query in ["key=example", "redirect=https://attacker.example.com"] {
            let gateway = HTMLAppGatewayConfiguration(
                name: "Scoped listing",
                baseURL: "https://gateway.example.com:8443",
                manifestPath: "/manifest?\(query)"
            )
            XCTAssertEqual(gateway.validate(), .valid)
            let url = try XCTUnwrap(gateway.manifestURL)
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "gateway.example.com")
            XCTAssertEqual(url.port, 8443)
            XCTAssertEqual(url.path, "/manifest")
            XCTAssertEqual(url.query, query)
        }
    }

    func testRejectsEndpointPathsThatCanEscapeTheConfiguredOrigin() {
        let invalidPaths = [
            "//attacker.example.com/manifest",
            "/../manifest",
            "/%2E%2E/manifest",
            "//attacker.example.com/manifest?key=example",
            "/manifest#untrusted",
            "/\\attacker.example.com/manifest",
            "/%5Cattacker.example.com/manifest"
        ]

        for path in invalidPaths {
            let gateway = HTMLAppGatewayConfiguration(
                name: "Unsafe path",
                baseURL: "https://gateway.example.com",
                manifestPath: path
            )
            XCTAssertEqual(gateway.validate(), .invalid(.invalidManifestPath), path)
        }
    }

    func testRegistryActivatesPersistsAndRemovesGateway() throws {
        let storage = MemoryStorage()
        let registry = HTMLAppGatewayRegistry(storage: storage)
        let first = HTMLAppGatewayConfiguration(id: "first", name: "First", baseURL: "https://first.example.com")
        let second = HTMLAppGatewayConfiguration(id: "second", name: "Second", baseURL: "https://second.example.com")

        try registry.save(first, activate: true)
        try registry.save(second)
        XCTAssertEqual(registry.activeGateway(), first)

        try registry.activate(id: second.id)
        XCTAssertEqual(HTMLAppGatewayRegistry(storage: storage).activeGateway(), second)

        try registry.remove(id: second.id)
        XCTAssertNil(registry.activeGateway())
        XCTAssertEqual(registry.allGateways(), [first])
    }

    func testRegistryMigratesOnlyHostSuppliedLegacyOfficialGateway() throws {
        let storage = MemoryStorage()
        let official = HTMLAppGatewayConfiguration(
            id: "host-official",
            name: "Host Official Service",
            baseURL: "https://gateway.example.com",
            publicKeyID: "gw-1",
            publicKey: "M3FVnjzVa8bjFQ-VtDov_mvYrik6c-DGSaRm-wdcLzY"
        )
        let legacyOfficial = HTMLAppGatewayConfiguration(
            id: "webbridgekit-gateway",
            name: "Host Official Service",
            baseURL: "https://gateway.example.com",
            healthPath: "/health",
            manifestPath: "/api/v1/html-apps",
            publicKeyID: "gw-0",
            publicKey: "M3FVnjzVa8bjFQ-VtDov_mvYrik6c-DGSaRm-wdcLzY"
        )
        let selfHosted = HTMLAppGatewayConfiguration(
            id: "my-gateway",
            name: "My Gateway",
            baseURL: "https://gateway.example.com"
        )

        let oldRegistry = HTMLAppGatewayRegistry(storage: storage)
        try oldRegistry.save(legacyOfficial, activate: true)
        try oldRegistry.save(selfHosted)

        let migratedRegistry = HTMLAppGatewayRegistry(storage: storage, officialGateway: official)
        XCTAssertEqual(migratedRegistry.activeGateway(), official)
        XCTAssertEqual(migratedRegistry.allGateways(), [official, selfHosted])
    }

    func testStaleRegistryInstanceCannotClobberGatewaySavedByAnotherInstance() throws {
        let storage = MemoryStorage()
        // A long-lived instance created at launch, before any custom gateway exists.
        let stale = HTMLAppGatewayRegistry(storage: storage)
        let official = HTMLAppGatewayConfiguration(id: "official", name: "Official", baseURL: "https://official.example.com")
        try stale.save(official, activate: true)

        // A screen the user opens later imports and activates a self-hosted gateway.
        let settings = HTMLAppGatewayRegistry(storage: storage)
        let shanbox = HTMLAppGatewayConfiguration(id: "shanbox", name: "Shanbox", baseURL: "https://shanbox.example.com")
        try settings.save(shanbox, activate: true)
        XCTAssertEqual(settings.activeGateway(), shanbox)

        // The launch-time instance reads and re-saves the active gateway (app-center reload).
        XCTAssertEqual(stale.activeGateway(), shanbox, "A stale snapshot must not hide a gateway saved by another instance")
        try stale.activate(id: official.id)
        XCTAssertEqual(stale.allGateways().map(\.id), ["official", "shanbox"], "Re-saving from a stale snapshot must not drop another instance's gateway")
        XCTAssertEqual(HTMLAppGatewayRegistry(storage: storage).activeGateway(), official)
        XCTAssertEqual(HTMLAppGatewayRegistry(storage: storage).allGateways().count, 2)
    }

    /// A persisted current-host official entry still carrying a rotated-out
    /// public key must refresh to the bundled default; otherwise the stale key
    /// shadows `HTMLAppGatewayDefaults.official` (activeGateway() is consulted
    /// first) and signed manifests fail closed forever.
    func testRegistryRefreshesRotatedOfficialGatewayOnCurrentHost() throws {
        let storage = MemoryStorage()
        let official = HTMLAppGatewayConfiguration(
            id: "host-official",
            name: "Host Official Service",
            baseURL: "https://gateway.example.com",
            publicKeyID: "gw-1",
            publicKey: "M3FVnjzVa8bjFQ-VtDov_mvYrik6c-DGSaRm-wdcLzY"
        )
        let staleOfficial = HTMLAppGatewayConfiguration(
            id: official.id,
            name: "Host Official Service",
            baseURL: "https://gateway.example.com",
            healthPath: "/health",
            manifestPath: "/api/v1/html-apps",
            publicKeyID: "gw-0",
            publicKey: "M3FVnjzVa8bjFQ-VtDov_mvYrik6c-DGSaRm-wdcLzY"
        )
        try HTMLAppGatewayRegistry(storage: storage).save(staleOfficial, activate: true)

        let upgradedRegistry = HTMLAppGatewayRegistry(storage: storage, officialGateway: official)
        XCTAssertEqual(upgradedRegistry.activeGateway(), official)
        XCTAssertEqual(upgradedRegistry.activeGateway()?.publicKeyID, "gw-1")
    }

    func testSDKHasNoDrelGatewayDefaultAndDoesNotMigrateWithoutHostGateway() throws {
        let storage = MemoryStorage()
        let legacyDrel = HTMLAppGatewayConfiguration(
            id: "drel-gateway",
            name: "Drel 官方服务",
            baseURL: "https://api.drel.app",
            healthPath: "/health",
            manifestPath: "/api/v1/html-apps",
            publicKeyID: "gw-2026-09-15",
            publicKey: "M3FVnjzVa8bjFQ-VtDov_mvYrik6c-DGSaRm-wdcLzY"
        )
        try HTMLAppGatewayRegistry(storage: storage).save(legacyDrel, activate: true)

        let unconfiguredRegistry = HTMLAppGatewayRegistry(storage: storage)
        XCTAssertEqual(unconfiguredRegistry.activeGateway(), legacyDrel)
        XCTAssertEqual(unconfiguredRegistry.allGateways(), [legacyDrel])
    }
}
