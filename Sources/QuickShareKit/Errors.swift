import Foundation

public enum QuickShareError: Error, Equatable, Sendable {
    case malformedMessage
    case handshakeFailed(String)
    case protocolViolation(String)
    case connectionLost
    case timedOut
    case declined
    case cancelledByPeer
    case cancelledHere
    case peerOutOfSpace
    case notEnoughSpaceHere
    case unsupportedContent
    case fileUnreadable(String)
    case fileUnwritable(String)

    /// What the person sees. Says what happened and what to do next.
    public var userMessage: String {
        switch self {
        case .malformedMessage, .handshakeFailed, .protocolViolation:
            return "The two devices couldn’t understand each other. Try sending again."
        case .connectionLost:
            return "The connection dropped. Keep both devices on the same Wi-Fi and try again."
        case .timedOut:
            return "The other device didn’t answer in time. Wake it up and try again."
        case .declined:
            return "The other device declined."
        case .cancelledByPeer:
            return "The other device cancelled."
        case .cancelledHere:
            return "Cancelled."
        case .peerOutOfSpace:
            return "The other device doesn’t have enough free space."
        case .notEnoughSpaceHere:
            return "This Mac doesn’t have enough free space."
        case .unsupportedContent:
            return "This kind of item can’t be received on a Mac."
        case .fileUnreadable(let name):
            return "“\(name)” couldn’t be read. It may have been moved or changed."
        case .fileUnwritable(let name):
            return "“\(name)” couldn’t be saved. Check the save folder in Settings."
        }
    }
}
