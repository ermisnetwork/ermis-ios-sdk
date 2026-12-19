import CryptoKit
import Foundation
import XCTest

@testable import ErmisChat

final class MlsStorageScopeTests: XCTestCase {

    func testCrossPlatformGoldenVectorAndLockedAllowlist() {
        let golden = MlsStorageScope.computeScopeHash(
            MlsStorageScopeConfig(
                backendBaseUrl: "https://api-trieve.ermis.network/",
                apiKey: "key-1",
                projectId: "proj-1",
                userId: "0xuser1",
                explicitNamespace: ""
            )
        )
        XCTAssertEqual(golden, "7dffb5bececabe486b6077097f71e42b")

        // Normalization equivalence: uppercase host + default :443 + path + whitespace
        let equiv = MlsStorageScope.computeScopeHash(
            MlsStorageScopeConfig(
                backendBaseUrl: "  HTTPS://API-TRIEVE.ERMIS.NETWORK:443/v1/chat ",
                apiKey: " key-1 ",
                projectId: " proj-1 ",
                userId: "0xuser1",
                explicitNamespace: ""
            )
        )
        XCTAssertEqual(equiv, golden)

        // Distinct origins / apiKeys / projectIds produce distinct hashes
        XCTAssertNotEqual(
            golden,
            MlsStorageScope.computeScopeHash(
                MlsStorageScopeConfig(backendBaseUrl: "https://api-test.ermis.network", apiKey: "key-1", projectId: "proj-1", userId: "0xuser1")
            )
        )
        XCTAssertNotEqual(
            golden,
            MlsStorageScope.computeScopeHash(
                MlsStorageScopeConfig(backendBaseUrl: "https://api-trieve.ermis.network", apiKey: "key-2", projectId: "proj-1", userId: "0xuser1")
            )
        )

        // Locked allowlist: ONLY https://api-trieve.ermis.network
        XCTAssertTrue(MlsStorageScope.isLegacyProductionOrigin("https://api-trieve.ermis.network"))
        XCTAssertTrue(MlsStorageScope.isLegacyProductionOrigin("HTTPS://API-TRIEVE.ERMIS.NETWORK:443/"))
        XCTAssertFalse(MlsStorageScope.isLegacyProductionOrigin("https://api.ermis.network"))
        XCTAssertFalse(MlsStorageScope.isLegacyProductionOrigin("https://api-test.ermis.network"))
        XCTAssertFalse(MlsStorageScope.isLegacyProductionOrigin("https://api-staging.ermis.network"))
        XCTAssertFalse(MlsStorageScope.isLegacyProductionOrigin("http://localhost:8080"))
    }

    func testConfigIsolationAcrossDomainsAndAppExtensionParity() throws {
        var prodConfig = ErmisClientConfig(
            apiKeyString: "key-1",
            endpointEnviroment: EndpointEnviroment(baseURL: try XCTUnwrap(URL(string: "https://api-trieve.ermis.network/"))),
            isErmis: true
        )
        var testConfig = ErmisClientConfig(
            apiKeyString: "key-1",
            endpointEnviroment: EndpointEnviroment(baseURL: try XCTUnwrap(URL(string: "https://api-test.ermis.network/"))),
            isErmis: true
        )
        var apiConfig = ErmisClientConfig(
            apiKeyString: "key-1",
            endpointEnviroment: EndpointEnviroment(baseURL: try XCTUnwrap(URL(string: "https://api.ermis.network/"))),
            isErmis: true
        )

        // Legacy adoption allowed ONLY for api-trieve.ermis.network
        XCTAssertTrue(prodConfig.allowsLegacyProductionStorageAdoption)
        XCTAssertFalse(testConfig.allowsLegacyProductionStorageAdoption)
        XCTAssertFalse(apiConfig.allowsLegacyProductionStorageAdoption)

        // Main App, NSE, and ShareExtension constructing ErmisClientConfig with the same URL+apiKey
        // produce byte-identical scopeHash, resolvedLocalStorageFolderURL, and mlsStorageFolderURL.
        let nseProdConfig = ErmisClientConfig(
            apiKeyString: "key-1",
            endpointEnviroment: EndpointEnviroment(baseURL: try XCTUnwrap(URL(string: "https://api-trieve.ermis.network"))),
            isErmis: false
        )
        XCTAssertEqual(prodConfig.storageScopeHash, nseProdConfig.storageScopeHash)
        XCTAssertEqual(prodConfig.resolvedLocalStorageFolderURL, nseProdConfig.resolvedLocalStorageFolderURL)
        XCTAssertEqual(prodConfig.mlsStorageFolderURL, nseProdConfig.mlsStorageFolderURL)

        // Distinct origins never share storage directories or effective namespaces
        XCTAssertNotEqual(prodConfig.storageScopeHash, testConfig.storageScopeHash)
        XCTAssertNotEqual(prodConfig.storageScopeHash, apiConfig.storageScopeHash)
        XCTAssertNotEqual(prodConfig.mlsStorageFolderURL, testConfig.mlsStorageFolderURL)
        XCTAssertNotEqual(prodConfig.resolvedLocalStorageFolderURL, testConfig.resolvedLocalStorageFolderURL)
        XCTAssertNotEqual(prodConfig.effectiveStorageNamespace, testConfig.effectiveStorageNamespace)

        // Explicit QA namespace disables legacy production adoption even on api-trieve
        prodConfig.localStorageNamespace = "qa-isolated-1"
        XCTAssertFalse(prodConfig.allowsLegacyProductionStorageAdoption)
        _ = testConfig
        _ = apiConfig
    }

