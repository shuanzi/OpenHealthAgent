import XCTest
@testable import OpenHealthMacCore

/// Unedited SQLCipher synthetic response snapshot supplied by the backend worker.
/// Source: docs/evidence/pd_s2a_backend_wire_samples.json (integration snapshot, not personal data).
final class BackendWireTests: XCTestCase {
    private func fixture<T: Decodable>(_ key: String, as type: T.Type) throws -> T {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "backend-wire-v2", withExtension: "json"))
        let objects = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try WireJSON.decode(type, from: JSONSerialization.data(withJSONObject: XCTUnwrap(objects[key])))
    }
    func testAllTenBackendEndpoints() throws {
        XCTAssertTrue(try fixture("status", as: SystemStatusModel.self).databaseReady)
        XCTAssertNotNil(try fixture("overview", as: OverviewResponse.self).brief)
        XCTAssertFalse(try fixture("days", as: KeysetPage<DailySummaryRow>.self).items.isEmpty)
        XCTAssertEqual(try fixture("catalog", as: MetricCatalogResponse.self).items.count, 13)
        XCTAssertFalse(try fixture("trend", as: MetricTrendResponse.self).points.isEmpty)
        XCTAssertFalse(try fixture("samples", as: MetricSamplesResponse.self).items.isEmpty)
        XCTAssertEqual(Set(try fixture("sleep", as: SleepResponse.self).segments.map(\.stage)), Set(SleepStage.allCases))
        XCTAssertFalse(try fixture("workouts", as: WorkoutsResponse.self).items.isEmpty)
        XCTAssertFalse(try fixture("pipeline", as: SyncPipelineResponse.self).cloudModel.enabled)
        XCTAssertFalse(try fixture("audit", as: KeysetPage<AuditEventRow>.self).items.isEmpty)
    }
    func testBackendEmptyOverviewAndSleepStayMissing() throws {
        let overview = try fixture("empty_overview", as: OverviewResponse.self)
        XCTAssertNil(overview.localDate)
        XCTAssertNil(overview.brief)
        XCTAssertEqual(overview.kpis.steps.metric, .missing)
        XCTAssertEqual(overview.kpis.workouts.metric, .missing)
        let sleep = try fixture("empty_sleep", as: SleepResponse.self)
        XCTAssertNil(sleep.attributedLocalDate)
        XCTAssertEqual(sleep.summary.state.classify(sleep.summary.asleepTotalMinutes), .missing)
        XCTAssertTrue(sleep.segments.isEmpty)
    }
    func testBackendDeletedNullSampleAndMissingTimezone() throws {
        let samples = try fixture("nullable_samples", as: MetricSamplesResponse.self)
        XCTAssertTrue(samples.items[0].isDeleted)
        XCTAssertNil(samples.items[0].value)
        XCTAssertEqual(TriStateMetricValue(samples.items[0].value), .missing)
        let nullable = Fixtures.samples.replacingOccurrences(of: "\"+08:00\"", with: "null")
        let unknownOffset = try WireJSON.decode(MetricSamplesResponse.self, from: Fixtures.data(nullable))
        XCTAssertNil(unknownOffset.items[0].timezoneOffset)
    }
    func testBackendWorkoutNullDurationAndUnknownOriginalTimezone() throws {
        let workouts = try fixture("nullable_workouts", as: WorkoutsResponse.self)
        XCTAssertNil(workouts.items[0].durationSec)
        XCTAssertNil(workouts.items[0].timezoneOffset)
        XCTAssertTrue(workouts.items[0].startTimeLocal.hasSuffix("+00:00"))
        XCTAssertEqual(TriStateMetricValue(workouts.items[0].durationSec), .missing)
    }
    func testBackendPausedStatusIsNotEmptyReadyWarehouse() throws {
        let status = try fixture("paused_status", as: SystemStatusModel.self)
        XCTAssertEqual(status.processorStatus, .pausedKey)
        XCTAssertFalse(status.databaseReady)
        XCTAssertFalse(status.hasIngestedData)
    }
    func testBackendStandHoursAlreadyNormalized() throws {
        let catalog = try fixture("catalog", as: MetricCatalogResponse.self)
        let stand = try XCTUnwrap(catalog.items.first { $0.metricType == .standHours })
        XCTAssertEqual(stand.normalizedUnit, "h")
        XCTAssertEqual(stand.rawUnit, "min")
        XCTAssertTrue(stand.rawUnitNote?.contains("60") == true)
    }
}

