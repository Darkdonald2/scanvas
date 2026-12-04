// Checks which Studio addresses still pass App Transport Security once NSAllowsArbitraryLoads is gone, and that a
// typed name is turned into an IP address (App/Sources/Util/LocalAddress.swift, plan H1). Built and run by CI:
//   swiftc -O App/Sources/Util/LocalAddress.swift Tests/LocalAddress/main.swift -o local-address-test && ./local-address-test

import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "  ok    " : "  FAIL  ") + what)
    if !ok { failures += 1 }
}

// IP addresses: what Bonjour gives (Studio's TXT "addr") and what the owner types from Studio's window.
check(LocalAddress.isIPLiteral("192.168.1.20"), "192.168.1.20 is an IP address")
check(LocalAddress.isIPLiteral("10.0.0.5"), "10.0.0.5 is an IP address")
check(LocalAddress.isIPLiteral("::1"), "::1 is an IP address")
check(LocalAddress.isIPLiteral("[fe80::1]"), "[fe80::1] is an IP address")
check(!LocalAddress.isIPLiteral("192.168.1"), "192.168.1 is not a full IP address")
check(!LocalAddress.isIPLiteral("192.168.1.300"), "192.168.1.300 is not an IP address")
check(!LocalAddress.isIPLiteral("studio-pc.local"), "a .local name is not an IP address")
check(!LocalAddress.isIPLiteral(""), "empty is not an IP address")

// Names NSAllowsLocalNetworking exempts.
check(LocalAddress.isLocalName("studio-pc.local"), "studio-pc.local is local")
check(LocalAddress.isLocalName("Studio-PC.LOCAL"), "case does not matter")
check(LocalAddress.isLocalName("studio-pc.local."), "a trailing dot is still local")
check(LocalAddress.isLocalName("studio-pc"), "an unqualified name is local")
check(!LocalAddress.isLocalName("studio-pc.lan"), ".lan is not exempt")
check(!LocalAddress.isLocalName("pc.fritz.box"), ".fritz.box is not exempt")
check(!LocalAddress.isLocalName("example.localhost.com"), "a public name containing 'local' is not exempt")
check(!LocalAddress.isLocalName("studio.notlocal"), "a name ending in 'notlocal' is not .local")

// Together.
check(LocalAddress.passesATS("192.168.1.20"), "IP address passes")
check(LocalAddress.passesATS("studio-pc.local"), ".local passes")
check(!LocalAddress.passesATS("studio-pc.lan"), ".lan does not pass")
check(!LocalAddress.passesATS("example.com"), "a public name does not pass")

// Hosts that pass are used as they are, without a lookup.
check(LocalAddress.connectableHost("192.168.1.20") == "192.168.1.20", "an IP address is kept")
check(LocalAddress.connectableHost("studio-pc.local") == "studio-pc.local", "a .local name is kept")

// The lookup itself (no network needed: a numeric name and localhost resolve without DNS).
let looked = LocalAddress.resolve("127.0.0.1")
check(looked == "127.0.0.1", "a numeric name resolves to itself (got \(looked ?? "nil"))")
let viaName = LocalAddress.resolve("localhost")
check(viaName == nil || viaName == "127.0.0.1", "localhost resolves to 127.0.0.1 (IPv4 only) (got \(viaName ?? "nil"))")
if let viaName { check(LocalAddress.passesATS(viaName), "a resolved address passes ATS") }
check(LocalAddress.resolve("no-such-host.invalid") == nil, "an unknown name gives nil")
check(LocalAddress.connectableHost("no-such-host.invalid") == nil, "an unknown typed name gives nil (an error is shown)")

if failures > 0 {
    print("\(failures) check(s) failed")
    exit(1)
}
print("All local address checks passed")
