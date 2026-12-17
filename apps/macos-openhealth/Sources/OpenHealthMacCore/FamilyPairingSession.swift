import Foundation

public struct FamilyPairingSession: Sendable {
    public let invitation: FamilyPairingInvitationResponse
    public private(set) var onlineResponse: FamilyDeviceResponse?
    public private(set) var enrollmentResult: FamilyPairingResult?
    public private(set) var consentSummary: String?
    public private(set) var isMailboxCompleted = false

    public init(invitation: FamilyPairingInvitationResponse) { self.invitation = invitation }

    public static func normalizedConfirmationCode(_ code: String) -> String {
        code.filter { !$0.isWhitespace && $0 != "-" }
    }

    public static func displayConfirmationCode(_ code: String) -> String {
        "\(code.prefix(3)) \(code.suffix(3))"
    }

    public mutating func receive(_ mailbox: FamilyPairingMailboxResponse, now: Date = Date()) throws {
        guard mailbox.mailboxId == invitation.mailboxId,
              Date(timeIntervalSince1970: TimeInterval(mailbox.expiresAt)) == invitation.invite.expiresAt,
              now < invitation.invite.expiresAt
        else { throw DesktopAdminError.invalidResponse }

        switch mailbox.status {
        case .waitingDevice: return
        case .completed: isMailboxCompleted = true
        case .responded:
            guard enrollmentResult == nil else { return }
            guard let code = mailbox.confirmationCode, let response = mailbox.deviceResponse else {
                throw DesktopAdminError.invalidDeviceResponse
            }
            let text = String(decoding: try JSONEncoder().encode(response), as: UTF8.self)
            let verified = try invitation.invite.deviceResponse(from: text)
            guard verified.confirmationCode == code else { throw DesktopAdminError.invalidDeviceResponse }
            onlineResponse = verified
        }
    }

    public func enrollmentAction(now: Date = Date()) throws -> DesktopAdminAction {
        guard let response = onlineResponse, let mailboxId = invitation.mailboxId, enrollmentResult == nil,
              !isMailboxCompleted, now < invitation.invite.expiresAt
        else { throw DesktopAdminError.invalidDeviceResponse }
        return .enroll(memberId: invitation.invite.memberId, deviceResponse: response,
                       confirmationCode: response.confirmationCode, mailboxId: mailboxId)
    }

    public mutating func recordEnrollment(_ result: FamilyPairingResult) throws {
        guard result.deviceId == invitation.invite.deviceId, result.pairingEpoch == invitation.invite.pairingEpoch,
              result.status == .active || result.status == .pending
        else { throw DesktopAdminError.invalidResponse }
        enrollmentResult = result
        consentSummary = onlineResponse?.consentSummary
        onlineResponse = nil
    }
}
