import Testing
@testable import NemsRemote

struct LocalAddressTests {
    @Test(arguments: [
        ("192.168.1.24", "192.168.1.24", 47820),
        (" macbook-pro.local ", "macbook-pro.local", 47820),
        ("macbook.local.", "macbook.local", 47820),
        ("100.101.4.7:51234", "100.101.4.7", 51234),
        ("fd7a:115c:a1e0::1", "fd7a:115c:a1e0::1", 47820),
        ("[fe80::1%en0]:50000", "fe80::1%en0", 50000),
        ("[::1]", "::1", 47820),
    ] as [(String, String, UInt16)])
    func reads(typed: String, host: String, port: UInt16) {
        #expect(LocalAddress(typed) == LocalAddress(host: host, port: port))
    }

    @Test(arguments: [
        "", " ", "http://192.168.1.24", "192.168.1.24/path", "me@host", "host:0", "host:65536", "host:",
        "host:+80", "two words", "192.168.1", "192.168.1.300", "[fe80::1", "[host]:80", "-bad.local", "a..b", "1:2:3",
    ])
    func refuses(_ typed: String) {
        #expect(LocalAddress(typed) == nil)
    }

    @Test func showsThePortOnlyWhenItIsntTheDefault() {
        #expect(LocalAddress(host: "192.168.1.24").text == "192.168.1.24")
        #expect(LocalAddress(host: "192.168.1.24", port: 51234).text == "192.168.1.24:51234")
        #expect(LocalAddress(host: "::1", port: 51234).text == "[::1]:51234")
    }
}
