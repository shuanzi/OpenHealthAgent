import SwiftUI
import OpenHealthMacCore

struct MemberPreferencesCard: View {
    let model: WorkspaceModel
    let preferences: MemberPreferences
    @State private var sleepTarget = ""
    @State private var stepTarget = ""
    @State private var maximumHeartRate = ""
    @State private var age = ""
    @State private var elderMobility = false
    @State private var hideScores = false
    @State private var healthAge = false
    @State private var result: String?

    private var canEdit: Bool { model.canManageFamily && !model.isLoading && !model.isSubmittingFamilyChange }
    private var valid: Bool {
        valid(sleepTarget, range: 240...720) && valid(stepTarget, range: 1...Int.max)
            && valid(maximumHeartRate, range: 100...230) && valid(age, range: 10...120)
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Label("成员偏好", systemImage: "slider.horizontal.3").font(.headline).accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 12) {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        field("睡眠目标（分钟）", text: $sleepTarget, hint: "240–720")
                        field("每日步数目标", text: $stepTarget, hint: "正整数")
                        field("最大心率（次/分）", text: $maximumHeartRate, hint: "100–230")
                        field("年龄（岁）", text: $age, hint: "10–120")
                    }
                    Toggle("启用长辈步行稳定性与步速", isOn: $elderMobility)
                    Toggle("隐藏参考分值（Hide Scores）", isOn: $hideScores)
                    Toggle("启用白盒参考健康年龄", isOn: $healthAge)
                    Button("保存成员偏好", action: save).disabled(!valid || draft == preferences)
                }.disabled(!canEdit)
                if let result { Text(result).font(.callout).foregroundStyle(.secondary) }
            }.monospacedDigit()
        }
        .onChange(of: preferences, initial: true) { _, value in
            sleepTarget = value.sleepTargetMin.map(String.init) ?? ""
            stepTarget = value.stepTarget.map(String.init) ?? ""
            maximumHeartRate = value.maxHrOverride.map(String.init) ?? ""
            age = value.ageYears.map(String.init) ?? ""
            elderMobility = value.elderMobilityEnabled == true
            hideScores = value.hideScoresMode == true
            healthAge = value.healthAgeOptIn == true
        }
    }

    private var draft: MemberPreferences {
        MemberPreferences(sleepTargetMin: Int(sleepTarget), maxHrOverride: Int(maximumHeartRate), ageYears: Int(age),
                          stepTarget: Int(stepTarget),
                          elderMobilityEnabled: elderMobility, hideScoresMode: hideScores, healthAgeOptIn: healthAge)
    }

    private func valid(_ text: String, range: ClosedRange<Int>) -> Bool {
        text.isEmpty || Int(text).map(range.contains) == true
    }

    private func field(_ title: String, text: Binding<String>, hint: String) -> some View {
        GridRow {
            Text(title).font(.callout)
            TextField(title, text: text, prompt: Text("未设置")).labelsHidden().frame(width: 86)
            Text(hint).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func save() {
        let values = draft
        Task {
            do {
                try await model.saveMemberPreferences(values)
                result = "已保存当前成员的偏好。"
            } catch {
                result = (error as? DesktopAdminError ?? .invalidResponse).localizedDescription
            }
        }
    }
}
