import Foundation
import Testing
import VeilCore

struct LocalAddressesTests {
    @Test func loopbackIsOnThisMachine() {
        #expect(LocalAddresses.isOnThisMachine("127.0.0.1"))
        #expect(LocalAddresses.isOnThisMachine("localhost"))
    }

    @Test func anAddressOnNoLocalInterfaceIsNot() {
        // A documentation address no machine is assigned. Through a proxy
        // that completes every TCP handshake itself, a connection to it
        // succeeds and then hangs, so only the interfaces can tell.
        #expect(!LocalAddresses.isOnThisMachine("192.0.2.1"))
    }

    @Test func aNameThatDoesNotResolveIsNot() {
        #expect(!LocalAddresses.isOnThisMachine("no-such-host.invalid"))
    }

    @Test func detectsOccupiedAndFreeLocalTCPPorts() throws {
        let fd = TestSubprocess.cloexecTCPSocket()
        try #require(fd >= 0)
        var closed = false
        defer { if !closed { close(fd) } }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(fd, 1) == 0)

        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        try #require(gotName == 0)
        let port = Int(UInt16(bigEndian: assigned.sin_port))

        #expect(LocalAddresses.isTCPPortInUse(host: "127.0.0.1", port: port))
        close(fd)
        closed = true
        #expect(!LocalAddresses.isTCPPortInUse(host: "127.0.0.1", port: port))
    }

    @Test func nonLocalOrUnresolvableHostIsNotReportedAsPortInUse() {
        #expect(!LocalAddresses.isTCPPortInUse(host: "192.0.2.1", port: 6800))
        #expect(!LocalAddresses.isTCPPortInUse(host: "no-such-host.invalid", port: 6800))
    }
}
