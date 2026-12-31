import Foundation
import FlyingFox
import Testing
@testable import EdgeDaemonKit

struct RequestSecurityPolicyTests {
    private let policy = RequestSecurityPolicy(port: 8137)

    @Test func rejectsAmbiguousOrForeignAuthorities() {
        for host in [nil, "", "127.0.0.1", "127.0.0.1:80", "localhost:8137.evil",
                     "localhost.:8137", "user@localhost:8137", "localhost:8137/path",
                     "localhost:8137, localhost:8137", " localhost:8137", "[::1]:8137"] as [String?] {
            #expect(!policy.allowsAuthority(host: host))
        }
        #expect(policy.allowsAuthority(host: "127.0.0.1:8137"))
        #expect(policy.allowsAuthority(host: "localhost:8137"))
        #expect(policy.allowsAuthority(host: "LOCALHOST:8137"))
    }

    @Test func originsArePinnedRatherThanDerivedFromHost() {
        for origin in ["null", "", "http://evil.example:8137", "https://localhost:8137",
                       "http://localhost:8137/", "http://127.0.0.1:1",
                       "http://localhost:8137 http://evil.example", "http://user@localhost:8137"] {
            #expect(!policy.allowsBrowserOrigin(origin: origin))
        }
        #expect(policy.allowsBrowserOrigin(origin: nil))
        #expect(policy.allowsBrowserOrigin(origin: "http://127.0.0.1:8137"))
        #expect(policy.allowsBrowserOrigin(origin: "http://localhost:8137"))
    }

    @Test func portEightyAcceptsBrowserDefaultPortSerializationOnlyOnThatPort() {
        let defaultPort = RequestSecurityPolicy(port: 80)
        #expect(defaultPort.allowsAuthority(host: "localhost"))
        #expect(defaultPort.allowsBrowserOrigin(origin: "http://localhost"))
        #expect(defaultPort.allowsAuthority(host: "127.0.0.1:80"))
        #expect(!policy.allowsAuthority(host: "localhost"))
        #expect(!policy.allowsBrowserOrigin(origin: "http://localhost"))
    }

    @Test func rejectsMultipleHeaderValuesWhenAvailableFromParser() {
        var request = HTTPRequest(method: .GET, version: .http11, path: "/api/config",
                                  query: [], headers: [.host: "localhost:8137"], body: Data())
        request.headers.addValue("localhost:8137", for: .host)
        #expect(!policy.allows(request))
        request.headers.setValues(["localhost:8137"], for: .host)
        request.headers.addValue("null", for: HTTPHeader("Origin"))
        request.headers.addValue("http://localhost:8137", for: HTTPHeader("Origin"))
        #expect(!policy.allows(request))
    }

    @Test func absoluteFormTargetsCannotSupplyAnotherAuthority() {
        let request = HTTPRequest(method: .GET, version: .http11,
                                  target: .init(path: "http://evil.example/api/config", query: ""),
                                  headers: [.host: "localhost:8137"], body: HTTPBodySequence())
        #expect(!policy.allows(request))
    }
}
