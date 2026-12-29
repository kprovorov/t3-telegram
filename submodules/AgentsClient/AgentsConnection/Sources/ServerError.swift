import AgentsProtocol

/// Why a server cannot be used. Never holds tokens, codes, addresses or contents, so it can be shown and logged.
public enum ServerError: Error, Hashable, Sendable {
    /// No answer, or not one of a T3 Code server.
    case unreachable
    /// Another server answered at the address, as when the device is on another network.
    case anotherServer
    /// The server speaks this version of the protocol (nil if it does not say) and not `OrchestrationProtocol.version`.
    case unsupportedVersion(Int?)
    /// The server does not take the pairing code, because it was used or has expired, or no longer knows this device. Or
    /// there are no credentials for it.
    case credentialRejected
    /// The pairing code does not allow what the app needs.
    case accessNotGranted
    /// This device's clock is more than 5 minutes off, so that the server does not take its proofs.
    case wrongClock
    /// The credentials could not be read or saved, as in a Keychain that is still locked.
    case credentialsUnavailable
    /// The way to the server is not encrypted, and nobody allowed that. Nothing was sent, so the pairing code is still good.
    case unencryptedConnection
    /// The server refused for another reason, such as an error of its own.
    case refused(status: Int, reason: String?)
}
