import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Antigravity endpoints")
struct AntigravityEndpointTests {
    typealias Endpoint = AntigravityCLIStrategy.Endpoint

    private func discoveryFile(_ fields: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: fields)
    }

    @Test("Each port in the discovery file keeps its own scheme")
    func daemonPortsKeepTheirScheme() {
        #expect(AntigravityCLIStrategy.daemonEndpoints(httpsPort: 62454, httpPort: 62455) == [
            Endpoint(scheme: .https, port: 62454), Endpoint(scheme: .http, port: 62455),
        ])
        #expect(AntigravityCLIStrategy.daemonEndpoints(httpsPort: 62454, httpPort: nil) == [Endpoint(scheme: .https, port: 62454)])
        #expect(AntigravityCLIStrategy.daemonEndpoints(httpsPort: nil, httpPort: 62455) == [Endpoint(scheme: .http, port: 62455)])
        #expect(AntigravityCLIStrategy.daemonEndpoints(httpsPort: nil, httpPort: nil).isEmpty)
    }

    @Test("A discovery file with only the http port is read over http")
    func httpOnlyDiscoveryFile() throws {
        let data = try discoveryFile(["pid": 42, "httpPort": 62455, "csrfToken": "token"])
        let context = try #require(AntigravityCLIStrategy.daemonContext(from: data) { _ in true })
        #expect(context.endpoints == [Endpoint(scheme: .http, port: 62455)])
        #expect(context.csrfToken == "token")
    }

    @Test("Discovery files that cannot be used are skipped")
    func unusableDiscoveryFiles() throws {
        let exited = try discoveryFile(["pid": 42, "httpsPort": 62454, "csrfToken": "token"])
        #expect(AntigravityCLIStrategy.daemonContext(from: exited) { _ in false } == nil)
        let noToken = try discoveryFile(["pid": 42, "httpsPort": 62454, "csrfToken": ""])
        #expect(AntigravityCLIStrategy.daemonContext(from: noToken) { _ in true } == nil)
        let noPorts = try discoveryFile(["pid": 42, "csrfToken": "token"])
        #expect(AntigravityCLIStrategy.daemonContext(from: noPorts) { _ in true } == nil)
    }

    @Test("Older versions: every port is probed with https, then http")
    func probeOrder() {
        #expect(AntigravityCLIStrategy.probeEndpoints(ports: [1000, 2000]) == [
            Endpoint(scheme: .https, port: 1000), Endpoint(scheme: .http, port: 1000),
            Endpoint(scheme: .https, port: 2000), Endpoint(scheme: .http, port: 2000),
        ])
    }

    @Test("Older versions: requests use the scheme that answered the probe")
    func legacyKeepsProbedScheme() {
        let working = Endpoint(scheme: .http, port: 1000)
        #expect(AntigravityCLIStrategy.legacyEndpoints(working: working, extensionPort: 3000) == [
            working, Endpoint(scheme: .http, port: 3000),
        ])
        #expect(AntigravityCLIStrategy.legacyEndpoints(working: working, extensionPort: 1000) == [working])
        #expect(AntigravityCLIStrategy.legacyEndpoints(working: working, extensionPort: nil) == [working])
    }

    @Test("Endpoints are tried in order until one answers")
    func firstAnswerOrder() async throws {
        let endpoints = [Endpoint(scheme: .https, port: 1), Endpoint(scheme: .http, port: 2), Endpoint(scheme: .http, port: 3)]
        var tried: [Endpoint] = []
        let answer = try await AntigravityCLIStrategy.firstAnswer(from: endpoints) { endpoint in
            tried.append(endpoint)
            guard endpoint.port == 2 else { throw URLError(.secureConnectionFailed) }
            return Data("ok".utf8)
        }
        #expect(answer.endpoint == endpoints[1])
        #expect(answer.data == Data("ok".utf8))
        #expect(tried == Array(endpoints.prefix(2)))
    }

    @Test("When no endpoint answers, the last error is reported")
    func firstAnswerFailure() async {
        let endpoints = [Endpoint(scheme: .https, port: 1), Endpoint(scheme: .http, port: 2)]
        do {
            _ = try await AntigravityCLIStrategy.firstAnswer(from: endpoints) { endpoint in
                throw URLError(endpoint.scheme == .https ? .secureConnectionFailed : .cannotConnectToHost)
            }
            Issue.record("No endpoint answered, so this should throw")
        } catch let error as URLError {
            #expect(error.code == .cannotConnectToHost)
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }

    @Test("URLs use the endpoint's scheme and port")
    func endpointURL() {
        #expect(Endpoint(scheme: .http, port: 62455).description == "http://127.0.0.1:62455")
        #expect(Endpoint(scheme: .https, port: 62454).description == "https://127.0.0.1:62454")
    }
}

/// Opt-in check against the Antigravity app running on this Mac. Set
/// CT_ANTIGRAVITY_LIVE=1 with Antigravity open. Each case copies its discovery
/// file into a temporary folder, keeping only some of the ports, and fetches
/// usage through that copy.
@Suite("Antigravity running on this Mac (opt-in)")
struct AntigravityLiveTests {
    enum Ports: String, CaseIterable, CustomTestStringConvertible {
        case both, httpsOnly, httpOnly
        var testDescription: String { rawValue }
    }

    @Test(
        "Reads usage whichever ports the discovery file lists",
        .enabled(if: ProcessInfo.processInfo.environment["CT_ANTIGRAVITY_LIVE"] != nil),
        arguments: Ports.allCases
    )
    func liveServer(ports: Ports) async throws {
        let real = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true)
        let file = try #require(
            try FileManager.default.contentsOfDirectory(at: real, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "json" },
            "Antigravity has no discovery file; open Antigravity first"
        )
        var info = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        switch ports {
        case .both: break
        case .httpsOnly: info.removeValue(forKey: "httpPort")
        case .httpOnly: info.removeValue(forKey: "httpsPort")
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ct-antigravity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let copy = dir.appendingPathComponent(file.lastPathComponent)
        FileManager.default.createFile(
            atPath: copy.path,
            contents: try JSONSerialization.data(withJSONObject: info),
            attributes: [.posixPermissions: 0o600]
        )

        let strategy = AntigravityCLIStrategy(daemonDirectory: dir)
        let result = try await strategy.fetch(ProviderFetchContext(runtime: .app))
        #expect(result.usage.providerID == .antigravity)
        #expect(result.usage.primary != nil)
    }
}