extension BackendWireTests {
    @MainActor func testLiveExternalPreferenceChangeUsesFreshResourceProjection() async throws {
        let backend = try InsightsBackendFixture(ingestedOwner: true)
        try await backend.connect()
        let reader = try XCTUnwrap(backend.reader)
        let admin = try XCTUnwrap(backend.admin)
        func preferences(hidden: Bool) -> MemberPreferences {
            MemberPreferences(sleepTargetMin: 540, maxHrOverride: 200, ageYears: 50,
                elderMobilityEnabled: true, hideScoresMode: hidden, healthAgeOptIn: true)
        }
        _ = try await admin.send(MemberPreferences.self,
            .savePreferences(memberId: backend.owner, preferences: preferences(hidden: true)))
        let model = WorkspaceModel(now: { DesktopDisplay.instant("2026-12-04T12:00:00Z")! },
            clientProvider: { reader }, adminClientProvider: { admin })
        await model.refresh()
        XCTAssertNil(model.error, "phase: \(model.phase)")
        XCTAssertTrue(model.hideScoresMode)
        // A separate API caller updates preferences without updating the model's cached preference.
        _ = try await admin.send(MemberPreferences.self,
            .savePreferences(memberId: backend.owner, preferences: preferences(hidden: false)))
        model.section = .sleep; await model.refresh()
        XCTAssertTrue(model.hideScoresMode)
        XCTAssertNotNil(model.sleep?.sleepDimensions?.efficiencyPct)
        XCTAssertFalse(model.sleepHidesScores)
        model.section = .workouts; await model.refresh()
        let row = try XCTUnwrap(model.displayedWorkout)
        XCTAssertNotNil(row.trainingLoad)
        XCTAssertFalse(model.workoutHidesScores(row))
        let acwr = try XCTUnwrap(model.workouts?.acwr7D28D)
        XCTAssertNotNil(acwr.acwr)
        XCTAssertFalse(model.acwrHidesScores(acwr))
        model.section = .longevity; await model.refresh()
        XCTAssertTrue(model.hideScoresMode)
        XCTAssertNotNil(model.longevity?.dimensions?.first?.relativeChange)
        XCTAssertFalse(model.longevityHidesScores)
    }

