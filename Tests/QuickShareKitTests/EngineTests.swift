import CryptoKit
import Network
import XCTest
@testable import QuickShareKit

final class FormatTests: XCTestCase {
    func testProtobufRoundTripIncludingNegativeNumbers() throws {
        let data = ProtoWriter.build {
            $0.int(1, Int64.min); $0.int(2, 300); $0.bool(3, true); $0.string(4, "héllo")
            $0.message(5) { $0.int(1, 1) }; $0.message(5) { $0.int(1, 2) }
        }
        let m = try ProtoMessage(data)
        XCTAssertEqual(m.int64(1), .min)
        XCTAssertEqual(m.int(2), 300)
        XCTAssertTrue(m.bool(3))
        XCTAssertEqual(m.string(4), "héllo")
        XCTAssertEqual(try m.messages(5).map { $0.int(1) }, [1, 2])
    }

    func testGarbageNeverCrashesTheParser() {
        for length in 0..<400 { _ = try? ProtoMessage(randomData(length)) }
        XCTAssertThrowsError(try ProtoMessage(Data([0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0x01]))) // absurd length
        XCTAssertThrowsError(try ProtoMessage(Data(repeating: 0xFF, count: 12)))                 // endless number
    }

    func testEndpointInfoRoundTripAndHiddenDevice() throws {
        let info = try XCTUnwrap(EndpointInfo(EndpointInfo(name: "Haroon’s Mac 🖥", kind: .laptop).serialized))
        XCTAssertEqual(info.name, "Haroon’s Mac 🖥")
        XCTAssertEqual(info.kind, .laptop)
        // Shape of the record captured from a real phone on Wi-Fi: 17 bytes, 0x32, no name.
        let hidden = try XCTUnwrap(EndpointInfo(Data([0x32]) + randomData(16)))
        XCTAssertNil(hidden.name)
        XCTAssertEqual(hidden.kind, .phone)
        XCTAssertNil(EndpointInfo(Data([0x02]) + randomData(16) + Data([200, 65]))) // name longer than record
    }

    func testRealServiceNameFromAPhone() {
        XCTAssertEqual(ServiceName.endpointID(from: "I1FDN0v8n14AAA"), "QC7K")
        XCTAssertEqual(ServiceName.make(endpointID: "QC7K"), "I1FDN0v8n14AAA")
    }

    func testKeysWithLeadingZerosAndHighBits() throws {
        XCTAssertEqual(Ukey2.signedBigEndian(Data([0, 0, 0x7F])), Data([0x7F]))
        XCTAssertEqual(Ukey2.signedBigEndian(Data([0x80])), Data([0, 0x80]))
        for _ in 0..<600 { // enough to hit keys that start with a zero byte
            let key = P256.KeyAgreement.PrivateKey().publicKey
            XCTAssertEqual(try Ukey2.decode(Ukey2.encode(key)).rawRepresentation, key.rawRepresentation)
        }
    }

    func testUnsafeNamesAreTamed() {
        XCTAssertEqual(SafeFiles.component("../../Library/LaunchAgents/evil.plist"), "evil.plist")
        XCTAssertEqual(SafeFiles.component("..\\..\\x.txt"), "x.txt")
        XCTAssertEqual(SafeFiles.component(".zshrc"), "zshrc")
        XCTAssertEqual(SafeFiles.component(".."), "File")
        XCTAssertEqual(SafeFiles.component(""), "File")
        XCTAssertEqual(SafeFiles.component("a\u{202E}gpj.exe"), "a_gpj.exe")
        XCTAssertEqual(SafeFiles.folderComponents("../Trip/./Day 1"), ["Trip", "Day 1"])
        let long = SafeFiles.component(String(repeating: "é", count: 400) + ".jpg")
        XCTAssertLessThanOrEqual(long.utf8.count, 200)
        XCTAssertTrue(long.hasSuffix(".jpg"))
    }

