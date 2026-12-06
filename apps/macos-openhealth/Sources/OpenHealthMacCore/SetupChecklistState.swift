import Foundation

public struct SetupChecklistState: Equatable, Sendable {
    public let runtimeAndRelayReady: Bool
    public let hasAnyActiveDevice: Bool
    public let hasIngestedData: Bool
    public let hasAnyAgentToken: Bool

    public init(runtimeAndAdminReady: Bool, relayVerified: Bool, members: [FamilyMember],
                selectedMemberId: String?, hasLegacyIngestedData: Bool = false) {
        let members = members.filter { !$0.deleting }
        runtimeAndRelayReady = runtimeAndAdminReady && relayVerified
        hasAnyActiveDevice = members.contains { $0.deviceCount > 0 }
        hasIngestedData = selectedMemberId.map { selected in
            members.contains { $0.id == selected && $0.lastIngestedAt != nil }
        } ?? hasLegacyIngestedData
        hasAnyAgentToken = members.contains { $0.agentTokenCount > 0 }
    }

    public var isComplete: Bool { runtimeAndRelayReady && hasAnyActiveDevice && hasIngestedData && hasAnyAgentToken }
}

public enum AgentSetupPreset: String, CaseIterable, Identifiable, Sendable {
    case dailyBrief = "日常简报助手"
    case healthQA = "只读健康问答"

    public var id: Self { self }
    public var details: String { self == .dailyBrief ? "读 L1/L2 + 写回简报" : "仅读 L1/L2" }
    public func issueAction(memberId: String) -> DesktopAdminAction {
        .issueAgentToken(memberId: memberId, label: rawValue, allowL3Samples: false, canWriteRecords: self == .dailyBrief)
    }
}

public enum FamilyControlDestination: String, Sendable {
    case pairing, agent, webhooks
}