    @MainActor func testLiveInsightsSleepWorkoutsCatalogAndMemberPreferences() async throws {
        let backend = try InsightsBackendFixture()
        try await backend.connect()
        let date = "2026-12-04"
        let owner = DesktopQuery(date: date, memberId: backend.owner)
        let overview = try await backend.reader.fetch(OverviewResponse.self, .overview, query: owner)
        let readiness = try XCTUnwrap(overview.readiness)
        XCTAssertEqual(readiness.status, "ready")
        XCTAssertNotNil(readiness.visibleScore(hideScores: false))
        XCTAssertNil(readiness.visibleScore(hideScores: true))
        XCTAssertEqual(readiness.coverage?.coreFactorsReady, 3)
        XCTAssertNotNil(readiness.factors?.first?.effectiveWeight)
        XCTAssertEqual(readiness.adjustments?.vitalsClusterStatus, "notable_cluster")
        XCTAssertEqual(overview.baselineSummary?.nightHrv?.value, 20)
        XCTAssertEqual(overview.baselineSummary?.vitals?.count, 5)
        XCTAssertEqual(overview.baselineSummary?.vitals?["night_hrv_ms"]?.value, 20)
        XCTAssertEqual(overview.latestAgentBrief?.morningOutlook?.summaryMarkdown, "晨间正文含准备度 3/10")
        XCTAssertEqual(overview.latestAgentBrief?.eveningReview?.summaryMarkdown, "晚间正文")
        XCTAssertNotNil(overview.latestAgentBrief?.latest?.recordId)
        XCTAssertNotNil(overview.longevityTeaser?.overallVelocity)
        XCTAssertEqual(overview.memberPreferences?.elderMobilityEnabled, true)
        XCTAssertEqual(overview.acwr7D28D?.acwr, 1)

        let other = try await backend.reader.fetch(OverviewResponse.self, .overview,
                                                   query: DesktopQuery(date: date, memberId: backend.other))
        XCTAssertEqual(other.readiness?.headline, "基线校准中 · 还需 3 晚")
        XCTAssertNil(other.readiness?.visibleScore(hideScores: false))
        XCTAssertNil(other.latestAgentBrief)
        XCTAssertEqual(other.memberPreferences?.elderMobilityEnabled, false)

        let sleep = try await backend.reader.fetch(SleepResponse.self, .sleep, query: owner)
        XCTAssertEqual(sleep.sleepDimensions?.sleepDebt7DH, 7)
        XCTAssertEqual(sleep.sleepDimensions?.sleepDebtTier, "elevated")
        XCTAssertEqual(sleep.sleepDimensions?.efficiencyTier, "high")
        XCTAssertEqual(sleep.sleepDimensions?.coverage?.observedNights7D, 7)
        XCTAssertEqual(sleep.sleepDimensions?.consistency14DMadMin, 0)
        XCTAssertEqual(sleep.sleepDimensions?.restorativePct, 100)
        XCTAssertNotNil(sleep.sleepDimensions?.suggestedBedtimeWindow?.startLocal)
        let training = try await backend.reader.fetch(WorkoutsResponse.self, .workouts,
            query: DesktopQuery(to: date, workoutType: "running", limit: 1, memberId: backend.owner))
        let workout = try XCTUnwrap(training.items.first)
        XCTAssertEqual(workout.hrZonesMinutes?["zone_3"], 1)
        XCTAssertEqual(workout.hrZonesMinutes?["zone_1"], 0)
        XCTAssertEqual(workout.trainingCoverage?.sampleCount, 2)
        XCTAssertEqual(workout.trainingLoadMethod?.zoneWeights, [1, 2, 3, 4, 5])
        XCTAssertEqual(workout.workoutEffortScore, 8)
        XCTAssertEqual(workout.estimatedHrMax, false)
        XCTAssertEqual(training.acwr7D28D?.coverage?.priorActiveWeeks, 3)
        XCTAssertEqual(training.acwr7D28D?.bandLabel, "适宜带")

        func steps(in trajectory: LongevityResponse) -> LongevityDimension.Factor? {
            trajectory.dimensions?.first(where: { $0.dimensionKey == "daily_activity" })?
                .factors?.first { $0.metric == "steps" }
        }

        let longevity = try await backend.reader.fetch(LongevityResponse.self, .longevity, query: owner)
        XCTAssertNil(steps(in: longevity)?.stepTarget)
        XCTAssertNil(steps(in: longevity)?.recentTargetDays)
        XCTAssertEqual(longevity.dimensions?.count, 7)
        XCTAssertEqual(longevity.recentWindow?.days, 30)
        XCTAssertEqual(longevity.slowWindow?.days, 90)
        XCTAssertNotNil(longevity.dimensions?.first?.coverage?.recentObservedDays)
        XCTAssertEqual(longevity.healthAge?.status, "ready")
        XCTAssertNotNil(longevity.healthAge?.offsetYears)
        XCTAssertNotNil(longevity.healthAge?.factors?.first?.effectiveWeight)
        let parentTrajectory = try await backend.reader.fetch(LongevityResponse.self, .longevity, query: DesktopQuery(memberId: backend.other))
        XCTAssertEqual(parentTrajectory.dimensions?.count, 6)
        XCTAssertEqual(parentTrajectory.healthAge?.status, "disabled")
        let parentPreferences = try await backend.admin.send(MemberPreferences.self,
            .savePreferences(memberId: backend.other, preferences: MemberPreferences(elderMobilityEnabled: true)))
        XCTAssertEqual(parentPreferences.elderMobilityEnabled, true)
        let parentWithoutMobilitySamples = try await backend.reader.fetch(LongevityResponse.self, .longevity,
            query: DesktopQuery(date: "2026-12-03", memberId: backend.other))
        XCTAssertEqual(parentWithoutMobilitySamples.dimensions?.count, 6)
        XCTAssertFalse(try XCTUnwrap(parentWithoutMobilitySamples.dimensions).contains { $0.dimensionKey == "mobility" })
        let standard = try await backend.reader.fetch(MetricCatalogResponse.self, .catalog)
        let expanded = try await backend.reader.fetch(MetricCatalogResponse.self, .catalog, query: DesktopQuery(includeOptional: true))
        XCTAssertEqual(standard.items.count, 13)
        XCTAssertEqual(expanded.items.count, 23)
        XCTAssertEqual(expanded.items.first(where: { $0.metricType == .dietaryWaterMl })?.metric, .naturalZero(0))
        let trend = try await backend.reader.fetch(MetricTrendResponse.self, .trend(.nightHrvMs),
            query: DesktopQuery(from: date, to: "2026-12-05", memberId: backend.owner, includeBaseline: true))
        XCTAssertEqual(trend.baselineBand?.p50, 50)
        XCTAssertEqual(trend.points.map(\.state), [.positive, .missing])
        XCTAssertEqual(trend.points.first?.confidence, "low")
        let wristTemperature = try await backend.reader.fetch(MetricTrendResponse.self, .trend(.wristTemperatureDeltaC),
            query: DesktopQuery(from: date, to: date, memberId: backend.owner))
        XCTAssertEqual(wristTemperature.normalizedUnit, "degC")
        XCTAssertEqual(wristTemperature.points.first?.value, 36.5)
        XCTAssertEqual(overview.baselineSummary?.vitals?["wrist_temperature_delta_c"]?.value, 36.5)

        let reader = try XCTUnwrap(backend.reader)
        let admin = try XCTUnwrap(backend.admin)
        let model = WorkspaceModel(clientProvider: { reader }, adminClientProvider: { admin })
        model.section = .familyControl
        await model.refresh()
        XCTAssertEqual(model.memberPreferences?.sleepTargetMin, 540)
        XCTAssertFalse(model.hideScoresMode)
        XCTAssertNil(model.memberPreferences?.stepTarget)
        try await model.saveMemberPreferences(
            MemberPreferences(sleepTargetMin: 540, maxHrOverride: 200, ageYears: 50, stepTarget: 8000,
                              elderMobilityEnabled: true, hideScoresMode: true, healthAgeOptIn: true))
        XCTAssertEqual(model.memberPreferences?.stepTarget, 8000)
        XCTAssertTrue(model.hideScoresMode)
        let hidden = try await backend.reader.fetch(OverviewResponse.self, .overview, query: owner)
        XCTAssertNil(hidden.readiness?.readinessScore)
        XCTAssertNil(hidden.readiness?.readinessRaw)
        XCTAssertEqual(hidden.readiness?.overallBaselineTier, readiness.overallBaselineTier)
        XCTAssertEqual(hidden.memberPreferences?.hideScoresMode, true)
        XCTAssertEqual(hidden.memberPreferences?.stepTarget, 8000)
        XCTAssertEqual(hidden.readiness?.actionTier, readiness.actionTier)
        XCTAssertEqual(hidden.readiness?.coverage, readiness.coverage)
        XCTAssertNil(hidden.readiness?.adjustments?.debtBuffer)
        XCTAssertNil(hidden.readiness?.adjustments?.clusterPenalty)
        let factors = try XCTUnwrap(hidden.readiness?.factors)
        XCTAssertEqual(factors.count, 3)
        for factor in factors {
            XCTAssertNotNil(factor.value)
            XCTAssertNotNil(factor.baselineTier)
            XCTAssertNil(factor.zScore)
            XCTAssertNil(factor.durationZScore)
            XCTAssertNil(factor.efficiencyZScore)
            XCTAssertNil(factor.effectiveWeight)
            XCTAssertNil(factor.baseWeight)
            XCTAssertNil(factor.efficiencyPct)
        }
        XCTAssertNil(hidden.baselineSummary?.vitalsCluster?.clusterPenalty)
        XCTAssertEqual(hidden.latestAgentBrief?.morningOutlook?.summaryMarkdown, "隐藏分数模式下暂不展示归档正文。")
        XCTAssertEqual(hidden.latestAgentBrief?.eveningReview?.title, "归档记录")
        let archived = try await reader.fetch(KeysetPage<AgentRecord>.self, .records, query: DesktopQuery(
            from: date, to: date, memberId: backend.owner, recordType: AgentRecordType.dailyBrief.rawValue))
        let archivedMorning = try XCTUnwrap(archived.items.first { $0.recordKey == "morning_outlook" })
        XCTAssertEqual(archivedMorning.summaryMarkdown, "隐藏分数模式下暂不展示归档正文。")

        let hiddenSleep = try await reader.fetch(SleepResponse.self, .sleep, query: owner)
        XCTAssertEqual(hiddenSleep.sleepDimensions?.durationAdequacy?.sleepDurationH, 8)
        XCTAssertNil(hiddenSleep.sleepDimensions?.sleepDebt7DH)
        XCTAssertNil(hiddenSleep.sleepDimensions?.efficiencyPct)
        XCTAssertNil(hiddenSleep.sleepDimensions?.consistency14DMadMin)
        XCTAssertEqual(hiddenSleep.sleepDimensions?.sleepDebtTier, "elevated")
        XCTAssertEqual(hiddenSleep.sleepDimensions?.efficiencyTier, "high")
        XCTAssertEqual(hiddenSleep.sleepDimensions?.consistencyTier, "regular")

        let hiddenTraining = try await reader.fetch(WorkoutsResponse.self, .workouts,
            query: DesktopQuery(to: date, workoutType: "running", limit: 1, memberId: backend.owner))
        let hiddenWorkout = try XCTUnwrap(hiddenTraining.items.first)
        XCTAssertEqual(hiddenWorkout.hrZonesMinutes, workout.hrZonesMinutes)
        XCTAssertNil(hiddenWorkout.trainingLoad)
        XCTAssertNil(hiddenWorkout.workoutEffortScore)
        XCTAssertEqual(hiddenTraining.acwr7D28D?.bandLabel, "适宜带")
        XCTAssertNil(hiddenTraining.acwr7D28D?.acwr)
        XCTAssertNil(hiddenTraining.acwr7D28D?.load7D)
        XCTAssertNil(hidden.acwr7D28D?.acwr)

        let hiddenTrajectory = try await reader.fetch(LongevityResponse.self, .longevity, query: owner)
        XCTAssertNil(hiddenTrajectory.healthAge)
        let dimension = try XCTUnwrap(hiddenTrajectory.dimensions?.first { $0.dimensionKey == "daily_activity" })
        XCTAssertNil(dimension.relativeChange)
        XCTAssertNotNil(dimension.velocityLabel)
        let hiddenSteps = try XCTUnwrap(steps(in: hiddenTrajectory))
        XCTAssertNil(hiddenSteps.slow)
        XCTAssertNil(hiddenSteps.recent)
        XCTAssertEqual(hiddenSteps.slowTargetDays, 0)
        XCTAssertEqual(hiddenSteps.recentTargetDays, 17)

        try await model.saveMemberPreferences(
            MemberPreferences(ageYears: 55, elderMobilityEnabled: true, hideScoresMode: true, healthAgeOptIn: true))
        XCTAssertNil(model.memberPreferences?.sleepTargetMin)
        XCTAssertNil(model.memberPreferences?.maxHrOverride)
        XCTAssertNil(model.memberPreferences?.stepTarget)
        let withoutTarget = try await reader.fetch(LongevityResponse.self, .longevity, query: owner)
        XCTAssertNil(steps(in: withoutTarget)?.stepTarget)
        XCTAssertNil(steps(in: withoutTarget)?.recentTargetDays)

        let issued = try await backend.admin.send(FamilyAgentTokenIssue.self,
            .issueAgentToken(memberId: backend.owner, label: "Synthetic", allowL3Samples: false, canWriteRecords: false,
                             canWriteMemory: true, canReadMemory: false))
        let detail = try await backend.reader.fetch(FamilyMemberDetails.self, .member(backend.owner))
        let scopes = try XCTUnwrap(detail.agentTokens.first(where: { $0.tokenId == issued.tokenId })?.scopes)
        XCTAssertTrue(scopes.contains("memory:write"))
        XCTAssertFalse(scopes.contains("memory:read"))
    }