    func testQRCodeMatchesVisibleAndHiddenPhones() throws {
        for _ in 0..<20 { // covers keys of both parities
            let qr = QRSession()
            let encoded = try XCTUnwrap(Data(base64URL: String(qr.url.absoluteString.split(separator: "=").last!)))
            XCTAssertEqual(encoded.count, 35)
            // The phone rebuilds the key from the code; it has to be the same key.
            let rebuilt = try P256.Signing.PublicKey(compressedRepresentation: encoded.dropFirst(2))
            XCTAssertEqual(rebuilt.rawRepresentation, qr.key.publicKey.rawRepresentation)

            var visible = EndpointInfo(name: "Pixel 8 Pro", kind: .phone)
            visible.qrRecord = qr.advertisingToken
            XCTAssertEqual(qr.match(EndpointInfo(visible.serialized)!), .visible)
            XCTAssertNil(QRSession().match(EndpointInfo(visible.serialized)!))

            var hidden = EndpointInfo(name: "", kind: .phone)
            hidden.name = nil
            hidden.qrRecord = try AES.GCM.seal(Data("Pixel 8 Pro".utf8), using: qr.nameKey, authenticating: qr.advertisingToken).combined
            XCTAssertEqual(qr.match(EndpointInfo(hidden.serialized)!), .hidden(name: "Pixel 8 Pro"))
        }
    }

    func testTamperedAndReplayedFramesAreRefused() throws {
        let a = P256.KeyAgreement.PrivateKey(), b = P256.KeyAgreement.PrivateKey()
        let client = try SecureChannel(privateKey: a, peer: b.publicKey, clientInit: Data([1]), serverInit: Data([2]), isServer: false)
        let server = try SecureChannel(privateKey: b, peer: a.publicKey, clientInit: Data([1]), serverInit: Data([2]), isServer: true)
        XCTAssertEqual(client.pin, server.pin)
        XCTAssertEqual(client.pin.count, 4)
        let first = try client.seal(Data("hi".utf8))
        XCTAssertEqual(try server.open(first), Data("hi".utf8))
        XCTAssertThrowsError(try server.open(first)) // replay
        var bad = try client.seal(Data("again".utf8))
        bad[bad.count / 2] ^= 1
        XCTAssertThrowsError(try server.open(bad))
    }
}

