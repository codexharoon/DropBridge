// A stand-in for the phone, for testing DropBridge without one.
//   FakePhone send "<Mac name>" file…        finds the Mac on Wi-Fi and sends it files
//   FakePhone receive <folder> [code URL]    becomes visible and accepts files, as if it had scanned the code
import Foundation
import QuickShareKit

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = Array(CommandLine.arguments.dropFirst())
let discovery = Discovery(ignoring: nil), phone = Receiver()
var transfer: OutgoingTransfer?

switch arguments.first {
case "send" where arguments.count > 2:
    let files = arguments.dropFirst(2).map { SendItem.file(URL(fileURLWithPath: $0)) }
    discovery.onChange = { snapshot in
        print("nearby:", snapshot.devices.map(\.name), "hidden:", snapshot.hiddenCount)
        guard transfer == nil, let mac = snapshot.devices.first(where: { $0.name == arguments[1] }) else { return }
        transfer = OutgoingTransfer(to: mac.endpoint, senderName: "Test Phone", endpointID: "TEST", items: Array(files)) { phase in
            print(phase)
            switch phase { case .finished: exit(0); case .failed: exit(1); default: break }
        }
        transfer?.start()
    }
    discovery.start()
case "receive" where arguments.count > 1:
    let folder = URL(fileURLWithPath: arguments[1]), code = arguments.count > 2 ? URL(string: arguments[2]) : nil
    phone.onStatus = { print("status:", $0) }
    phone.onPhase = { incoming, phase in
        print(phase)
        switch phase {
        case .offered:
            if let code { print("signed by the Mac that showed the code:", incoming.isFromDevice(showing: code)) }
            incoming.respond(accept: true)
        case .finished: exit(0)
        case .failed: exit(1)
        default: break
        }
    }
    phone.start(name: "Test Phone", kind: .phone, scannedCode: code) { folder }
default:
    print("usage: FakePhone send <Mac name> file… | receive <folder> [code URL]")
    exit(64)
}
RunLoop.main.run()