    @MainActor func testLiveMemoryViewModelHandlesExternalEditAndFormatError() async throws {
        let backend = try InsightsBackendFixture()
        try await backend.connect()
        let reader = try XCTUnwrap(backend.reader)
        let admin = try XCTUnwrap(backend.admin)
        let model = WorkspaceModel(now: { Date(timeIntervalSince1970: 1_796_385_600) }, clientProvider: { reader },
                                   adminClientProvider: { admin })
        model.section = .agentRecords
        model.showPersonalMemory(true)
        await model.refresh()
        XCTAssertEqual(model.personalMemory?.proposalCount, 0)
        model.selectMember(backend.other)
        XCTAssertNil(model.personalMemory)
        await model.refresh()
        let memory = try XCTUnwrap(model.personalMemory)
        XCTAssertEqual(memory.memberSlug, "parent")
        XCTAssertEqual(memory.profile?.sections?.count, 5)
        XCTAssertEqual(memory.activeContext?.sections?.count, 3)
        XCTAssertEqual(memory.profile?.frontmatter?.revision, 0)
        XCTAssertEqual(memory.proposalCount, 1)
        XCTAssertEqual(memory.expiredPendingCount, 1)
        XCTAssertEqual(memory.activeContext?.sections?["events"]?.count, 0)

        let all = try await reader.fetch(PersonalMemoryResponse.self, .memory,
                                         query: DesktopQuery(memberId: backend.other, includeExpired: true))
        XCTAssertEqual(all.activeContext?.sections?["events"]?.first?.fact, "合成过期项")
        let proposal = try XCTUnwrap(memory.activeContext?.sections?["proposed"]?.first)
        let profile = URL(fileURLWithPath: try XCTUnwrap(memory.diskPath)).appendingPathComponent("profile.md")
        let original = try String(contentsOf: profile, encoding: .utf8)
        try (original + "\n合成外部手写段落\n").write(to: profile, atomically: true, encoding: .utf8)

        await model.resolveMemoryProposal(proposal, action: .accept)
        guard case .memoryEtagConflict(let newEtag) = model.memoryError else { return XCTFail("Expected memory_etag_conflict") }
        XCTAssertNotNil(newEtag)
        XCTAssertNotEqual(newEtag, memory.etag)
        XCTAssertEqual(model.personalMemory?.proposalCount, 1)
        XCTAssertTrue(model.memoryError?.requiresMemoryReload == true)
        await model.refresh()
        XCTAssertNil(model.memoryError)
        XCTAssertEqual(model.personalMemory?.etag, newEtag)
        XCTAssertEqual(model.personalMemory?.profile?.rawUserBlocks?.first?.contains("合成外部手写段落"), true)

        await model.resolveMemoryProposal(proposal, action: .accept)
        await model.refresh()
        XCTAssertEqual(model.personalMemory?.proposalCount, 0)
        XCTAssertEqual(model.personalMemory?.profile?.sections?["goals"]?.first?.fact, "合成记忆提议")
        XCTAssertEqual(model.personalMemory?.profile?.frontmatter?.revision, 1)
        await model.compactMemory()
        await model.refresh()
        XCTAssertEqual(model.personalMemory?.expiredPendingCount, 0)
        XCTAssertFalse(try XCTUnwrap(model.personalMemory?.changelogPreview).isEmpty)

        try "无文件头".write(to: profile, atomically: true, encoding: .utf8)
        let damaged = try await reader.fetch(PersonalMemoryResponse.self, .memory, query: DesktopQuery(memberId: backend.other))
        XCTAssertEqual(damaged.profile?.readOnly, true)
        XCTAssertEqual(damaged.profile?.rawText, "无文件头")
        do {
            _ = try await admin.send(MemoryMutationResponse.self, .compactMemory(memberId: backend.other, expectedEtag: damaged.etag))
            XCTFail("Expected memory_format_corrupted")
        } catch let error as DesktopAdminError {
            XCTAssertEqual(error, .memoryFormatCorrupted)
        }
    }