    func testScopedUserDefaultsSharesBackingSuiteWithoutCrossDomainLeakage() {
        let suiteName = "network.ermis.test.scope.\(UUID().uuidString)"
        let backing = UserDefaults(suiteName: suiteName)!
        defer { backing.removePersistentDomain(forName: suiteName) }

        let defaultsA = MlsScopedUserDefaults(backing: backing, keyPrefix: "scope_v2:aaa:")
        let defaultsB = MlsScopedUserDefaults(backing: backing, keyPrefix: "scope_v2:bbb:")

        defaultsA.set("cursor-a", forKey: "ermis_mls_cursor")
        defaultsB.set("cursor-b", forKey: "ermis_mls_cursor")

        XCTAssertEqual(defaultsA.string(forKey: "ermis_mls_cursor"), "cursor-a")
        XCTAssertEqual(defaultsB.string(forKey: "ermis_mls_cursor"), "cursor-b")

        // dictionaryRepresentation only exposes keys owned by that scope
        XCTAssertEqual(defaultsA.dictionaryRepresentation()["ermis_mls_cursor"] as? String, "cursor-a")
        XCTAssertEqual(defaultsA.dictionaryRepresentation().count, 1)

        // Removing in A never touches B
        defaultsA.removeObject(forKey: "ermis_mls_cursor")
        XCTAssertNil(defaultsA.string(forKey: "ermis_mls_cursor"))
        XCTAssertEqual(defaultsB.string(forKey: "ermis_mls_cursor"), "cursor-b")
    }

    func testDirectoryMetadataSidecarValidatesAndFailsClosedOnMismatch() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mls-scope-meta-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let prodScope = MlsStorageScopeConfig(backendBaseUrl: "https://api-trieve.ermis.network", apiKey: "k1")
        let testScope = MlsStorageScopeConfig(backendBaseUrl: "https://api-test.ermis.network", apiKey: "k1")

        try MlsStorageScope.validateOrStampDirectory(tempDir, config: prodScope, adoptedFromLegacy: true)
        // Re-validating with matching scope succeeds
        try MlsStorageScope.validateOrStampDirectory(tempDir, config: prodScope, adoptedFromLegacy: false)

        // Re-validating with mismatched origin fails closed
        XCTAssertThrowsError(
            try MlsStorageScope.validateOrStampDirectory(tempDir, config: testScope, adoptedFromLegacy: false)
        ) { error in
            XCTAssertEqual(
                error as? MlsStorageScopeError,
                .scopeMetadataMismatch(
                    expectedOrigin: "https://api-test.ermis.network",
                    foundOrigin: "https://api-trieve.ermis.network"
                )
            )
        }
    }
}