/// Whole transfers over real sockets, with both halves of the engine talking to each other.
final class TransferTests: XCTestCase {
    var source: URL!, inbox: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("dropbridge-\(UUID().uuidString)")
        source = base.appendingPathComponent("out"); inbox = base.appendingPathComponent("in")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }

    func makeFile(_ name: String, bytes: Int) throws -> URL {
        let url = source.appendingPathComponent(name)
        try randomData(bytes).write(to: url)
        return url
    }

    struct Outcome { var offer: TransferOffer?; var incoming: IncomingTransfer.Phase?; var outgoing: OutgoingTransfer.Phase?; var pin = "" }

    func run(_ items: [SendItem], accept: Bool = true, timeout: Double = 60,
             onReceiving: ((IncomingTransfer, OutgoingTransfer) -> Void)? = nil,
             afterOffer: (() -> Void)? = nil) throws -> Outcome {
        var outcome = Outcome()
        let receiver = Receiver()
        let visible = expectation(description: "visible"), inDone = expectation(description: "in"), outDone = expectation(description: "out")
        receiver.onStatus = { if $0 == .visible { visible.fulfill() } }
        receiver.start(name: "Test Mac") { self.inbox }
        wait(for: [visible], timeout: 15)
        var outgoing: OutgoingTransfer!
        var reported = false
        receiver.onPhase = { transfer, phase in
            outcome.incoming = phase
            switch phase {
            case .offered(let offer):
                outcome.offer = offer
                afterOffer?()
                transfer.respond(accept: accept)
            case .receiving(let p) where p > 0 && !reported:
                reported = true
                onReceiving?(transfer, outgoing)
            case .finished, .failed: inDone.fulfill()
            default: break
            }
        }
        outgoing = OutgoingTransfer(to: .hostPort(host: "127.0.0.1", port: .init(rawValue: receiver.port!)!), senderName: "Pixel 8 Pro",
                                    endpointID: "TEST", items: items) { phase in
            outcome.outgoing = phase
            switch phase {
            case .waitingForAcceptance(let pin): outcome.pin = pin
            case .finished, .failed: outDone.fulfill()
            default: break
            }
        }
        outgoing.start()
        wait(for: [inDone, outDone], timeout: timeout)
        receiver.stop()
        return outcome
    }

    func testManyKindsOfFilesArriveIntact() throws {
        let urls = try [makeFile("empty.txt", bytes: 0), makeFile("one byte.bin", bytes: 1), makeFile("exact chunk.bin", bytes: 512 * 1024),
                        makeFile("Ünïcode 写真 🎉.jpg", bytes: 700_001), makeFile("movie.mp4", bytes: 30_000_000)]
        let outcome = try run(urls.map(SendItem.file))
        XCTAssertEqual(outcome.outgoing, .finished)
        guard case .finished(let content) = outcome.incoming else { return XCTFail("\(String(describing: outcome.incoming))") }
        XCTAssertEqual(content.files.count, urls.count)
        for url in urls {
            XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: inbox.appendingPathComponent(url.lastPathComponent)), url.lastPathComponent)
        }
        XCTAssertEqual(outcome.offer?.pin, outcome.pin)
        XCTAssertEqual(outcome.offer?.deviceName, "Pixel 8 Pro")
        let xattr = try inbox.appendingPathComponent("movie.mp4").resourceValues(forKeys: [.quarantinePropertiesKey])
        XCTAssertNotNil(xattr.quarantineProperties)
    }

    /// Quick Share on Windows names a file after its number unless every piece of it carries the name.
    /// It also refuses the whole transfer if a name contains : / or \\.
    func testEveryPieceOfAFileCarriesItsName() throws {
        final class WindowsPC: IncomingTransfer {
            var names: [Int64: Set<String?>] = [:]
            override func received(file chunk: PayloadChunk) throws {
                names[chunk.id, default: []].insert(chunk.fileName)
                try super.received(file: chunk)
            }
        }
        let urls = try [makeFile("Report.pdf", bytes: 1_300_000), makeFile("empty.txt", bytes: 0), makeFile("Ünïcode 写真 🎉.jpg", bytes: 10),
                        makeFile("What? 10:30 a\\b.txt", bytes: 10)]
        let ready = expectation(description: "ready"), inDone = expectation(description: "in"), outDone = expectation(description: "out")
        let listener = try NWListener(using: .tcp)
        var pc: WindowsPC?
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { [inbox] connection in
            pc = WindowsPC(connection: connection, saveFolder: inbox!)
            pc?.onPhase = { transfer, phase in
                switch phase {
                case .offered: transfer.respond(accept: true)
                case .finished, .failed: inDone.fulfill()
                default: break
                }
            }
            pc?.open()
        }
        listener.start(queue: .main)
        wait(for: [ready], timeout: 15)
        let outgoing = OutgoingTransfer(to: .hostPort(host: "127.0.0.1", port: listener.port!), senderName: "Mac",
                                        endpointID: "TEST", items: urls.map(SendItem.file)) { phase in
            switch phase { case .finished, .failed: outDone.fulfill(); default: break }
        }
        outgoing.start()
        wait(for: [inDone, outDone], timeout: 30)
        listener.cancel()
        let sent = try XCTUnwrap(pc).names.values
        XCTAssertTrue(sent.allSatisfy { $0.count == 1 }, "a file changed its name partway: \(sent)")
        XCTAssertEqual(Set(sent.flatMap { $0 }), ["Report.pdf", "empty.txt", "Ünïcode 写真 🎉.jpg", "What_ 10_30 a_b.txt"])
    }

    func testTextAndLink() throws {
        let link = URL(string: "https://example.com/a?b=1")!
        let outcome = try run([.text("Salaam 👋\nline two"), .link(link), .link(URL(string: "file:///etc/passwd")!)])
        guard case .finished(let content) = outcome.incoming else { return XCTFail() }
        XCTAssertEqual(content.links, [link])
        XCTAssertEqual(content.texts, ["Salaam 👋\nline two", "file:///etc/passwd"]) // not openable, so only text
    }

    func testExistingFilesAreNeverOverwritten() throws {
        try Data("keep".utf8).write(to: inbox.appendingPathComponent("a.txt"))
        _ = try run([.file(makeFile("a.txt", bytes: 10))])
        XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent("a.txt")), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent("a 2.txt")).count, 10)
    }

    func testDeclineSavesNothing() throws {
        let outcome = try run([.file(makeFile("a.txt", bytes: 10))], accept: false)
        XCTAssertEqual(outcome.outgoing, .failed(.declined))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path), [])
    }

    func testCancelFromEitherSideLeavesNoPartialFile() throws {
        let big = try makeFile("big.bin", bytes: 150_000_000)
        let bySender = try run([.file(big)], onReceiving: { _, out in out.cancel() })
        XCTAssertEqual(bySender.outgoing, .failed(.cancelledHere))
        XCTAssertEqual(bySender.incoming, .failed(.cancelledByPeer, saved: .init()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path), [])

        let byReceiver = try run([.file(big)], onReceiving: { incoming, _ in incoming.cancel() })
        XCTAssertEqual(byReceiver.incoming, .failed(.cancelledHere, saved: .init()))
        XCTAssertEqual(byReceiver.outgoing, .failed(.cancelledByPeer))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path), [])
    }

    func testFileDeletedBeforeAcceptingFailsClearly() throws {
        let url = try makeFile("gone.bin", bytes: 1000)
        let outcome = try run([.file(url)], afterOffer: { try? FileManager.default.removeItem(at: url) })
        XCTAssertEqual(outcome.outgoing, .failed(.fileUnreadable("gone.bin")))
    }

    /// Mac shows a code, phone scans it, Mac finds the phone, sends, and the phone can verify who is sending.
    func testScanningTheCodeSendsWithoutAsking() throws {
        let qr = QRSession(), file = try makeFile("scan.bin", bytes: 300_000)
        let phone = Receiver(), discovery = Discovery(ignoring: nil)
        discovery.qr = qr
        let done = expectation(description: "done")
        var outgoing: OutgoingTransfer?
        discovery.onScan = { device, session in
            XCTAssertEqual(device.name, "Scanned Phone")
            outgoing = OutgoingTransfer(to: device.endpoint, senderName: "Mac", endpointID: "TEST", items: [.file(file)], qr: session) { _ in }
            outgoing?.start()
        }
        phone.onPhase = { transfer, phase in
            if case .offered = phase {
                XCTAssertTrue(transfer.isFromDevice(showing: qr.url))
                XCTAssertFalse(transfer.isFromDevice(showing: QRSession().url))
                transfer.respond(accept: true)
            }
            if case .finished(let content) = phase { XCTAssertEqual(content.files.count, 1); done.fulfill() }
        }
        discovery.start()
        phone.start(name: "Scanned Phone", kind: .phone, scannedCode: qr.url) { self.inbox }
        wait(for: [done], timeout: 20)
        discovery.stop(); phone.stop()
    }

    func testDiscoveryFindsAReceiverByName() throws {
        let receiver = Receiver(), discovery = Discovery(ignoring: nil)
        let found = expectation(description: "found")
        found.assertForOverFulfill = false
        discovery.onChange = { snapshot in
            if snapshot.devices.contains(where: { $0.id == receiver.endpointID && $0.name == "Bonjour Test" }) { found.fulfill() }
        }
        receiver.start(name: "Bonjour Test") { self.inbox }
        discovery.start()
        wait(for: [found], timeout: 15)
        discovery.stop(); receiver.stop()
    }

    func testStrangersCannotCrashTheReceiver() throws {
        let receiver = Receiver()
        let visible = expectation(description: "visible")
        receiver.onStatus = { if $0 == .visible { visible.fulfill() } }
        receiver.onPhase = { _, phase in XCTFail("junk must stay silent, got \(phase)") }
        receiver.start(name: "Test Mac") { self.inbox }
        wait(for: [visible], timeout: 15)
        for junk in [Data("GET / HTTP/1.1\r\n\r\n".utf8), Data([0, 0, 0, 4, 1, 2, 3, 4]), Data([0, 0, 0, 0]), randomData(5000)] {
            let done = expectation(description: "closed")
            let c = NWConnection(host: "127.0.0.1", port: .init(rawValue: receiver.port!)!, using: .tcp)
            c.start(queue: .main)
            c.send(content: junk, completion: .contentProcessed { _ in })
            func drain() { c.receive(minimumIncompleteLength: 1, maximumLength: 9999) { _, _, end, e in end || e != nil ? done.fulfill() : drain() } }
            drain()
            wait(for: [done], timeout: 10)
            c.cancel()
        }
        receiver.stop()
    }
}