    @MainActor func testLiveExperimentsSampleGateCorrectionAndAgentFilters() async throws {
        let backend = try InsightsBackendFixture()
        try await backend.connect()
        let reader = try XCTUnwrap(backend.reader)
        let admin = try XCTUnwrap(backend.admin)
        for tag in ["synthetic_locked", "synthetic_ready"] {
            let created = try await admin.send(HabitExperiment.self,
                .createExperiment(memberId: backend.owner, tagKey: tag, title: tag,
                                  targetMetric: "night_hrv_ms", startedDate: "2026-11-20"))
            XCTAssertEqual(created.status, .active)
        }
        let model = WorkspaceModel(clientProvider: { reader }, adminClientProvider: { admin })
        model.section = .longevity
        model.showExperiments(true)
        await model.refresh()
        let items = try XCTUnwrap(model.experiments?.items)
        let locked = try XCTUnwrap(items.first(where: { $0.tagKey == "synthetic_locked" }))
        let ready = try XCTUnwrap(items.first(where: { $0.tagKey == "synthetic_ready" }))
        XCTAssertEqual(locked.sampleProgress?.yesCount, 4)
        XCTAssertNil(locked.unlockedImpact)
        XCTAssertEqual(ready.sampleProgress?.yesCount, 5)
        XCTAssertEqual(ready.sampleProgress?.noCount, 5)
        XCTAssertNotNil(ready.unlockedImpact?.difference)
        XCTAssertEqual(ready.unlockedImpact?.method?.effect, "hodges_lehmann")

        _ = try await admin.send(MemberPreferences.self,
            .savePreferences(memberId: backend.owner, preferences: MemberPreferences(hideScoresMode: true)))
        let hidden = try await reader.fetch(ExperimentsResponse.self, .experiments, query: DesktopQuery(memberId: backend.owner))
        let hiddenReady = try XCTUnwrap(hidden.items?.first { $0.id == ready.id }?.unlockedImpact)
        XCTAssertEqual(hiddenReady.associationDirection, "neutral")
        XCTAssertEqual(hiddenReady.coverage?.pairedDays, 10)
        XCTAssertNil(hiddenReady.difference)
        XCTAssertNil(hiddenReady.medianDiff)
        XCTAssertNil(hiddenReady.pValue)
        XCTAssertNil(hiddenReady.mannWhitneyU)

        await model.updateExperiment(ready, status: .paused, correction: .init(localDate: "2026-12-03", occurred: false, valueText: "已修正"))
        XCTAssertNil(model.experimentError)
        let paused = try await reader.fetch(ExperimentsResponse.self, .experiments,
                                             query: DesktopQuery(memberId: backend.owner, experimentStatus: .paused))
        XCTAssertEqual(paused.items?.map(\.id), [ready.id])
        XCTAssertEqual(paused.recentLogs?.first(where: { $0.source == "mac_correction" })?.valueText, "已修正")
        let other = try await reader.fetch(ExperimentsResponse.self, .experiments, query: DesktopQuery(memberId: backend.other))
        XCTAssertEqual(other.items, [])

        model.section = .agentRecords
        for (filter, expected): (AgentRecordFilter, [String]) in [
            (.morning, ["morning_outlook", "morning_outlook"]), (.evening, ["evening_review"]),
            (.weekly, ["weekly_review_2026_W49"]), (.monitoring, ["monitor-01", "evening_review"])
        ] {
            model.setRecordFilter(filter)
            await model.refresh()
            XCTAssertEqual(model.records?.items.map(\.recordKey), expected)
            XCTAssertEqual(model.selectedRecord?.recordKey, expected.first)
        }
    }
}
