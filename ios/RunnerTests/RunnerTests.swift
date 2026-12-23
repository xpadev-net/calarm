@_weakLinked import AlarmKit
import Foundation
import Flutter
import UIKit
import XCTest
@testable import Runner

class RunnerTests: XCTestCase {

  func testExample() {
    // If you add code to the Runner application, consider adding tests here.
    // See https://developer.apple.com/documentation/xctest for more information about using XCTest.
  }

  func testAlarmKitUsageDescriptionIsConfigured() throws {
    let usageDescription = try XCTUnwrap(
      Bundle.main.object(forInfoDictionaryKey: "NSAlarmKitUsageDescription") as? String
    )

    XCTAssertFalse(usageDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
  }

  func testStablePlatformAlarmIdIsDeterministicAndUuidBacked() throws {
    let first = calarmPlatformAlarmId(for: "reservation-1")
    let second = calarmPlatformAlarmId(for: "reservation-1")
    let different = calarmPlatformAlarmId(for: "reservation-2")

    XCTAssertEqual(first, second)
    XCTAssertNotEqual(first, different)
    XCTAssertNotNil(UUID(uuidString: first))
    XCTAssertEqual(first.split(separator: "-")[2].first, "5")
  }

  @available(iOS 26.0, *)
  func testAlarmKitInventoryStatusMapsAlertingAndScheduledStates() {
    XCTAssertEqual(inventoryStatus(for: .scheduled), "scheduled")
    XCTAssertEqual(inventoryStatus(for: .alerting), "ringing")
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeDuplicateScheduleFailureRemainsRecoverable() async {
    let fake = FakeAlarmKitNativeClient()
    fake.gateFirstSchedule = true
    fake.failFirstSchedule = true
    fake.gatedScheduleAttempts = [2]
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest()
    clearMirror()
    defer { clearMirror() }

    let first = Task { @MainActor in await bridge.scheduleAlarm(request) }
    while !fake.firstScheduleStarted { await Task.yield() }
    let second = Task { @MainActor in await bridge.scheduleAlarm(request) }
    await Task.yield()
    fake.allowFirstScheduleToFinish = true

    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    let firstResult = await first.value
    while !fake.gatedScheduleStartedAttempts.contains(2) { await Task.yield() }
    XCTAssertFalse(mirrorContains(platformAlarmId))
    fake.allowGatedSchedules = true
    let secondResult = await second.value
    XCTAssertEqual(firstResult.failureReason, "nativeError")
    XCTAssertEqual(secondResult.status, "success")
    XCTAssertEqual(fake.maxActiveSchedules, 1)
    XCTAssertEqual(fake.nativeAlarmIds, Set([platformAlarmId.uppercased()]))
    XCTAssertTrue(mirrorContains(platformAlarmId))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeAlarmLimitKeepsNearestAlarms() async {
    let fake = FakeAlarmKitNativeClient()
    fake.alarmLimit = 1
    let bridge = AlarmKitBridge(nativeClient: fake)
    func request(_ name: String, _ offset: TimeInterval, sound: String = "default")
      -> ScheduleRequest
    {
      let date = Date(timeIntervalSince1970: 1_900_000_000 + offset)
      return ScheduleRequest(
        occurrenceId: "occurrence-\(name)",
        reservationId: "reservation-\(name)",
        wakePlanId: "wake-plan-1",
        scheduledAt: date,
        targetAt: date,
        soundId: sound,
        vibrationEnabled: true
      )
    }
    let farId = calarmPlatformAlarmId(for: "reservation-far")
    let nearId = calarmPlatformAlarmId(for: "reservation-near")
    clearMirror()
    defer { clearMirror() }

    let far = await bridge.scheduleAlarm(request("far", 3600))
    XCTAssertEqual(far.status, "success")
    let near = await bridge.scheduleAlarm(request("near", 0))
    XCTAssertEqual(near.status, "success")
    XCTAssertEqual(fake.nativeAlarmIds, Set([nearId.uppercased()]))
    XCTAssertFalse(mirrorContains(farId))

    let further = await bridge.scheduleAlarm(request("further", 7200))
    XCTAssertEqual(further.failureReason, "alarmLimit")
    XCTAssertNil(further.platformAlarmId)
    XCTAssertEqual(fake.nativeAlarmIds, Set([nearId.uppercased()]))

    // A request that never fit may return at the same generation, edited.
    fake.alarmLimit = nil
    let edited = await bridge.scheduleAlarm(request("further", 7200, sound: "other"))
    XCTAssertEqual(edited.status, "success")
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeAlarmLimitKeepsTheFurtherAlarmWhenTheRetryFails() async {
    let fake = FakeAlarmKitNativeClient()
    fake.alarmLimit = 1
    // The far alarm, the rejected request, then the retry that fails.
    fake.failedScheduleAttempts = [3]
    let bridge = AlarmKitBridge(nativeClient: fake)
    func request(_ name: String, _ offset: TimeInterval) -> ScheduleRequest {
      let date = Date(timeIntervalSince1970: 1_900_000_000 + offset)
      return ScheduleRequest(
        occurrenceId: "occurrence-\(name)",
        reservationId: "reservation-\(name)",
        wakePlanId: "wake-plan-1",
        scheduledAt: date,
        targetAt: date,
        soundId: "default",
        vibrationEnabled: true
      )
    }
    let farId = calarmPlatformAlarmId(for: "reservation-far")
    clearMirror()
    defer { clearMirror() }

    let far = await bridge.scheduleAlarm(request("far", 3600))
    XCTAssertEqual(far.status, "success")
    let near = await bridge.scheduleAlarm(request("near", 0))

    XCTAssertEqual(near.status, "failure")
    XCTAssertEqual(fake.nativeAlarmIds, Set([farId.uppercased()]))
    XCTAssertTrue(mirrorContains(farId))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testSetCoverageNoticeWithoutDateOnlyRemovesTheNotice() async {
    let bridge = AlarmKitBridge(nativeClient: FakeAlarmKitNativeClient())

    let response = await methodChannelValue(
      bridge,
      method: "setCoverageNotice",
      arguments: ["schemaVersion": 1] as [String: Any?]
    )

    XCTAssertEqual((response as? [String: Any?])?["schemaVersion"] as? Int, 1)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeScheduleFailureRemovesMirrorBeforeRetry() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failFirstSchedule = true
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-cleanup")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let firstResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(firstResult.failureReason, "nativeError")
    XCTAssertFalse(mirrorContains(platformAlarmId))

    let retryResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(retryResult.status, "success")
    XCTAssertTrue(mirrorContains(platformAlarmId))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeStableReservationRetryUpdatesRecreatedOccurrence() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let original = makeScheduleRequest("reservation-recreated")
    let recreated = makeScheduleRequest(
      "reservation-recreated",
      occurrenceId: "occurrence-recreated",
      reservationGeneration: 1
    )
    let platformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    clearMirror()
    defer { clearMirror() }

    let originalResult = await bridge.scheduleAlarm(original)
    XCTAssertEqual(originalResult.status, "success")
    let retryResult = await bridge.scheduleAlarm(recreated)
    XCTAssertEqual(retryResult.status, "success")
    XCTAssertEqual(fake.scheduleAttempts, 2)
    XCTAssertEqual(fake.cancelCalls, 1)
    let replacementPlatformAlarmId = retryResult.platformAlarmId
    XCTAssertNotNil(replacementPlatformAlarmId)
    XCTAssertNotEqual(replacementPlatformAlarmId, platformAlarmId)

    let inventory = await inventoryValue(bridge)
    let rows = (inventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["reservationId"] as? String, original.reservationId)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, recreated.occurrenceId)
    XCTAssertEqual(
      rows?.first?["platformAlarmId"] as? String,
      replacementPlatformAlarmId
    )
    XCTAssertFalse(mirrorContains(platformAlarmId))
    XCTAssertTrue(mirrorContains(replacementPlatformAlarmId!))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsOccurrenceHijackAndCrossPlanRebindBeforeSideEffects() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let original = makeScheduleRequest("reservation-owned")
    let hijack = ScheduleRequest(
      occurrenceId: original.occurrenceId,
      reservationId: "reservation-foreign",
      wakePlanId: original.wakePlanId,
      scheduledAt: original.scheduledAt,
      targetAt: original.targetAt,
      soundId: original.soundId,
      vibrationEnabled: original.vibrationEnabled
    )
    let crossPlan = ScheduleRequest(
      occurrenceId: "occurrence-cross-plan",
      reservationId: original.reservationId,
      wakePlanId: "wake-plan-foreign",
      scheduledAt: original.scheduledAt,
      targetAt: original.targetAt,
      soundId: original.soundId,
      vibrationEnabled: original.vibrationEnabled
    )
    clearMirror()
    defer { clearMirror() }

    let originalResult = await bridge.scheduleAlarm(original)
    XCTAssertEqual(originalResult.status, "success")
    let hijackResult = await bridge.scheduleAlarm(hijack)
    let crossPlanResult = await bridge.scheduleAlarm(crossPlan)

    XCTAssertEqual(hijackResult.failureReason, "invalidRequest")
    XCTAssertEqual(crossPlanResult.status, "failure")
    XCTAssertEqual(fake.scheduleAttempts, 1)
    let inventory = await inventoryValue(bridge)
    let rows = (inventory as? [String: Any?])?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, original.occurrenceId)
    XCTAssertEqual(rows?.first?["wakePlanId"] as? String, original.wakePlanId)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeLostScheduleReplyReconcilesAfterRestartWithoutDuplicateOrStranding() async {
    let fake = FakeAlarmKitNativeClient()
    let reservationId = "reservation-lost-reply"
    let occurrenceId = "occurrence-lost-reply"
    let wakePlanId = "wake-plan-1"
    let platformAlarmId = calarmPlatformAlarmId(for: reservationId)
    var occurrencePayload = makeSchedulePayload(occurrenceId: occurrenceId)
    occurrencePayload["reservationId"] = reservationId
    let scheduleArguments: [String: Any?] = [
      "schemaVersion": 1,
      "occurrences": [occurrencePayload],
    ]
    clearMirror()
    defer { clearMirror() }

    let originalBridge = AlarmKitBridge(nativeClient: fake)
    // Native scheduling completes, but the application discards the reply as
    // if the MethodChannel transport/process were lost immediately afterward.
    _ = await methodChannelValue(
      originalBridge,
      method: "scheduleOccurrences",
      arguments: scheduleArguments
    )
    XCTAssertEqual(fake.scheduleAttempts, 1)

    let restartedBridge = AlarmKitBridge(nativeClient: fake)
    let inventory = await methodChannelValue(
      restartedBridge,
      method: "getInventory",
      arguments: ["schemaVersion": 1]
    )
    let rows = (inventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["reservationId"] as? String, reservationId)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, occurrenceId)
    XCTAssertEqual(rows?.first?["wakePlanId"] as? String, wakePlanId)
    XCTAssertEqual(rows?.first?["platformAlarmId"] as? String, platformAlarmId)

    let retry = await methodChannelValue(
      restartedBridge,
      method: "scheduleOccurrences",
      arguments: scheduleArguments
    )
    let retryRows = (retry as? [String: Any?])?["occurrences"]
      as? [[String: Any?]]
    XCTAssertEqual(retryRows?.first?["status"] as? String, "success")
    XCTAssertEqual(retryRows?.first?["platformAlarmId"] as? String, platformAlarmId)
    XCTAssertEqual(fake.scheduleAttempts, 1)
    XCTAssertEqual(fake.nativeAlarmIds, Set([platformAlarmId.uppercased()]))

    let cancel = await methodChannelValue(
      restartedBridge,
      method: "cancelOccurrences",
      arguments: [
        "schemaVersion": 1,
        "alarms": [[
          "occurrenceId": occurrenceId,
          "reservationId": reservationId,
          "platformAlarmId": platformAlarmId,
        ]],
      ]
    )
    let cancelRows = (cancel as? [String: Any?])?["alarms"]
      as? [[String: Any?]]
    XCTAssertEqual(cancelRows?.first?["status"] as? String, "success")
    XCTAssertTrue(fake.nativeAlarmIds.isEmpty)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeLostReplacementReplyRestoresPriorTupleBeforeRestartInventory() async {
    let fake = FakeAlarmKitNativeClient()
    fake.inventoryErrorOnCall = 3
    let reservationId = "reservation-lost-replacement-reply"
    let originalOccurrenceId = "occurrence-before-lost-replacement"
    let replacementOccurrenceId = "occurrence-after-lost-replacement"
    let platformAlarmId = calarmPlatformAlarmId(for: reservationId)
    var originalPayload = makeSchedulePayload(occurrenceId: originalOccurrenceId)
    originalPayload["reservationId"] = reservationId
    var replacementPayload = makeSchedulePayload(occurrenceId: replacementOccurrenceId)
    replacementPayload["reservationId"] = reservationId
    replacementPayload["reservationGeneration"] = 1
    let originalArguments: [String: Any?] = [
      "schemaVersion": 1,
      "occurrences": [originalPayload],
    ]
    let replacementArguments: [String: Any?] = [
      "schemaVersion": 1,
      "occurrences": [replacementPayload],
    ]
    clearMirror()
    defer { clearMirror() }

    let interruptedBridge = AlarmKitBridge(
      nativeClient: fake,
      replacementBeforeCommit: {
        throw FakeAlarmKitNativeClient.FakeError.scheduleFailed
      }
    )
    _ = await methodChannelValue(
      interruptedBridge,
      method: "scheduleOccurrences",
      arguments: originalArguments
    )
    XCTAssertEqual(fake.scheduleAttempts, 1)

    // The distinct candidate exists, but the reply is lost before the verified
    // phase and recovery inventory is unavailable to the interrupted bridge.
    let interrupted = await methodChannelValue(
      interruptedBridge,
      method: "scheduleOccurrences",
      arguments: replacementArguments
    )
    XCTAssertEqual(fake.scheduleAttempts, 2)
    let interruptedRows = (interrupted as? [String: Any?])?["occurrences"]
      as? [[String: Any?]]
    XCTAssertEqual(interruptedRows?.first?["status"] as? String, "failure")
    XCTAssertNil(interruptedRows?.first?["platformAlarmId"] as? String)
    XCTAssertEqual(fake.nativeAlarmIds.count, 2)
    XCTAssertTrue(mirrorContains(platformAlarmId))

    fake.inventoryErrorOnCall = nil
    let restartedBridge = AlarmKitBridge(nativeClient: fake)

    fake.inventoryError = true
    await restartedBridge.reconcileMirror(
      withNativeAlarmIds: [platformAlarmId]
    )
    XCTAssertNotNil(UserDefaults.standard.data(forKey: replacementJournalKey))
    fake.inventoryError = false

    let unrelatedPlatformAlarmId = calarmPlatformAlarmId(
      for: "reservation-observer-unknown"
    )
    fake.nativeAlarmIds.insert(unrelatedPlatformAlarmId.uppercased())
    await restartedBridge.reconcileMirror(
      withNativeAlarmIds: [platformAlarmId]
    )
    XCTAssertNotNil(UserDefaults.standard.data(forKey: replacementJournalKey))
    fake.nativeAlarmIds.remove(unrelatedPlatformAlarmId.uppercased())

    // Launch is a wake hint. Transactional inventory sees both live alarms,
    // cancels the candidate, and retains the old tuple.
    await restartedBridge.reconcileMirrorOnObservationStart()
    XCTAssertNil(UserDefaults.standard.data(forKey: replacementJournalKey))
    let inventory = await methodChannelValue(
      restartedBridge,
      method: "getInventory",
      arguments: ["schemaVersion": 1]
    )
    let rows = (inventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["reservationId"] as? String, reservationId)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, originalOccurrenceId)
    XCTAssertEqual(rows?.first?["wakePlanId"] as? String, "wake-plan-1")
    XCTAssertEqual(rows?.first?["platformAlarmId"] as? String, platformAlarmId)
    XCTAssertEqual(fake.scheduleAttempts, 2)
    XCTAssertEqual(
      fake.scheduledRequests[platformAlarmId]?.occurrenceId,
      originalOccurrenceId
    )

    let retry = await methodChannelValue(
      restartedBridge,
      method: "scheduleOccurrences",
      arguments: replacementArguments
    )
    let retryRows = (retry as? [String: Any?])?["occurrences"]
      as? [[String: Any?]]
    XCTAssertEqual(retryRows?.first?["status"] as? String, "success")
    let replacementPlatformAlarmId = retryRows?.first?["platformAlarmId"] as? String
    XCTAssertNotNil(replacementPlatformAlarmId)
    XCTAssertNotEqual(replacementPlatformAlarmId, platformAlarmId)
    XCTAssertEqual(fake.scheduleAttempts, 3)
    XCTAssertEqual(fake.nativeAlarmIds.count, 1)
    XCTAssertEqual(
      fake.scheduledRequests[replacementPlatformAlarmId!]?.occurrenceId,
      replacementOccurrenceId
    )
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeSameOccurrenceConfigurationUpdateRequiresHigherGeneration() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let original = makeScheduleRequest("reservation-config-retry")
    let equalGenerationUpdate = ScheduleRequest(
      occurrenceId: original.occurrenceId,
      reservationId: original.reservationId,
      wakePlanId: original.wakePlanId,
      scheduledAt: original.scheduledAt.addingTimeInterval(60),
      targetAt: original.targetAt.addingTimeInterval(60),
      soundId: "updated",
      vibrationEnabled: false
    )
    let updated = ScheduleRequest(
      occurrenceId: equalGenerationUpdate.occurrenceId,
      reservationId: equalGenerationUpdate.reservationId,
      reservationGeneration: original.reservationGeneration + 1,
      wakePlanId: equalGenerationUpdate.wakePlanId,
      scheduledAt: equalGenerationUpdate.scheduledAt,
      targetAt: equalGenerationUpdate.targetAt,
      soundId: equalGenerationUpdate.soundId,
      vibrationEnabled: equalGenerationUpdate.vibrationEnabled
    )
    clearMirror()
    defer { clearMirror() }

    let originalResult = await bridge.scheduleAlarm(original)
    XCTAssertEqual(originalResult.status, "success")
    let equalGenerationResult = await bridge.scheduleAlarm(equalGenerationUpdate)
    XCTAssertEqual(equalGenerationResult.failureReason, "invalidRequest")
    XCTAssertEqual(fake.scheduleAttempts, 1)
    let updatedResult = await bridge.scheduleAlarm(updated)
    XCTAssertEqual(updatedResult.status, "success")
    XCTAssertEqual(fake.scheduleAttempts, 2)
    XCTAssertEqual(fake.cancelCalls, 1)

    let originalPlatformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    XCTAssertNotEqual(updatedResult.platformAlarmId, originalPlatformAlarmId)
    let stored = fake.scheduledRequests[updatedResult.platformAlarmId!]
    XCTAssertEqual(stored?.scheduledAt, updated.scheduledAt)
    XCTAssertEqual(stored?.targetAt, updated.targetAt)
    XCTAssertEqual(stored?.soundId, updated.soundId)
    XCTAssertEqual(stored?.vibrationEnabled, updated.vibrationEnabled)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeReplacementFailureRestoresPriorNativeAlarmAndMirror() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failedScheduleAttempts = [2]
    let bridge = AlarmKitBridge(nativeClient: fake)
    let original = makeScheduleRequest("reservation-replacement-rollback")
    let replacement = makeScheduleRequest(
      "reservation-replacement-rollback",
      occurrenceId: "occurrence-replacement",
      reservationGeneration: 1
    )
    let platformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    clearMirror()
    defer { clearMirror() }

    let originalResult = await bridge.scheduleAlarm(original)
    XCTAssertEqual(originalResult.status, "success")

    let replacementResult = await bridge.scheduleAlarm(replacement)
    XCTAssertEqual(replacementResult.status, "failure")
    XCTAssertEqual(replacementResult.failureReason, "nativeError")
    XCTAssertNil(replacementResult.platformAlarmId)
    XCTAssertEqual(fake.cancelCalls, 0)
    XCTAssertTrue(fake.nativeAlarmIds.contains(platformAlarmId.uppercased()))
    XCTAssertEqual(
      fake.scheduledRequests[platformAlarmId]?.occurrenceId,
      original.occurrenceId
    )
    XCTAssertTrue(mirrorContains(platformAlarmId))

    let inventory = await inventoryValue(bridge)
    let rows = (inventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, original.occurrenceId)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeReplacementUnknownOutcomeKeepsRecoverablePriorIdentity() async {
    let fake = FakeAlarmKitNativeClient()
    fake.throwAfterMutationScheduleAttempts = [2]
    let bridge = AlarmKitBridge(nativeClient: fake)
    let original = makeScheduleRequest("reservation-replacement-unknown")
    let replacement = makeScheduleRequest(
      "reservation-replacement-unknown",
      occurrenceId: "occurrence-replacement-unknown",
      reservationGeneration: 1
    )
    let platformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    clearMirror()
    defer { clearMirror() }

    let originalResult = await bridge.scheduleAlarm(original)
    XCTAssertEqual(originalResult.status, "success")
    let replacementResult = await bridge.scheduleAlarm(replacement)
    XCTAssertEqual(replacementResult.status, "failure")
    XCTAssertEqual(replacementResult.failureReason, "nativeError")
    XCTAssertNil(replacementResult.platformAlarmId)
    XCTAssertTrue(fake.nativeAlarmIds.contains(platformAlarmId.uppercased()))
    XCTAssertEqual(fake.nativeAlarmIds.count, 1)
    XCTAssertTrue(mirrorContains(platformAlarmId))
    XCTAssertFalse(pendingMirrorContains(platformAlarmId))

    let blockedCancel = await bridge.cancelAlarm([
      "occurrenceId": original.occurrenceId,
      "reservationId": original.reservationId,
      "platformAlarmId": platformAlarmId,
    ])
    XCTAssertEqual(blockedCancel["status"] as? String, "success")
    XCTAssertEqual(fake.cancelCalls, 2)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeOldCancelFailureAbortsCandidateAndKeepsOldAlarm() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failedCancelAttempts = [1]
    var postRetireSeamCalls = 0
    let bridge = AlarmKitBridge(
      nativeClient: fake,
      replacementAfterRetireBeforeCommit: {
        postRetireSeamCalls += 1
      }
    )
    let original = makeScheduleRequest("reservation-replacement-recovery")
    let replacement = makeScheduleRequest(
      "reservation-replacement-recovery",
      occurrenceId: "occurrence-replacement-recovery",
      reservationGeneration: 1
    )
    let platformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    clearMirror()
    defer { clearMirror() }

    let originalResult = await bridge.scheduleAlarm(original)
    XCTAssertEqual(originalResult.status, "success")

    let failedReplacement = await bridge.scheduleAlarm(replacement)
    XCTAssertEqual(failedReplacement.status, "failure")
    XCTAssertNil(failedReplacement.platformAlarmId)
    XCTAssertEqual(postRetireSeamCalls, 0)
    XCTAssertEqual(fake.cancelCalls, 2)
    XCTAssertTrue(mirrorContains(platformAlarmId))
    XCTAssertFalse(pendingMirrorContains(platformAlarmId))
    XCTAssertTrue(fake.nativeAlarmIds.contains(platformAlarmId.uppercased()))
    XCTAssertEqual(
      fake.scheduledRequests[platformAlarmId]?.occurrenceId,
      original.occurrenceId
    )

    let recoveredInventory = await inventoryValue(bridge)
    let recoveredRows = (recoveredInventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(recoveredRows?.first?["occurrenceId"] as? String, original.occurrenceId)
    XCTAssertTrue(mirrorContains(platformAlarmId))
    XCTAssertFalse(pendingMirrorContains(platformAlarmId))
    XCTAssertEqual(
      fake.scheduledRequests[platformAlarmId]?.occurrenceId,
      original.occurrenceId
    )

    let replacementRetry = await bridge.scheduleAlarm(replacement)
    XCTAssertEqual(replacementRetry.status, "success")
    XCTAssertNotEqual(replacementRetry.platformAlarmId, platformAlarmId)
    XCTAssertEqual(
      fake.scheduledRequests[replacementRetry.platformAlarmId!]?.occurrenceId,
      replacement.occurrenceId
    )
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeOldCancelThrowAfterMutationCommitsVerifiedCandidate() async {
    let fake = FakeAlarmKitNativeClient()
    fake.throwAfterMutationCancelAttempts = [1]
    var postRetireSeamCalls = 0
    let bridge = AlarmKitBridge(
      nativeClient: fake,
      replacementAfterRetireBeforeCommit: {
        postRetireSeamCalls += 1
      }
    )
    let original = makeScheduleRequest("reservation-cancel-ambiguous")
    let replacement = makeScheduleRequest(
      original.reservationId,
      occurrenceId: "occurrence-after-ambiguous-cancel",
      reservationGeneration: 1
    )
    let oldPlatformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    clearMirror()
    defer { clearMirror() }

    let originalResult = await bridge.scheduleAlarm(original)
    XCTAssertEqual(originalResult.status, "success")
    let result = await bridge.scheduleAlarm(replacement)

    XCTAssertEqual(result.status, "success")
    XCTAssertEqual(postRetireSeamCalls, 1)
    XCTAssertNotEqual(result.platformAlarmId, oldPlatformAlarmId)
    XCTAssertEqual(fake.nativeAlarmIds.count, 1)
    XCTAssertFalse(fake.nativeAlarmIds.contains(oldPlatformAlarmId.uppercased()))
    XCTAssertEqual(
      fake.scheduledRequests[result.platformAlarmId!]?.occurrenceId,
      replacement.occurrenceId
    )
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeLostRetirementReplyCommitsSoleCandidateAfterRestart() async {
    let fake = FakeAlarmKitNativeClient()
    let original = makeScheduleRequest("reservation-lost-committed-replacement")
    let replacement = makeScheduleRequest(
      original.reservationId,
      occurrenceId: "occurrence-lost-committed-replacement",
      reservationGeneration: 1
    )
    clearMirror()
    defer { clearMirror() }

    let firstBridge = AlarmKitBridge(
      nativeClient: fake,
      replacementAfterRetireBeforeCommit: {
        throw FakeAlarmKitNativeClient.FakeError.scheduleFailed
      }
    )
    let originalResult = await firstBridge.scheduleAlarm(original)
    XCTAssertEqual(originalResult.status, "success")
    let lostReply = await firstBridge.scheduleAlarm(replacement)
    XCTAssertEqual(lostReply.status, "failure")
    XCTAssertNil(lostReply.platformAlarmId)
    XCTAssertEqual(fake.nativeAlarmIds.count, 1)
    let oldPlatformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    let newPlatformAlarmId = fake.nativeAlarmIds
      .map { $0.lowercased() }
      .first { $0 != oldPlatformAlarmId }
    XCTAssertNotNil(newPlatformAlarmId)

    let restartedBridge = AlarmKitBridge(nativeClient: fake)
    // Launch is a wake hint. Transactional inventory sees candidate-only and
    // commits it rather than retaining the absent old tuple.
    await restartedBridge.reconcileMirrorOnObservationStart()
    XCTAssertNil(UserDefaults.standard.data(forKey: replacementJournalKey))
    let inventory = await inventoryValue(restartedBridge)
    let rows = (inventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["reservationId"] as? String, original.reservationId)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, replacement.occurrenceId)
    XCTAssertEqual(rows?.first?["platformAlarmId"] as? String, newPlatformAlarmId)

    let scheduleAttemptsBeforeRetry = fake.scheduleAttempts
    let retry = await restartedBridge.scheduleAlarm(replacement)
    XCTAssertEqual(retry.status, "success")
    XCTAssertEqual(retry.platformAlarmId, newPlatformAlarmId)
    XCTAssertEqual(fake.scheduleAttempts, scheduleAttemptsBeforeRetry)
    XCTAssertEqual(fake.nativeAlarmIds.count, 1)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeKeepsSchedulingAfterRepeatedTestAlarms() async {
    let fake = FakeAlarmKitNativeClient()
    clearMirror()
    defer { clearMirror() }
    let bridge = AlarmKitBridge(nativeClient: fake)
    func testAlarm(_ offset: TimeInterval) -> ScheduleRequest {
      let scheduledAt = Date(timeIntervalSince1970: 1_900_000_000 + offset)
      return ScheduleRequest(
        occurrenceId: "ci-smoke-test-alarm",
        reservationId: "ci-smoke-test-alarm",
        wakePlanId: "test",
        scheduledAt: scheduledAt,
        targetAt: scheduledAt,
        soundId: "default",
        vibrationEnabled: true
      )
    }

    // Replace, let it ring and be stopped, then press twice more.
    var statuses: [String] = []
    statuses.append(await bridge.scheduleAlarm(testAlarm(0)).status)
    statuses.append(await bridge.scheduleAlarm(testAlarm(10)).status)
    fake.nativeAlarmIds.removeAll()
    fake.scheduledRequests.removeAll()
    statuses.append(await bridge.scheduleAlarm(testAlarm(120)).status)
    statuses.append(await bridge.scheduleAlarm(testAlarm(130)).status)
    statuses.append(await bridge.scheduleAlarm(makeScheduleRequest("after-test")).status)

    XCTAssertEqual(statuses, Array(repeating: "success", count: 5))
    XCTAssertNil(UserDefaults.standard.data(forKey: replacementJournalKey))

    // Cancelling the test alarm again after it is gone still succeeds.
    fake.nativeAlarmIds.removeAll()
    fake.scheduledRequests.removeAll()
    _ = await inventoryValue(bridge)
    let retried = await bridge.cancelAlarm([
      "occurrenceId": "ci-smoke-test-alarm",
      "reservationId": "ci-smoke-test-alarm",
      "platformAlarmId": calarmPlatformAlarmId(for: "ci-smoke-test-alarm"),
    ])
    XCTAssertEqual(retried["status"] as? String, "success")
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeClearsStaleCommittedNewJournalAfterResolvedAlarmDisappears() async throws {
    let fake = FakeAlarmKitNativeClient()
    let original = makeScheduleRequest("reservation-stale-committed-new-journal")
    let replacement = makeScheduleRequest(
      original.reservationId,
      occurrenceId: "occurrence-stale-committed-new-journal",
      reservationGeneration: 1
    )
    clearMirror()
    defer { clearMirror() }

    let interruptedBridge = AlarmKitBridge(
      nativeClient: fake,
      replacementAfterRetireBeforeCommit: {
        throw FakeAlarmKitNativeClient.FakeError.scheduleFailed
      }
    )
    let originalResult = await interruptedBridge.scheduleAlarm(original)
    let replacementResult = await interruptedBridge.scheduleAlarm(replacement)
    XCTAssertEqual(originalResult.status, "success")
    XCTAssertEqual(replacementResult.status, "failure")
    let stagingJournal = try XCTUnwrap(
      UserDefaults.standard.data(forKey: replacementJournalKey)
    )
    var legacyJournal = try XCTUnwrap(
      JSONSerialization.jsonObject(with: stagingJournal) as? [String: Any]
    )
    legacyJournal["phase"] = "newVerified"
    let staleJournal = try JSONSerialization.data(
      withJSONObject: legacyJournal,
      options: [.sortedKeys]
    )

    // Production reconciliation commits the verified candidate. Reinstalling
    // the captured journal models process loss after that mirror save and
    // before the adjacent journal clear.
    UserDefaults.standard.set(staleJournal, forKey: replacementJournalKey)
    let recoveredBridge = AlarmKitBridge(nativeClient: fake)
    let recoveredInventory = await inventoryValue(recoveredBridge)
    let recoveredRows = (recoveredInventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(recoveredRows?.first?["occurrenceId"] as? String, replacement.occurrenceId)
    XCTAssertNil(UserDefaults.standard.data(forKey: replacementJournalKey))
    guard let recoveredPlatformAlarmId = recoveredRows?.first?["platformAlarmId"] as? String else {
      XCTFail("Expected the recovered candidate platform identity.")
      return
    }
    UserDefaults.standard.set(staleJournal, forKey: replacementJournalKey)

    fake.nativeAlarmIds.removeAll()
    fake.scheduledRequests.removeAll()
    let restartedBridge = AlarmKitBridge(nativeClient: fake)
    let cancelCallsBefore = fake.cancelCalls
    let cancelResult = await restartedBridge.cancelAlarm([
      "occurrenceId": replacement.occurrenceId,
      "reservationId": replacement.reservationId,
      "reservationGeneration": replacement.reservationGeneration,
      "platformAlarmId": recoveredPlatformAlarmId,
    ])
    XCTAssertEqual(cancelResult["status"] as? String, "success")
    XCTAssertEqual(fake.cancelCalls, cancelCallsBefore + 1)
    XCTAssertNil(UserDefaults.standard.data(forKey: replacementJournalKey))
    XCTAssertFalse(mirrorContains(recoveredPlatformAlarmId))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeClearsStaleRetainedOldJournalAfterResolvedAlarmDisappears() async {
    let fake = FakeAlarmKitNativeClient()
    fake.inventoryErrorOnCall = 3
    let original = makeScheduleRequest("reservation-stale-retained-old-journal")
    let replacement = makeScheduleRequest(
      original.reservationId,
      occurrenceId: "occurrence-stale-retained-old-journal",
      reservationGeneration: 1
    )
    let oldPlatformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    clearMirror()
    defer { clearMirror() }

    let interruptedBridge = AlarmKitBridge(
      nativeClient: fake,
      replacementBeforeCommit: {
        throw FakeAlarmKitNativeClient.FakeError.scheduleFailed
      }
    )
    let originalResult = await interruptedBridge.scheduleAlarm(original)
    let replacementResult = await interruptedBridge.scheduleAlarm(replacement)
    XCTAssertEqual(originalResult.status, "success")
    XCTAssertEqual(replacementResult.status, "failure")
    let staleJournal = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: replacementJournalKey)
    )

    // Production staging recovery retires the candidate and retains the old
    // alarm. Reinstalling the journal recreates the same save/clear crash gap.
    fake.inventoryErrorOnCall = nil
    let recoveredBridge = AlarmKitBridge(nativeClient: fake)
    let recoveredInventory = await inventoryValue(recoveredBridge)
    let recoveredRows = (recoveredInventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(recoveredRows?.first?["occurrenceId"] as? String, original.occurrenceId)
    XCTAssertEqual(recoveredRows?.first?["platformAlarmId"] as? String, oldPlatformAlarmId)
    XCTAssertNil(UserDefaults.standard.data(forKey: replacementJournalKey))
    UserDefaults.standard.set(staleJournal, forKey: replacementJournalKey)

    fake.nativeAlarmIds.removeAll()
    fake.scheduledRequests.removeAll()
    let restartedBridge = AlarmKitBridge(nativeClient: fake)
    let emptyInventory = await inventoryValue(restartedBridge)
    let emptyRows = (emptyInventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(emptyRows?.count, 0)
    XCTAssertNil(UserDefaults.standard.data(forKey: replacementJournalKey))
    XCTAssertFalse(mirrorContains(oldPlatformAlarmId))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeUnresolvedDuplicateFailsClosedUntilOwnedCleanupSucceeds() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failedCancelAttempts = [1, 2, 3, 4]
    let bridge = AlarmKitBridge(nativeClient: fake)
    let original = makeScheduleRequest("reservation-owned-duplicate")
    let replacement = makeScheduleRequest(
      original.reservationId,
      occurrenceId: "occurrence-owned-duplicate",
      reservationGeneration: 1
    )
    let oldPlatformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    clearMirror()
    defer { clearMirror() }

    let originalResult = await bridge.scheduleAlarm(original)
    XCTAssertEqual(originalResult.status, "success")
    let unresolved = await bridge.scheduleAlarm(replacement)
    XCTAssertEqual(unresolved.status, "failure")
    XCTAssertNil(unresolved.platformAlarmId)
    XCTAssertEqual(fake.nativeAlarmIds.count, 2)

    let blockedCancel = await bridge.cancelAlarm([
      "occurrenceId": original.occurrenceId,
      "reservationId": original.reservationId,
      "platformAlarmId": oldPlatformAlarmId,
    ])
    XCTAssertEqual(blockedCancel["status"] as? String, "failure")
    XCTAssertEqual(fake.nativeAlarmIds.count, 2)

    fake.failedCancelAttempts = []
    let recoveredInventory = await inventoryValue(bridge)
    let rows = (recoveredInventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, original.occurrenceId)
    XCTAssertEqual(fake.nativeAlarmIds.count, 1)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeLegacyMirrorReplacementFailsClosedWithoutCancel() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let original = makeScheduleRequest("reservation-legacy-replacement")
    let replacement = makeScheduleRequest(
      "reservation-legacy-replacement",
      occurrenceId: "occurrence-legacy-replacement",
      reservationGeneration: 1
    )
    let platformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    let legacyData = mirrorData([
      platformAlarmId: [
        "reservationId": original.reservationId,
        "occurrenceId": original.occurrenceId,
        "wakePlanId": original.wakePlanId,
        "platformAlarmId": platformAlarmId,
      ]
    ])
    clearMirror()
    UserDefaults.standard.set(legacyData, forKey: mirrorKey)
    fake.nativeAlarmIds.insert(platformAlarmId.uppercased())
    defer { clearMirror() }

    let result = await bridge.scheduleAlarm(replacement)
    XCTAssertEqual(result.status, "failure")
    XCTAssertEqual(result.failureReason, "nativeError")
    XCTAssertNil(result.platformAlarmId)
    XCTAssertEqual(fake.cancelCalls, 0)
    XCTAssertEqual(fake.scheduleAttempts, 0)
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), legacyData)
    XCTAssertTrue(fake.nativeAlarmIds.contains(platformAlarmId.uppercased()))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeConcurrentDifferentSchedulesPreserveBothMirrorRows() async {
    let fake = FakeAlarmKitNativeClient()
    fake.gatedScheduleAttempts = [1]
    let bridge = AlarmKitBridge(nativeClient: fake)
    let requestA = makeScheduleRequest("reservation-concurrent-a", occurrenceId: "occurrence-a")
    let requestB = makeScheduleRequest("reservation-concurrent-b", occurrenceId: "occurrence-b")
    clearMirror()
    defer { clearMirror() }

    let first = Task { @MainActor in await bridge.scheduleAlarm(requestA) }
    while !fake.gatedScheduleStartedAttempts.contains(1) { await Task.yield() }
    let second = Task { @MainActor in await bridge.scheduleAlarm(requestB) }
    await Task.yield()
    fake.allowGatedSchedules = true

    let firstResult = await first.value
    let secondResult = await second.value
    XCTAssertEqual(firstResult.status, "success")
    XCTAssertEqual(secondResult.status, "success")
    let idA = calarmPlatformAlarmId(for: requestA.reservationId)
    let idB = calarmPlatformAlarmId(for: requestB.reservationId)
    XCTAssertEqual(fake.nativeAlarmIds, Set([idA.uppercased(), idB.uppercased()]))
    XCTAssertTrue(mirrorContains(idA))
    XCTAssertTrue(mirrorContains(idB))
    let inventory = await inventoryValue(bridge)
    let rows = (inventory as? [String: Any?])?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 2)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeScheduleAndCancelDifferentIdentitiesPreserveOrdering() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let requestA = makeScheduleRequest("reservation-overlap-a", occurrenceId: "occurrence-a")
    let requestB = makeScheduleRequest("reservation-overlap-b", occurrenceId: "occurrence-b")
    clearMirror()
    defer { clearMirror() }
    let initialResult = await bridge.scheduleAlarm(requestB)
    XCTAssertEqual(initialResult.status, "success")

    fake.gatedScheduleAttempts = [2]
    let schedule = Task { @MainActor in await bridge.scheduleAlarm(requestA) }
    while !fake.gatedScheduleStartedAttempts.contains(2) { await Task.yield() }
    let cancel = Task { @MainActor in
      await bridge.cancelAlarm([
        "occurrenceId": requestB.occurrenceId,
        "reservationId": requestB.reservationId,
        "platformAlarmId": calarmPlatformAlarmId(for: requestB.reservationId).uppercased(),
      ])
    }
    await Task.yield()
    fake.allowGatedSchedules = true

    let cancelResult = await cancel.value
    let scheduleResult = await schedule.value
    XCTAssertEqual(scheduleResult.status, "success")
    XCTAssertEqual(cancelResult["status"] as? String, "success")
    let idA = calarmPlatformAlarmId(for: requestA.reservationId)
    let idB = calarmPlatformAlarmId(for: requestB.reservationId)
    XCTAssertEqual(fake.nativeAlarmIds, Set([idA.uppercased()]))
    XCTAssertTrue(mirrorContains(idA))
    XCTAssertFalse(mirrorContains(idB))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeStaleObserverEventRacingSchedulePreservesNewAndUnrelatedRows() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-observer-race")
    let unrelatedRequest = makeScheduleRequest(
      "reservation-observer-unrelated",
      occurrenceId: "occurrence-observer-unrelated"
    )
    clearMirror()
    defer { clearMirror() }
    let unrelatedResult = await bridge.scheduleAlarm(unrelatedRequest)
    XCTAssertEqual(unrelatedResult.status, "success")
    fake.gatedScheduleAttempts = [2]

    let schedule = Task { @MainActor in await bridge.scheduleAlarm(request) }
    while !fake.gatedScheduleStartedAttempts.contains(2) { await Task.yield() }
    let id = calarmPlatformAlarmId(for: request.reservationId)
    let unrelatedId = calarmPlatformAlarmId(for: unrelatedRequest.reservationId)
    let observer = Task { @MainActor in
      // This event was captured before the gated schedule mutated AlarmKit.
      await bridge.reconcileMirror(withNativeAlarmIds: [unrelatedId.uppercased()])
    }
    await Task.yield()
    fake.allowGatedSchedules = true

    let scheduleResult = await schedule.value
    XCTAssertEqual(scheduleResult.status, "success")
    await observer.value
    XCTAssertTrue(mirrorContains(id))
    XCTAssertTrue(mirrorContains(unrelatedId))
    XCTAssertEqual(fake.nativeAlarmIds, Set([id.uppercased(), unrelatedId.uppercased()]))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeStaleObservationStartRacingSchedulePreservesNewRow() async {
    let fake = FakeAlarmKitNativeClient()
    fake.gatedScheduleAttempts = [1]
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-start-race")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let schedule = Task { @MainActor in await bridge.scheduleAlarm(request) }
    while !fake.gatedScheduleStartedAttempts.contains(1) { await Task.yield() }
    let observationStart = Task { @MainActor in
      await bridge.reconcileMirrorOnObservationStart()
    }
    await Task.yield()
    fake.allowGatedSchedules = true

    let scheduleResult = await schedule.value
    XCTAssertEqual(scheduleResult.status, "success")
    await observationStart.value
    XCTAssertTrue(mirrorContains(id))
    XCTAssertEqual(fake.nativeAlarmIds, Set([id.uppercased()]))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeSharedMirrorCoordinatorSerializesCrossInstanceSchedules() async {
    let fakeA = FakeAlarmKitNativeClient()
    let fakeB = FakeAlarmKitNativeClient()
    fakeA.gatedScheduleAttempts = [1]
    let bridgeA = AlarmKitBridge(nativeClient: fakeA)
    let bridgeB = AlarmKitBridge(nativeClient: fakeB)
    let requestA = makeScheduleRequest("reservation-cross-instance-a", occurrenceId: "occurrence-cross-a")
    let requestB = makeScheduleRequest("reservation-cross-instance-b", occurrenceId: "occurrence-cross-b")
    clearMirror()
    defer { clearMirror() }

    let scheduleA = Task { @MainActor in await bridgeA.scheduleAlarm(requestA) }
    while !fakeA.gatedScheduleStartedAttempts.contains(1) { await Task.yield() }
    let scheduleB = Task { @MainActor in await bridgeB.scheduleAlarm(requestB) }
    await Task.yield()
    fakeA.allowGatedSchedules = true

    let scheduleAResult = await scheduleA.value
    let scheduleBResult = await scheduleB.value
    XCTAssertEqual(scheduleAResult.status, "success")
    XCTAssertEqual(scheduleBResult.status, "success")
    XCTAssertTrue(mirrorContains(calarmPlatformAlarmId(for: requestA.reservationId)))
    XCTAssertTrue(mirrorContains(calarmPlatformAlarmId(for: requestB.reservationId)))
    XCTAssertEqual(fakeA.maxActiveSchedules, 1)
    XCTAssertEqual(fakeB.maxActiveSchedules, 1)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeSharedMirrorCoordinatorSerializesCrossInstanceScheduleCancel() async {
    let fakeA = FakeAlarmKitNativeClient()
    let fakeB = FakeAlarmKitNativeClient()
    let bridgeA = AlarmKitBridge(nativeClient: fakeA)
    let bridgeB = AlarmKitBridge(nativeClient: fakeB)
    let requestA = makeScheduleRequest("reservation-cross-cancel-a", occurrenceId: "occurrence-cross-cancel-a")
    let requestB = makeScheduleRequest("reservation-cross-cancel-b", occurrenceId: "occurrence-cross-cancel-b")
    clearMirror()
    defer { clearMirror() }
    let initialResult = await bridgeB.scheduleAlarm(requestB)
    XCTAssertEqual(initialResult.status, "success")

    fakeA.gatedScheduleAttempts = [1]
    let schedule = Task { @MainActor in await bridgeA.scheduleAlarm(requestA) }
    while !fakeA.gatedScheduleStartedAttempts.contains(1) { await Task.yield() }
    let cancel = Task { @MainActor in
      await bridgeB.cancelAlarm([
        "occurrenceId": requestB.occurrenceId,
        "reservationId": requestB.reservationId,
        "platformAlarmId": calarmPlatformAlarmId(for: requestB.reservationId).uppercased(),
      ])
    }
    await Task.yield()
    fakeA.allowGatedSchedules = true

    let scheduleResult = await schedule.value
    let cancelResult = await cancel.value
    XCTAssertEqual(scheduleResult.status, "success")
    XCTAssertEqual(cancelResult["status"] as? String, "success")
    XCTAssertTrue(mirrorContains(calarmPlatformAlarmId(for: requestA.reservationId)))
    XCTAssertFalse(mirrorContains(calarmPlatformAlarmId(for: requestB.reservationId)))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeSharedMirrorCoordinatorSerializesCrossInstanceObserverSchedule() async {
    let fakeA = FakeAlarmKitNativeClient()
    let fakeB = FakeAlarmKitNativeClient()
    fakeA.gatedScheduleAttempts = [1]
    let bridgeA = AlarmKitBridge(nativeClient: fakeA)
    let bridgeB = AlarmKitBridge(nativeClient: fakeB)
    let request = makeScheduleRequest("reservation-cross-observer", occurrenceId: "occurrence-cross-observer")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    fakeB.inventoryIdsOverride = [id.uppercased()]
    clearMirror()
    defer { clearMirror() }

    let schedule = Task { @MainActor in await bridgeA.scheduleAlarm(request) }
    while !fakeA.gatedScheduleStartedAttempts.contains(1) { await Task.yield() }
    let observer = Task { @MainActor in
      await bridgeB.reconcileMirror(withNativeAlarmIds: [id.uppercased()])
    }
    await Task.yield()
    fakeA.allowGatedSchedules = true

    let scheduleResult = await schedule.value
    XCTAssertEqual(scheduleResult.status, "success")
    await observer.value
    XCTAssertTrue(mirrorContains(id))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeSharedMirrorCoordinatorSerializesCrossInstanceInventorySchedule() async {
    let fakeA = FakeAlarmKitNativeClient()
    let fakeB = FakeAlarmKitNativeClient()
    fakeA.gatedScheduleAttempts = [1]
    let bridgeA = AlarmKitBridge(nativeClient: fakeA)
    let bridgeB = AlarmKitBridge(nativeClient: fakeB)
    let request = makeScheduleRequest("reservation-cross-inventory", occurrenceId: "occurrence-cross-inventory")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    fakeB.inventoryIdsOverride = [id.uppercased()]
    clearMirror()
    defer { clearMirror() }

    let schedule = Task { @MainActor in await bridgeA.scheduleAlarm(request) }
    while !fakeA.gatedScheduleStartedAttempts.contains(1) { await Task.yield() }
    let inventory = Task { @MainActor in await inventoryValue(bridgeB) }
    await Task.yield()
    fakeA.allowGatedSchedules = true

    let scheduleResult = await schedule.value
    XCTAssertEqual(scheduleResult.status, "success")
    let inventoryValueResult = await inventory.value
    XCTAssertEqual(
      ((inventoryValueResult as? [String: Any?])?["reservations"] as? [[String: Any?]])?.count,
      1
    )
    XCTAssertTrue(mirrorContains(id))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeObserverPruneMakesSubsequentTupleCancelFailClosed() async {
    let fakeA = FakeAlarmKitNativeClient()
    let fakeB = FakeAlarmKitNativeClient()
    let bridgeA = AlarmKitBridge(nativeClient: fakeA)
    let bridgeB = AlarmKitBridge(nativeClient: fakeB)
    let request = makeScheduleRequest("reservation-cross-observer-cancel", occurrenceId: "occurrence-cross-observer-cancel")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }
    let initialResult = await bridgeB.scheduleAlarm(request)
    XCTAssertEqual(initialResult.status, "success")

    await bridgeA.reconcileMirror(withNativeAlarmIds: [])
    let cancelResult = await bridgeB.cancelAlarm([
      "occurrenceId": request.occurrenceId,
      "reservationId": request.reservationId,
      "platformAlarmId": id.uppercased(),
    ])
    XCTAssertEqual(cancelResult["status"] as? String, "failure")
    XCTAssertEqual(cancelResult["failureReason"] as? String, "invalidRequest")
    XCTAssertTrue(fakeB.nativeAlarmIds.contains(id.uppercased()))
    XCTAssertFalse(mirrorContains(id))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeSharedMirrorCoordinatorPreservesUnrelatedSuccessAfterCrossInstanceCleanup() async {
    let fakeA = FakeAlarmKitNativeClient()
    let fakeB = FakeAlarmKitNativeClient()
    fakeA.gatedScheduleAttempts = [1]
    fakeA.failFirstSchedule = true
    fakeA.inventoryIdsByCall = [1: [], 2: []]
    let bridgeA = AlarmKitBridge(nativeClient: fakeA)
    let bridgeB = AlarmKitBridge(nativeClient: fakeB)
    let failedRequest = makeScheduleRequest("reservation-cross-failure", occurrenceId: "occurrence-cross-failure")
    let successRequest = makeScheduleRequest("reservation-cross-success", occurrenceId: "occurrence-cross-success")
    clearMirror()
    defer { clearMirror() }

    let failed = Task { @MainActor in await bridgeA.scheduleAlarm(failedRequest) }
    while !fakeA.gatedScheduleStartedAttempts.contains(1) { await Task.yield() }
    let succeeded = Task { @MainActor in await bridgeB.scheduleAlarm(successRequest) }
    await Task.yield()
    fakeA.allowGatedSchedules = true

    let failedResult = await failed.value
    let succeededResult = await succeeded.value
    XCTAssertEqual(failedResult.failureReason, "nativeError")
    XCTAssertEqual(succeededResult.status, "success")
    XCTAssertFalse(mirrorContains(calarmPlatformAlarmId(for: failedRequest.reservationId)))
    XCTAssertTrue(mirrorContains(calarmPlatformAlarmId(for: successRequest.reservationId)))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeUncertainNewScheduleFailureKeepsCommittedBytesAndAllowsRetry() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failFirstSchedule = true
    fake.inventoryErrorOnCall = 2
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-uncertain-new")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    let unrelatedId = calarmPlatformAlarmId(for: "reservation-uncertain-unrelated")
    let originalData = mirrorData([
      unrelatedId: [
        "reservationId": "reservation-uncertain-unrelated",
        "occurrenceId": "occurrence-uncertain-unrelated",
        "wakePlanId": "wake-plan-uncertain-unrelated",
        "platformAlarmId": unrelatedId,
      ]
    ])
    clearMirror()
    UserDefaults.standard.set(originalData, forKey: mirrorKey)
    defer { clearMirror() }

    let failed = await bridge.scheduleAlarm(request)
    XCTAssertEqual(failed.failureReason, "nativeError")
    XCTAssertNil(failed.platformAlarmId)
    XCTAssertEqual(committedMirrorObject()?.count, 1)
    XCTAssertEqual(mirrorEnvelopeVersion(), 1)
    XCTAssertNotNil(committedMirrorObject()?[unrelatedId])
    XCTAssertTrue(pendingMirrorContains(id))

    fake.inventoryErrorOnCall = nil
    let retried = await bridge.scheduleAlarm(
      makeScheduleRequest(
        "reservation-uncertain-new",
        occurrenceId: "occurrence-retry",
        reservationGeneration: 1
      )
    )
    XCTAssertEqual(retried.status, "success")
    XCTAssertEqual(retried.platformAlarmId, id)
    XCTAssertTrue(mirrorContains(id))
    XCTAssertTrue(mirrorContains(unrelatedId))
    XCTAssertFalse(pendingMirrorContains(id))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRecoversInterruptedPendingRemovalWhenNativeAlarmIsLive() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failFirstSchedule = true
    fake.inventoryErrorOnCall = 2
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-interrupted-pending")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let failed = await bridge.scheduleAlarm(request)
    XCTAssertEqual(failed.failureReason, "nativeError")
    XCTAssertTrue(pendingMirrorContains(id))
    let envelopeBeforeCrash = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: envelopeKey)
    )
    let transactionBeforeCrash = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: transactionKey)
    )

    // Emulate the crash window after the new committed projection/pending
    // removal but before envelope publication: old envelope and marker remain.
    fake.nativeAlarmIds.insert(id.uppercased())
    UserDefaults.standard.removeObject(forKey: pendingMirrorKey)
    let restarted = AlarmKitBridge(nativeClient: fake)
    let mirrorBeforeObserver = UserDefaults.standard.data(forKey: mirrorKey)
    let envelopeBeforeObserver = UserDefaults.standard.data(forKey: envelopeKey)
    await restarted.reconcileMirror(withNativeAlarmIds: [id.uppercased()])
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), mirrorBeforeObserver)
    XCTAssertEqual(UserDefaults.standard.data(forKey: envelopeKey), envelopeBeforeObserver)
    let value = await inventoryValue(restarted)
    let rows = (value as? [String: Any?])?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["platformAlarmId"] as? String, id)
    XCTAssertTrue(mirrorContains(id))
    XCTAssertFalse(pendingMirrorContains(id))
    XCTAssertNil(UserDefaults.standard.data(forKey: pendingMirrorKey))
    XCTAssertNotEqual(UserDefaults.standard.data(forKey: envelopeKey), envelopeBeforeCrash)
    XCTAssertNotEqual(UserDefaults.standard.data(forKey: transactionKey), transactionBeforeCrash)

    let cancelled = await restarted.cancelAlarm([
      "occurrenceId": request.occurrenceId,
      "reservationId": request.reservationId,
      "platformAlarmId": id.uppercased(),
    ])
    XCTAssertEqual(cancelled["status"] as? String, "success")
    let afterCancel = await inventoryValue(restarted)
    let afterCancelRows = (afterCancel as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(afterCancelRows?.count, 0)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeKeepsAmbiguousMixedStateCorruptWithoutMutation() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-ambiguous-recovery")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let committedData = mirrorData([
      id: [
        "reservationId": request.reservationId,
        "occurrenceId": request.occurrenceId,
        "wakePlanId": request.wakePlanId,
        "platformAlarmId": id,
      ],
    ])
    UserDefaults.standard.set(committedData, forKey: mirrorKey)
    UserDefaults.standard.set(Data("not-a-mirror".utf8), forKey: pendingMirrorKey)
    fake.nativeAlarmIds.insert(id.uppercased())
    let committedBefore = UserDefaults.standard.data(forKey: mirrorKey)
    let pendingBefore = UserDefaults.standard.data(forKey: pendingMirrorKey)

    let value = await inventoryValue(bridge)
    XCTAssertEqual((value as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), committedBefore)
    XCTAssertEqual(UserDefaults.standard.data(forKey: pendingMirrorKey), pendingBefore)
    XCTAssertEqual(fake.inventoryCalls, 1)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRecoversMalformedMarkerFromNativeIdentityEvidence() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-malformed-marker")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    UserDefaults.standard.set(
      mirrorData([
        id: [
          "reservationId": request.reservationId,
          "occurrenceId": request.occurrenceId,
          "wakePlanId": request.wakePlanId,
          "platformAlarmId": id,
        ],
      ]),
      forKey: mirrorKey
    )
    UserDefaults.standard.set(
      Data("unsupported-marker".utf8),
      forKey: transactionKey
    )
    fake.nativeAlarmIds.insert(id.uppercased())

    let value = await inventoryValue(bridge)
    let rows = (value as? [String: Any?])?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["platformAlarmId"] as? String, id)
    XCTAssertNotEqual(
      UserDefaults.standard.data(forKey: transactionKey),
      Data("unsupported-marker".utf8)
    )
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRecoversInterruptedStateAndPrunesAbsentPendingIdentity() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failFirstSchedule = true
    fake.inventoryErrorOnCall = 2
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-interrupted-absent")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let failedResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(failedResult.failureReason, "nativeError")
    XCTAssertTrue(pendingMirrorContains(id))
    UserDefaults.standard.removeObject(forKey: pendingMirrorKey)

    let value = await inventoryValue(bridge)
    let rows = (value as? [String: Any?])?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 0)
    XCTAssertFalse(mirrorContains(id))
    XCTAssertFalse(pendingMirrorContains(id))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeMalformedRecoveryAlternativesRemainCorruptAndMutationFree() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-quarantine-alternatives")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let scheduleResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(scheduleResult.status, "success")
    let committedBefore = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: mirrorKey)
    )
    let malformedEnvelope = Data("malformed current envelope".utf8)
    let malformedPending = Data("malformed pending alternative".utf8)
    UserDefaults.standard.set(malformedEnvelope, forKey: envelopeKey)
    UserDefaults.standard.set(malformedPending, forKey: pendingMirrorKey)
    let value = await inventoryValue(bridge)
    XCTAssertEqual((value as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), committedBefore)
    XCTAssertEqual(UserDefaults.standard.data(forKey: envelopeKey), malformedEnvelope)
    XCTAssertEqual(UserDefaults.standard.data(forKey: pendingMirrorKey), malformedPending)
    XCTAssertEqual(fake.cancelCalls, 0)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeMalformedLegacyCommittedAndPendingRemainCorrupt() async {
    let request = makeScheduleRequest("reservation-malformed-legacy")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    let record: [String: String] = [
      "reservationId": request.reservationId,
      "occurrenceId": request.occurrenceId,
      "wakePlanId": request.wakePlanId,
      "platformAlarmId": id,
    ]
    defer { clearMirror() }

    clearMirror()
    let malformedLegacy = Data("malformed legacy committed".utf8)
    UserDefaults.standard.set(malformedLegacy, forKey: mirrorKey)
    let legacyBridge = AlarmKitBridge(nativeClient: FakeAlarmKitNativeClient())
    let legacyResult = await inventoryValue(legacyBridge)
    XCTAssertEqual((legacyResult as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), malformedLegacy)

    clearMirror()
    let pendingProjection = mirrorData([id: record])
    let malformedPending = Data("malformed pending projection".utf8)
    UserDefaults.standard.set(pendingProjection, forKey: mirrorKey)
    UserDefaults.standard.set(malformedPending, forKey: pendingMirrorKey)
    let pendingBridge = AlarmKitBridge(nativeClient: FakeAlarmKitNativeClient())
    let pendingResult = await inventoryValue(pendingBridge)
    XCTAssertEqual((pendingResult as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), pendingProjection)
    XCTAssertEqual(UserDefaults.standard.data(forKey: pendingMirrorKey), malformedPending)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeMalformedCurrentAndPriorEnvelopesRemainCorrupt() async {
    let request = makeScheduleRequest("reservation-malformed-envelope")
    defer { clearMirror() }

    clearMirror()
    let currentFake = FakeAlarmKitNativeClient()
    let currentBridge = AlarmKitBridge(nativeClient: currentFake)
    let currentResult = await currentBridge.scheduleAlarm(request)
    XCTAssertEqual(currentResult.status, "success")
    let committedBefore = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: mirrorKey)
    )
    let validEnvelope = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: envelopeKey)
    )
    var currentEnvelopeObject = try! XCTUnwrap(
      JSONSerialization.jsonObject(with: validEnvelope) as? [String: Any]
    )
    currentEnvelopeObject["generation"] = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    let malformedCurrent = try! JSONSerialization.data(
      withJSONObject: currentEnvelopeObject,
      options: [.sortedKeys]
    )
    UserDefaults.standard.set(malformedCurrent, forKey: envelopeKey)
    let currentInventoryResult = await inventoryValue(currentBridge)
    XCTAssertEqual((currentInventoryResult as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), committedBefore)
    XCTAssertEqual(UserDefaults.standard.data(forKey: envelopeKey), malformedCurrent)

    clearMirror()
    let priorFake = FakeAlarmKitNativeClient()
    let priorWriter = AlarmKitBridge(nativeClient: priorFake)
    let priorResult = await priorWriter.scheduleAlarm(request)
    XCTAssertEqual(priorResult.status, "success")
    let validCurrentEnvelope = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: envelopeKey)
    )
    let malformedPrior = Data(
      "{\"version\":2,\"committed\":{},\"pending\":{}}".utf8
    )
    UserDefaults.standard.set(validCurrentEnvelope, forKey: envelopeKey)
    UserDefaults.standard.set(malformedPrior, forKey: mirrorKey)
    let priorBridge = AlarmKitBridge(nativeClient: priorFake)
    let priorInventoryResult = await inventoryValue(priorBridge)
    XCTAssertEqual((priorInventoryResult as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), malformedPrior)
    XCTAssertEqual(UserDefaults.standard.data(forKey: envelopeKey), validCurrentEnvelope)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsMalformedCurrentEnvelopeWithoutMutation() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-lowercase-generation")
    clearMirror()
    defer { clearMirror() }

    let scheduleResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(scheduleResult.status, "success")
    let envelope = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: envelopeKey)
    )
    var object = try! XCTUnwrap(
      JSONSerialization.jsonObject(with: envelope) as? [String: Any]
    )
    object["generation"] = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
    let malformedCurrent = try! JSONSerialization.data(
      withJSONObject: object,
      options: [.sortedKeys]
    )
    UserDefaults.standard.set(malformedCurrent, forKey: envelopeKey)

    let value = await inventoryValue(bridge)
    XCTAssertEqual((value as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: envelopeKey), malformedCurrent)

    var unsupported = try! XCTUnwrap(
      JSONSerialization.jsonObject(
        with: try! XCTUnwrap(UserDefaults.standard.data(forKey: envelopeKey))
      ) as? [String: Any]
    )
    unsupported["version"] = 99
    let unsupportedData = try! JSONSerialization.data(
      withJSONObject: unsupported,
      options: [.sortedKeys]
    )
    UserDefaults.standard.set(unsupportedData, forKey: envelopeKey)
    let unsupportedValue = await inventoryValue(bridge)
    XCTAssertEqual((unsupportedValue as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: envelopeKey), unsupportedData)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsConflictingValidRecoveryCandidatesWithoutMutation() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-conflicting-recovery")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let scheduleResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(scheduleResult.status, "success")
    let envelopeBefore = UserDefaults.standard.data(forKey: envelopeKey)
    let conflictingCommitted = mirrorData([
      id: [
        "reservationId": request.reservationId,
        "occurrenceId": "conflicting-occurrence",
        "wakePlanId": request.wakePlanId,
        "platformAlarmId": id,
      ],
    ])
    UserDefaults.standard.set(conflictingCommitted, forKey: mirrorKey)
    let value = await inventoryValue(bridge)
    XCTAssertEqual((value as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), conflictingCommitted)
    XCTAssertEqual(UserDefaults.standard.data(forKey: envelopeKey), envelopeBefore)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeUncertainCleanupKeepsPendingUntilNativePresenceIsKnown() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failFirstSchedule = true
    fake.inventoryIdsByCall = [1: [], 2: [calarmPlatformAlarmId(for: "reservation-uncertain-live").uppercased()]]
    fake.insertBeforeFailFirstSchedule = true
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-uncertain-live")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let failed = await bridge.scheduleAlarm(request)
    XCTAssertEqual(failed.failureReason, "nativeError")
    XCTAssertEqual(failed.platformAlarmId, id)
    XCTAssertTrue(pendingMirrorContains(id))
    XCTAssertFalse(mirrorContains(id))

    let inventory = await inventoryValue(bridge)
    let rows = (inventory as? [String: Any?])?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.first?["platformAlarmId"] as? String, id)
    XCTAssertTrue(mirrorContains(id))
    XCTAssertFalse(pendingMirrorContains(id))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeChangedRetryPromotesUncertainPendingBeforeReplacementJournal() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failFirstSchedule = true
    fake.insertBeforeFailFirstSchedule = true
    let original = makeScheduleRequest("reservation-pending-replacement")
    let replacement = makeScheduleRequest(
      "reservation-pending-replacement",
      occurrenceId: "occurrence-pending-replacement",
      reservationGeneration: 1
    )
    let oldPlatformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    let interruptedBridge = AlarmKitBridge(
      nativeClient: fake,
      replacementAfterRetireBeforeCommit: {
        throw FakeAlarmKitNativeClient.FakeError.scheduleFailed
      }
    )
    clearMirror()
    defer { clearMirror() }

    let initial = await interruptedBridge.scheduleAlarm(original)
    XCTAssertEqual(initial.status, "failure")
    XCTAssertEqual(initial.platformAlarmId, oldPlatformAlarmId)
    XCTAssertTrue(pendingMirrorContains(oldPlatformAlarmId))
    XCTAssertFalse(mirrorContains(oldPlatformAlarmId))

    // Retry a changed tuple directly, without an intervening inventory read.
    // The reply is lost only after authoritative inventory proves that the
    // old UUID retired and the candidate is the sole native alarm.
    let interruptedReplacement = await interruptedBridge.scheduleAlarm(replacement)
    XCTAssertEqual(interruptedReplacement.status, "failure")
    XCTAssertNil(interruptedReplacement.platformAlarmId)
    XCTAssertEqual(fake.scheduleAttempts, 2)
    XCTAssertEqual(fake.nativeAlarmIds.count, 1)
    XCTAssertTrue(mirrorContains(oldPlatformAlarmId))
    XCTAssertFalse(pendingMirrorContains(oldPlatformAlarmId))
    XCTAssertNotNil(UserDefaults.standard.data(forKey: replacementJournalKey))

    let restartedBridge = AlarmKitBridge(nativeClient: fake)
    let inventory = await inventoryValue(restartedBridge)
    let rows = (inventory as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["reservationId"] as? String, replacement.reservationId)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, replacement.occurrenceId)
    let activePlatformAlarmId = rows?.first?["platformAlarmId"] as? String
    XCTAssertNotNil(activePlatformAlarmId)
    XCTAssertNotEqual(activePlatformAlarmId, oldPlatformAlarmId)
    XCTAssertEqual(fake.nativeAlarmIds.count, 1)
    XCTAssertFalse(fake.nativeAlarmIds.contains(oldPlatformAlarmId.uppercased()))
    XCTAssertNil(UserDefaults.standard.data(forKey: replacementJournalKey))

    let retry = await restartedBridge.scheduleAlarm(replacement)
    XCTAssertEqual(retry.status, "success")
    XCTAssertEqual(retry.platformAlarmId, activePlatformAlarmId)
    XCTAssertEqual(fake.scheduleAttempts, 2)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeMalformedOrDuplicateCleanupKeepsCommittedBytesAndPendingRecovery() async {
    let request = makeScheduleRequest("reservation-invalid-cleanup")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    let unrelatedId = calarmPlatformAlarmId(for: "reservation-invalid-cleanup-unrelated")
    let originalData = mirrorData([
      unrelatedId: [
        "reservationId": "reservation-invalid-cleanup-unrelated",
        "occurrenceId": "occurrence-invalid-cleanup-unrelated",
        "wakePlanId": "wake-plan-invalid-cleanup-unrelated",
        "platformAlarmId": unrelatedId,
      ]
    ])
    let cleanupSnapshots = [
      ["not-a-uuid"],
      [id, id.uppercased()],
      [calarmPlatformAlarmId(for: "unrelated"), calarmPlatformAlarmId(for: "unrelated")],
    ]

    for cleanupSnapshot in cleanupSnapshots {
      let fake = FakeAlarmKitNativeClient()
      fake.failFirstSchedule = true
      fake.inventoryIdsByCall = [1: [], 2: cleanupSnapshot]
      let bridge = AlarmKitBridge(nativeClient: fake)
      clearMirror()
      UserDefaults.standard.set(originalData, forKey: mirrorKey)
      let failed = await bridge.scheduleAlarm(request)
      XCTAssertEqual(failed.failureReason, "nativeError")
      XCTAssertEqual(committedMirrorObject()?.count, 1)
      XCTAssertEqual(mirrorEnvelopeVersion(), 1)
      XCTAssertTrue(pendingMirrorContains(id))

      fake.inventoryIdsByCall.removeValue(forKey: 2)
      let recovered = await inventoryValue(bridge)
      let rows = (recovered as? [String: Any?])?["reservations"] as? [[String: Any?]]
      XCTAssertEqual(rows?.count, 0)
      XCTAssertFalse(pendingMirrorContains(id))
      clearMirror()
    }
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeCancelWaitsForOverlappingScheduleAndRetryIsRecoverable() async {
    let fake = FakeAlarmKitNativeClient()
    fake.gateFirstSchedule = true
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest()
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let schedule = Task { @MainActor in await bridge.scheduleAlarm(request) }
    while !fake.firstScheduleStarted { await Task.yield() }
    let cancel = Task { @MainActor in
      await bridge.cancelAlarm([
        "occurrenceId": request.occurrenceId,
        "reservationId": request.reservationId,
        "platformAlarmId": platformAlarmId.uppercased(),
      ])
    }
    await Task.yield()
    fake.allowFirstScheduleToFinish = true

    let scheduleResult = await schedule.value
    let cancelResult = await cancel.value
    XCTAssertEqual(scheduleResult.status, "success")
    XCTAssertEqual(cancelResult["status"] as? String, "success")
    XCTAssertEqual(fake.cancelCalls, 1)
    XCTAssertTrue(fake.nativeAlarmIds.isEmpty)
    XCTAssertFalse(mirrorContains(platformAlarmId))

    let retryResult = await bridge.scheduleAlarm(
      makeScheduleRequest(
        request.reservationId,
        occurrenceId: request.occurrenceId,
        reservationGeneration: 1
      )
    )
    XCTAssertEqual(retryResult.status, "success")
    XCTAssertEqual(fake.nativeAlarmIds, Set([platformAlarmId.uppercased()]))
    XCTAssertTrue(mirrorContains(platformAlarmId))
    let inventory = await inventoryValue(bridge)
    let response = inventory as? [String: Any?]
    let rows = response?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.first?["platformAlarmId"] as? String, platformAlarmId)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeCancelRequiresReservationBeforeNativeMutation() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest()
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let scheduleResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(scheduleResult.status, "success")
    let result = await bridge.cancelAlarm([
      "occurrenceId": request.occurrenceId,
      "platformAlarmId": platformAlarmId.uppercased(),
    ])
    XCTAssertEqual(result["status"] as? String, "failure")
    XCTAssertEqual(result["failureReason"] as? String, "invalidRequest")
    XCTAssertEqual(result["reservationId"] as? String, "")
    XCTAssertEqual(result["platformAlarmId"] as? String, platformAlarmId.uppercased())
    XCTAssertEqual(fake.cancelCalls, 0)
    XCTAssertEqual(fake.nativeAlarmIds, Set([platformAlarmId.uppercased()]))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsMismatchedCancelBeforeReplacementJournalReconciliation() async throws {
    let fake = FakeAlarmKitNativeClient()
    let original = makeScheduleRequest("reservation-cancel-pre-journal-guard")
    let replacement = makeScheduleRequest(
      original.reservationId,
      occurrenceId: "occurrence-cancel-pre-journal-candidate",
      reservationGeneration: 1
    )
    let oldPlatformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    let bridge = AlarmKitBridge(
      nativeClient: fake,
      replacementBeforeCommit: {
        throw FakeAlarmKitNativeClient.FakeError.scheduleFailed
      }
    )
    await prepareMirrorTest(bridge, fake: fake)
    fake.inventoryErrorOnCall = 3
    defer { clearMirrorSynchronously() }

    let originalResult = await bridge.scheduleAlarm(original)
    let replacementResult = await bridge.scheduleAlarm(replacement)
    XCTAssertEqual(originalResult.status, "success")
    XCTAssertEqual(replacementResult.status, "failure")
    XCTAssertEqual(fake.cancelCalls, 0)
    XCTAssertEqual(fake.nativeAlarmIds.count, 2)
    XCTAssertTrue(fake.nativeAlarmIds.contains(oldPlatformAlarmId.uppercased()))
    XCTAssertTrue(mirrorContains(oldPlatformAlarmId))

    let journalBefore = try XCTUnwrap(
      UserDefaults.standard.data(forKey: replacementJournalKey)
    )
    let stateKeys = [mirrorKey, pendingMirrorKey, envelopeKey, transactionKey]
    let stateBefore = stateKeys.map { UserDefaults.standard.data(forKey: $0) }
    let nativeAlarmIdsBefore = fake.nativeAlarmIds
    let inventoryCallsBefore = fake.inventoryCalls
    fake.inventoryErrorOnCall = nil

    let result = await bridge.cancelAlarm([
      "occurrenceId": "wrong-occurrence-owner",
      "reservationId": original.reservationId,
      "platformAlarmId": oldPlatformAlarmId.uppercased(),
    ])

    XCTAssertEqual(result["status"] as? String, "failure")
    XCTAssertEqual(result["failureReason"] as? String, "invalidRequest")
    XCTAssertEqual(fake.cancelCalls, 0)
    XCTAssertEqual(fake.inventoryCalls, inventoryCallsBefore)
    XCTAssertEqual(fake.nativeAlarmIds, nativeAlarmIdsBefore)
    XCTAssertEqual(
      UserDefaults.standard.data(forKey: replacementJournalKey),
      journalBefore
    )
    XCTAssertEqual(
      stateKeys.map { UserDefaults.standard.data(forKey: $0) },
      stateBefore
    )
    XCTAssertTrue(mirrorContains(oldPlatformAlarmId))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRevalidatesOwnershipAfterJournalCommitsCandidate() async throws {
    let fake = FakeAlarmKitNativeClient()
    let original = makeScheduleRequest("reservation-cancel-post-journal-guard")
    let replacement = makeScheduleRequest(
      original.reservationId,
      occurrenceId: "occurrence-cancel-post-journal-candidate",
      reservationGeneration: 1
    )
    let oldPlatformAlarmId = calarmPlatformAlarmId(for: original.reservationId)
    let bridge = AlarmKitBridge(
      nativeClient: fake,
      replacementAfterRetireBeforeCommit: {
        throw FakeAlarmKitNativeClient.FakeError.scheduleFailed
      }
    )
    await prepareMirrorTest(bridge, fake: fake)
    defer { clearMirrorSynchronously() }

    let originalResult = await bridge.scheduleAlarm(original)
    let replacementResult = await bridge.scheduleAlarm(replacement)
    XCTAssertEqual(originalResult.status, "success")
    XCTAssertEqual(replacementResult.status, "failure")
    XCTAssertEqual(fake.cancelCalls, 1)
    XCTAssertFalse(fake.nativeAlarmIds.contains(oldPlatformAlarmId.uppercased()))
    XCTAssertEqual(fake.nativeAlarmIds.count, 1)
    XCTAssertTrue(mirrorContains(oldPlatformAlarmId))
    XCTAssertNotNil(UserDefaults.standard.data(forKey: replacementJournalKey))
    let candidatePlatformAlarmId = try XCTUnwrap(
      fake.nativeAlarmIds.map { $0.lowercased() }.first
    )
    XCTAssertNotEqual(candidatePlatformAlarmId, oldPlatformAlarmId)

    let cancelCallsBefore = fake.cancelCalls
    let result = await bridge.cancelAlarm([
      "occurrenceId": original.occurrenceId,
      "reservationId": original.reservationId,
      "platformAlarmId": oldPlatformAlarmId.uppercased(),
    ])

    XCTAssertEqual(result["status"] as? String, "failure")
    XCTAssertEqual(result["failureReason"] as? String, "invalidRequest")
    XCTAssertEqual(fake.cancelCalls, cancelCallsBefore)
    XCTAssertEqual(fake.nativeAlarmIds, Set([candidatePlatformAlarmId.uppercased()]))
    XCTAssertFalse(fake.nativeAlarmIds.contains(oldPlatformAlarmId.uppercased()))
    XCTAssertTrue(mirrorContains(candidatePlatformAlarmId))
    XCTAssertFalse(mirrorContains(oldPlatformAlarmId))
    XCTAssertEqual(
      fake.scheduledRequests[candidatePlatformAlarmId]?.occurrenceId,
      replacement.occurrenceId
    )
    XCTAssertNil(UserDefaults.standard.data(forKey: replacementJournalKey))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeScheduleReservationPresenceSemanticsAndStableCollision() async {
    let invalidValues: [Any] = [NSNull(), "", " \n\t ", 42]
    for invalidValue in invalidValues {
      let fake = FakeAlarmKitNativeClient()
      let bridge = AlarmKitBridge(nativeClient: fake)
      clearMirror()
      var payload = makeSchedulePayload()
      payload["reservationId"] = invalidValue

      let result = await bridge.scheduleOccurrence(payload)
      XCTAssertEqual(result["status"] as? String, "failure")
      XCTAssertEqual(result["failureReason"] as? String, "invalidRequest")
      XCTAssertEqual(fake.scheduleAttempts, 0)
      XCTAssertNil(UserDefaults.standard.data(forKey: mirrorKey))
    }

    let absentFake = FakeAlarmKitNativeClient()
    let absentBridge = AlarmKitBridge(nativeClient: absentFake)
    clearMirror()
    let absentResult = await absentBridge.scheduleOccurrence(makeSchedulePayload())
    let occurrenceId = "occurrence-1"
    XCTAssertEqual(absentResult["status"] as? String, "success")
    XCTAssertEqual(absentResult["reservationId"] as? String, occurrenceId)
    XCTAssertTrue(mirrorContains(calarmPlatformAlarmId(for: occurrenceId)))

    let stableFake = FakeAlarmKitNativeClient()
    let stableBridge = AlarmKitBridge(nativeClient: stableFake)
    clearMirror()
    var stablePayload = makeSchedulePayload(occurrenceId: "occurrence-stable")
    stablePayload["reservationId"] = "stable-reservation"
    let stableResult = await stableBridge.scheduleOccurrence(stablePayload)
    let stablePlatformAlarmId = calarmPlatformAlarmId(for: "stable-reservation")
    XCTAssertEqual(stableResult["status"] as? String, "success")
    XCTAssertEqual(stableResult["reservationId"] as? String, "stable-reservation")
    XCTAssertTrue(mirrorContains(stablePlatformAlarmId))
    XCTAssertFalse(mirrorContains(calarmPlatformAlarmId(for: "occurrence-stable")))

    var collisionPayload = makeSchedulePayload(occurrenceId: "occurrence-collision")
    collisionPayload["reservationId"] = "stable-reservation"
    collisionPayload["reservationGeneration"] = 1
    let collisionResult = await stableBridge.scheduleOccurrence(collisionPayload)
    XCTAssertEqual(collisionResult["status"] as? String, "success")
    XCTAssertEqual(stableFake.scheduleAttempts, 2)
    XCTAssertEqual(stableFake.cancelCalls, 1)
    XCTAssertGreaterThanOrEqual(stableFake.inventoryCalls, 2)
    let replacementPlatformAlarmId = collisionResult["platformAlarmId"] as? String
    XCTAssertNotNil(replacementPlatformAlarmId)
    XCTAssertNotEqual(replacementPlatformAlarmId, stablePlatformAlarmId)
    XCTAssertFalse(mirrorContains(stablePlatformAlarmId))
    XCTAssertTrue(mirrorContains(replacementPlatformAlarmId!))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsConflictingPendingOwnershipWithoutMutation() async {
    let request = makeScheduleRequest(
      "reservation-pending-owner",
      occurrenceId: "requested-occurrence"
    )
    let id = calarmPlatformAlarmId(for: request.reservationId)
    let conflictingRecord: [String: String] = [
      "reservationId": request.reservationId,
      "occurrenceId": "recovery-owned-occurrence",
      "wakePlanId": "recovery-owned-plan",
      "platformAlarmId": id,
    ]
    let fake = FakeAlarmKitNativeClient()
    fake.inventoryIdsOverride = []
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    let pendingData = mirrorData([id: conflictingRecord])
    UserDefaults.standard.set(pendingData, forKey: pendingMirrorKey)
    defer { clearMirror() }

    let result = await bridge.scheduleAlarm(request)
    XCTAssertEqual(result.failureReason, "invalidRequest")
    XCTAssertEqual(fake.scheduleAttempts, 0)
    XCTAssertEqual(fake.inventoryCalls, 0)
    XCTAssertNil(UserDefaults.standard.data(forKey: mirrorKey))
    XCTAssertEqual(UserDefaults.standard.data(forKey: pendingMirrorKey), pendingData)
    XCTAssertNil(UserDefaults.standard.data(forKey: envelopeKey))
    XCTAssertNil(UserDefaults.standard.data(forKey: transactionKey))

    // A same-tuple pending recovery row remains idempotently schedulable when
    // authoritative native inventory is empty.
    clearMirror()
    let sameTupleRecord: [String: String] = [
      "reservationId": request.reservationId,
      "occurrenceId": request.occurrenceId,
      "wakePlanId": request.wakePlanId,
      "platformAlarmId": id,
    ]
    UserDefaults.standard.set(
      mirrorData([id: sameTupleRecord]),
      forKey: pendingMirrorKey
    )
    let retry = await bridge.scheduleAlarm(request)
    XCTAssertEqual(retry.status, "success")
    XCTAssertEqual(fake.scheduleAttempts, 1)
    XCTAssertTrue(mirrorContains(id))

    // A legacy pending row without a complete configuration cannot prove
    // which same-UUID native configuration is live, so fail closed instead
    // of promoting it from UUID presence alone.
    clearMirror()
    UserDefaults.standard.set(
      mirrorData([id: sameTupleRecord]),
      forKey: pendingMirrorKey
    )
    fake.inventoryIdsOverride = nil
    fake.nativeAlarmIds.insert(id.uppercased())
    let nativePresentBridge = AlarmKitBridge(nativeClient: fake)
    let nativePresent = await nativePresentBridge.scheduleAlarm(request)
    XCTAssertEqual(nativePresent.status, "failure")
    XCTAssertEqual(nativePresent.failureReason, "nativeError")
    XCTAssertEqual(fake.scheduleAttempts, 1)
    XCTAssertFalse(mirrorContains(id))
    XCTAssertTrue(pendingMirrorContains(id))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeCanonicalizesNativeUuidForLiveScheduleAndInventory() async throws {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-native-casing")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    let nativePlatformAlarmId = platformAlarmId.uppercased()
    clearMirror()
    UserDefaults.standard.set(
      try completeMirrorData([
        platformAlarmId: [
          "reservationId": request.reservationId,
          "occurrenceId": request.occurrenceId,
          "wakePlanId": request.wakePlanId,
          "platformAlarmId": platformAlarmId,
          "scheduledAt": request.scheduledAt.timeIntervalSinceReferenceDate,
          "targetAt": request.targetAt.timeIntervalSinceReferenceDate,
          "soundId": request.soundId,
          "vibrationEnabled": request.vibrationEnabled,
        ]
      ]),
      forKey: mirrorKey
    )
    fake.nativeAlarmIds.insert(nativePlatformAlarmId)
    defer { clearMirror() }

    let scheduleResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(scheduleResult.status, "success")
    XCTAssertEqual(scheduleResult.platformAlarmId, platformAlarmId)
    XCTAssertEqual(fake.scheduleAttempts, 0)

    let value = await inventoryValue(bridge)
    let response = value as? [String: Any?]
    let rows = response?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["platformAlarmId"] as? String, platformAlarmId)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgePreservesMirrorWhenNativeFailureCommitsUppercaseAlarm() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failFirstSchedule = true
    fake.insertBeforeFailFirstSchedule = true
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-unknown-commit")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let result = await bridge.scheduleAlarm(request)
    XCTAssertEqual(result.failureReason, "nativeError")
    XCTAssertEqual(fake.nativeAlarmIds, Set([platformAlarmId.uppercased()]))
    XCTAssertTrue(pendingMirrorContains(platformAlarmId))
    XCTAssertFalse(mirrorContains(platformAlarmId))

    let inventory = await inventoryValue(bridge)
    let response = inventory as? [String: Any?]
    let rows = response?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.first?["platformAlarmId"] as? String, platformAlarmId)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeObserverCanonicalizesNativeUuidBeforePruning() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-observer-casing")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let scheduleResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(scheduleResult.status, "success")
    await bridge.reconcileMirror(withNativeAlarmIds: [platformAlarmId.uppercased()])
    XCTAssertTrue(mirrorContains(platformAlarmId))
    fake.nativeAlarmIds.remove(platformAlarmId.uppercased())
    await bridge.reconcileMirror(withNativeAlarmIds: [])
    XCTAssertFalse(mirrorContains(platformAlarmId))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsInvalidOrMismatchedCancelOwnershipAndAllowsExactOwner() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-cancel-owner")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }

    let scheduleResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(scheduleResult.status, "success")
    let wrongPlatformAlarmId = UUID().uuidString
    fake.nativeAlarmIds.insert(wrongPlatformAlarmId)
    let invalidPayloads: [[String: Any?]] = [
      [
        "occurrenceId": request.occurrenceId,
        "reservationId": "",
        "platformAlarmId": platformAlarmId.uppercased(),
      ],
      [
        "occurrenceId": request.occurrenceId,
        "reservationId": " \n\t ",
        "platformAlarmId": platformAlarmId.uppercased(),
      ],
      [
        "occurrenceId": request.occurrenceId,
        "reservationId": "wrong-owner",
        "platformAlarmId": platformAlarmId.uppercased(),
      ],
      [
        "occurrenceId": "wrong-occurrence",
        "reservationId": request.reservationId,
        "platformAlarmId": platformAlarmId.uppercased(),
      ],
      [
        "occurrenceId": request.occurrenceId,
        "reservationId": request.reservationId,
        "platformAlarmId": wrongPlatformAlarmId.lowercased(),
      ],
    ]
    for payload in invalidPayloads {
      let result = await bridge.cancelAlarm(payload)
      XCTAssertEqual(result["status"] as? String, "failure")
      XCTAssertEqual(result["failureReason"] as? String, "invalidRequest")
      XCTAssertEqual(fake.cancelCalls, 0)
      XCTAssertTrue(mirrorContains(platformAlarmId))
    }
    XCTAssertEqual(
      fake.nativeAlarmIds,
      Set([platformAlarmId.uppercased(), wrongPlatformAlarmId])
    )

    let valid = await bridge.cancelAlarm([
      "occurrenceId": request.occurrenceId,
      "reservationId": request.reservationId,
      "platformAlarmId": platformAlarmId.uppercased(),
    ])
    XCTAssertEqual(valid["status"] as? String, "success")
    XCTAssertEqual(fake.cancelCalls, 1)
    XCTAssertEqual(fake.nativeAlarmIds, Set([wrongPlatformAlarmId]))
    XCTAssertFalse(mirrorContains(platformAlarmId))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeCancelsExactOwnedPendingAlarm() async {
    let fake = FakeAlarmKitNativeClient()
    let request = makeScheduleRequest("reservation-pending-cancel")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    let bridge = AlarmKitBridge(nativeClient: fake)
    await prepareMirrorTest(bridge, fake: fake)
    defer { clearMirrorSynchronously() }
    fake.failFirstSchedule = true
    fake.insertBeforeFailFirstSchedule = true

    let failedSchedule = await bridge.scheduleAlarm(request)
    XCTAssertEqual(failedSchedule.status, "failure")
    XCTAssertEqual(failedSchedule.failureReason, "nativeError")
    XCTAssertEqual(failedSchedule.platformAlarmId, platformAlarmId)
    XCTAssertEqual(fake.cancelCalls, 0)
    XCTAssertEqual(fake.nativeAlarmIds, Set([platformAlarmId.uppercased()]))
    XCTAssertFalse(mirrorContains(platformAlarmId))
    XCTAssertTrue(pendingMirrorContains(platformAlarmId))
    XCTAssertEqual(mirrorEnvelopeVersion(), 1)
    XCTAssertNotNil(UserDefaults.standard.data(forKey: transactionKey))
    let envelopePending = mirrorEnvelopeObject()?["pending"] as? [String: Any]
    XCTAssertNotNil(envelopePending?[platformAlarmId])

    let result = await bridge.cancelAlarm([
      "occurrenceId": request.occurrenceId,
      "reservationId": request.reservationId,
      "platformAlarmId": platformAlarmId.uppercased(),
    ])
    XCTAssertEqual(result["status"] as? String, "success")
    XCTAssertEqual(fake.cancelCalls, 1)
    XCTAssertTrue(fake.nativeAlarmIds.isEmpty)
    XCTAssertFalse(pendingMirrorContains(platformAlarmId))
    XCTAssertNil(
      (mirrorEnvelopeObject()?["pending"] as? [String: Any])?[platformAlarmId]
    )
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsMirrorlessTupleBearingCancellationWithoutNativeMutation() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let unownedId = UUID().uuidString
    clearMirror()
    defer { clearMirror() }
    fake.nativeAlarmIds.insert(unownedId)

    let result = await bridge.cancelAlarm([
      "occurrenceId": "unowned-occurrence",
      "reservationId": "unowned-reservation",
      "platformAlarmId": unownedId.lowercased(),
    ])

    XCTAssertEqual(result["status"] as? String, "failure")
    XCTAssertEqual(result["failureReason"] as? String, "invalidRequest")
    XCTAssertEqual(fake.cancelCalls, 0)
    XCTAssertEqual(fake.nativeAlarmIds, Set([unownedId]))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeMigratesUppercaseMirrorAndRejectsCanonicalCollision() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-mirror-casing")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    let uppercasePlatformAlarmId = platformAlarmId.uppercased()
    let uppercaseData = mirrorData([
      uppercasePlatformAlarmId: [
        "reservationId": request.reservationId,
        "occurrenceId": request.occurrenceId,
        "wakePlanId": request.wakePlanId,
        "platformAlarmId": uppercasePlatformAlarmId,
      ]
    ])
    clearMirror()
    UserDefaults.standard.set(uppercaseData, forKey: mirrorKey)
    fake.nativeAlarmIds.insert(uppercasePlatformAlarmId)
    defer { clearMirror() }

    let inventory = await inventoryValue(bridge)
    let response = inventory as? [String: Any?]
    let rows = response?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.first?["platformAlarmId"] as? String, platformAlarmId)
    XCTAssertEqual(
      committedMirrorObject()?[platformAlarmId] as? [String: String],
      [
        "reservationId": request.reservationId,
        "occurrenceId": request.occurrenceId,
        "wakePlanId": request.wakePlanId,
        "platformAlarmId": platformAlarmId,
      ]
    )
    XCTAssertEqual(mirrorEnvelopeVersion(), 1)

    let collisionData = mirrorData([
      platformAlarmId: [
        "reservationId": "collision-lower",
        "occurrenceId": "collision-occurrence-lower",
        "wakePlanId": "wake-lower",
        "platformAlarmId": platformAlarmId,
      ],
      uppercasePlatformAlarmId: [
        "reservationId": "collision-upper",
        "occurrenceId": "collision-occurrence-upper",
        "wakePlanId": "wake-upper",
        "platformAlarmId": uppercasePlatformAlarmId,
      ],
    ])
    clearMirror()
    UserDefaults.standard.set(collisionData, forKey: mirrorKey)
    fake.nativeAlarmIds.removeAll()
    fake.inventoryCalls = 0
    let corrupt = await inventoryValue(bridge)
    XCTAssertEqual((corrupt as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), collisionData)
    XCTAssertEqual(fake.inventoryCalls, 1)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeMigratesLegacyPendingAndIdenticalPromotionWithoutCorruption() async {
    let request = makeScheduleRequest("reservation-legacy-pending")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    let record: [String: String] = [
      "reservationId": request.reservationId,
      "occurrenceId": request.occurrenceId,
      "wakePlanId": request.wakePlanId,
      "platformAlarmId": id,
    ]
    let legacyData = mirrorData([id: record])
    let fake = FakeAlarmKitNativeClient()
    fake.nativeAlarmIds.insert(id.uppercased())
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    UserDefaults.standard.set(legacyData, forKey: pendingMirrorKey)
    let result = await inventoryValue(bridge)
    let rows = (result as? [String: Any?])?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertTrue(mirrorContains(id))
    XCTAssertEqual(mirrorEnvelopeVersion(), 1)
    XCTAssertNil(UserDefaults.standard.data(forKey: pendingMirrorKey))

    clearMirror()
    UserDefaults.standard.set(legacyData, forKey: mirrorKey)
    UserDefaults.standard.set(legacyData, forKey: pendingMirrorKey)
    let duplicateFake = FakeAlarmKitNativeClient()
    duplicateFake.nativeAlarmIds.insert(id.uppercased())
    let duplicateBridge = AlarmKitBridge(nativeClient: duplicateFake)
    let duplicateResult = await inventoryValue(duplicateBridge)
    XCTAssertEqual(
      ((duplicateResult as? [String: Any?])?["reservations"] as? [[String: Any?]])?.count,
      1
    )
    XCTAssertEqual(mirrorEnvelopeVersion(), 1)
    XCTAssertNil(UserDefaults.standard.data(forKey: pendingMirrorKey))
    let restartBridge = AlarmKitBridge(nativeClient: fake)
    let cancelResult = await restartBridge.cancelAlarm([
      "occurrenceId": request.occurrenceId,
      "reservationId": request.reservationId,
      "platformAlarmId": id.uppercased(),
    ])
    XCTAssertEqual(cancelResult["status"] as? String, "success")
    XCTAssertTrue(fake.nativeAlarmIds.isEmpty)
    XCTAssertFalse(mirrorContains(id))
    clearMirror()
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeLegacyMirrorConflictsAndMalformedSideRemainRecoverablyCorrupt() async {
    let request = makeScheduleRequest("reservation-legacy-conflict")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    let baseRecord: [String: String] = [
      "reservationId": request.reservationId,
      "occurrenceId": request.occurrenceId,
      "wakePlanId": request.wakePlanId,
      "platformAlarmId": id,
    ]
    let conflictingRecord = [
      "reservationId": request.reservationId,
      "occurrenceId": "different-occurrence",
      "wakePlanId": request.wakePlanId,
      "platformAlarmId": id,
    ]
    let cases: [(Data, Data)] = [
      (mirrorData([id: baseRecord]), Data("not-json".utf8)),
      (mirrorData([id: baseRecord]), mirrorData([id: conflictingRecord])),
    ]

    for (committedData, pendingData) in cases {
      let fake = FakeAlarmKitNativeClient()
      let bridge = AlarmKitBridge(nativeClient: fake)
      clearMirror()
      UserDefaults.standard.set(committedData, forKey: mirrorKey)
      UserDefaults.standard.set(pendingData, forKey: pendingMirrorKey)
      let result = await inventoryValue(bridge)
      XCTAssertEqual((result as? FlutterError)?.code, "corrupt")
      XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), committedData)
      XCTAssertEqual(UserDefaults.standard.data(forKey: pendingMirrorKey), pendingData)
      XCTAssertEqual(fake.inventoryCalls, 1)
    }
    clearMirror()
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeMalformedPendingDoesNotFallBackToEnvelope() async {
    let request = makeScheduleRequest("reservation-envelope-restart")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    let record: [String: String] = [
      "reservationId": request.reservationId,
      "occurrenceId": request.occurrenceId,
      "wakePlanId": request.wakePlanId,
      "platformAlarmId": id,
    ]
    let envelopeData = mirrorEnvelopeData(committed: [id: record], pending: [:])
    let fake = FakeAlarmKitNativeClient()
    fake.nativeAlarmIds.insert(id.uppercased())
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    let malformedPending = Data("stale legacy bytes".utf8)
    UserDefaults.standard.set(envelopeData, forKey: mirrorKey)
    UserDefaults.standard.set(malformedPending, forKey: pendingMirrorKey)

    let result = await inventoryValue(bridge)
    XCTAssertEqual((result as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), envelopeData)
    XCTAssertEqual(UserDefaults.standard.data(forKey: pendingMirrorKey), malformedPending)
    clearMirror()
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeCurrentProjectionDoesNotResurrectCancelledRows() async {
    let fake = FakeAlarmKitNativeClient()
    let request = makeScheduleRequest("reservation-rollback-projection")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    clearMirror()
    defer { clearMirror() }
    let bridge = AlarmKitBridge(nativeClient: fake)

    let scheduleResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(scheduleResult.status, "success")
    let committedProjection = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: mirrorKey)
    )
    XCTAssertNil(
      (try? JSONSerialization.jsonObject(with: committedProjection) as? [String: Any])?["version"]
    )
    XCTAssertEqual(mirrorEnvelopeVersion(), 1)

    let cancelResult = await bridge.cancelAlarm([
      "occurrenceId": request.occurrenceId,
      "reservationId": request.reservationId,
      "platformAlarmId": id.uppercased(),
    ])
    XCTAssertEqual(cancelResult["status"] as? String, "success")
    XCTAssertTrue(fake.nativeAlarmIds.isEmpty)
    let restarted = AlarmKitBridge(nativeClient: fake)
    let inventory = await inventoryValue(restarted)
    let rows = (inventory as? [String: Any?])?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 0)
    let rewrittenProjection = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: mirrorKey)
    )
    let rewrittenProjectionObject = try! XCTUnwrap(
      try? JSONSerialization.jsonObject(with: rewrittenProjection) as? [String: Any]
    )
    XCTAssertNil(rewrittenProjectionObject["version"])
    XCTAssertTrue(rewrittenProjectionObject.isEmpty)
    let rewrittenEnvelope = try! XCTUnwrap(mirrorEnvelopeObject())
    XCTAssertEqual((rewrittenEnvelope["committed"] as? [String: Any])?.count, 0)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeUnsupportedEnvelopeRemainsCorruptWithoutLoss() async {
    let request = makeScheduleRequest("reservation-envelope-fallback")
    let id = calarmPlatformAlarmId(for: request.reservationId)
    let record: [String: String] = [
      "reservationId": request.reservationId,
      "occurrenceId": request.occurrenceId,
      "wakePlanId": request.wakePlanId,
      "platformAlarmId": id,
    ]
    let fake = FakeAlarmKitNativeClient()
    fake.nativeAlarmIds.insert(id.uppercased())
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    let legacyData = mirrorData([id: record])
    let unsupportedEnvelope = Data(
      "{\"version\":2,\"committed\":{},\"pending\":{}}".utf8
    )
    UserDefaults.standard.set(legacyData, forKey: mirrorKey)
    UserDefaults.standard.set(unsupportedEnvelope, forKey: envelopeKey)
    defer { clearMirror() }

    let inventory = await inventoryValue(bridge)
    XCTAssertEqual((inventory as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), legacyData)
    XCTAssertEqual(UserDefaults.standard.data(forKey: envelopeKey), unsupportedEnvelope)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeReconcilesActualPriorEnvelopeWriterBeforeRestart() async {
    let currentRequest = makeScheduleRequest("reservation-current-envelope")
    let priorRequest = makeScheduleRequest(
      "reservation-prior-envelope",
      occurrenceId: "prior-occurrence"
    )
    let currentId = calarmPlatformAlarmId(for: currentRequest.reservationId)
    let priorId = calarmPlatformAlarmId(for: priorRequest.reservationId)
    let priorRecord: [String: String] = [
      "reservationId": priorRequest.reservationId,
      "occurrenceId": priorRequest.occurrenceId,
      "wakePlanId": priorRequest.wakePlanId,
      "platformAlarmId": priorId,
    ]
    let fake = FakeAlarmKitNativeClient()
    clearMirror()
    let currentWriter = AlarmKitBridge(nativeClient: fake)
    let currentResult = await currentWriter.scheduleAlarm(currentRequest)
    XCTAssertEqual(currentResult.status, "success")
    try! fake.cancel(id: UUID(uuidString: currentId)!)
    fake.nativeAlarmIds.insert(priorId.uppercased())
    let bridge = AlarmKitBridge(nativeClient: fake)
    defer { clearMirror() }

    // This is the exact prior writer shape: a MirrorEnvelope in the legacy
    // key, including a changed occurrence identity, after a current envelope
    // was already published.
    UserDefaults.standard.set(
      mirrorEnvelopeData(committed: [priorId: priorRecord], pending: [:]),
      forKey: mirrorKey
    )

    let inventory = await inventoryValue(bridge)
    let rows = (inventory as? [String: Any?])?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["reservationId"] as? String, priorRequest.reservationId)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, priorRequest.occurrenceId)
    XCTAssertNotEqual(rows?.first?["reservationId"] as? String, currentRequest.reservationId)

    // Simulate the same prior reader cancelling the row, leaving a prior
    // empty envelope while the current envelope still contains stale data.
    try! fake.cancel(id: UUID(uuidString: priorId)!)
    UserDefaults.standard.set(
      mirrorEnvelopeData(committed: [:], pending: [:]),
      forKey: mirrorKey
    )
    let restarted = AlarmKitBridge(nativeClient: fake)
    let afterCancel = await inventoryValue(restarted)
    let afterRows = (afterCancel as? [String: Any?])?["reservations"]
      as? [[String: Any?]]
    XCTAssertEqual(afterRows?.count, 0)
    XCTAssertEqual((mirrorEnvelopeObject()?["committed"] as? [String: Any])?.count, 0)

    // A native row that exists only in the stale current envelope is not
    // resurrected; the reader reports non-authoritative state instead.
    clearMirror()
    let conflictFake = FakeAlarmKitNativeClient()
    let conflictWriter = AlarmKitBridge(nativeClient: conflictFake)
    let conflictResult = await conflictWriter.scheduleAlarm(currentRequest)
    XCTAssertEqual(conflictResult.status, "success")
    let currentEnvelopeData = try! XCTUnwrap(
      UserDefaults.standard.data(forKey: envelopeKey)
    )
    let priorEmptyData = mirrorData([:])
    UserDefaults.standard.set(currentEnvelopeData, forKey: envelopeKey)
    UserDefaults.standard.set(priorEmptyData, forKey: mirrorKey)
    let conflictBridge = AlarmKitBridge(nativeClient: conflictFake)
    let conflictInventoryResult = await inventoryValue(conflictBridge)
    XCTAssertEqual((conflictInventoryResult as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), priorEmptyData)
    XCTAssertEqual(UserDefaults.standard.data(forKey: envelopeKey), currentEnvelopeData)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeNativeReadFailureDoesNotPersistUppercaseMirrorMigration() async {
    let fake = FakeAlarmKitNativeClient()
    fake.inventoryError = true
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-native-read-failure")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    let uppercasePlatformAlarmId = platformAlarmId.uppercased()
    let originalData = mirrorData([
      uppercasePlatformAlarmId: [
        "reservationId": request.reservationId,
        "occurrenceId": request.occurrenceId,
        "wakePlanId": request.wakePlanId,
        "platformAlarmId": uppercasePlatformAlarmId,
      ]
    ])
    clearMirror()
    UserDefaults.standard.set(originalData, forKey: mirrorKey)
    defer { clearMirror() }

    let value = await inventoryValue(bridge)
    XCTAssertEqual((value as? FlutterError)?.code, "nativeError")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), originalData)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsMalformedAndDuplicateNativeSnapshotsBeforeScheduleSideEffects() async {
    let request = makeScheduleRequest("reservation-invalid-native-snapshot")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    let cases = [
      ["not-a-uuid"],
      [platformAlarmId, platformAlarmId.uppercased()],
      [calarmPlatformAlarmId(for: "unrelated"), calarmPlatformAlarmId(for: "unrelated")],
    ]

    for nativeIds in cases {
      let fake = FakeAlarmKitNativeClient()
      fake.inventoryIdsOverride = nativeIds
      let bridge = AlarmKitBridge(nativeClient: fake)
      clearMirror()

      let result = await bridge.scheduleAlarm(request)
      XCTAssertNotEqual(result.status, "success")
      XCTAssertEqual(result.failureReason, "unknown")
      XCTAssertEqual(fake.scheduleAttempts, 0)
      XCTAssertNil(UserDefaults.standard.data(forKey: mirrorKey))
    }
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsValidUnmappedNativeIdentityAcrossScheduleInventoryObserverAndCleanup() async {
    let request = makeScheduleRequest("reservation-known-native")
    let knownId = calarmPlatformAlarmId(for: request.reservationId)
    let unrelatedId = calarmPlatformAlarmId(for: "reservation-unmapped-native")
    let originalData = mirrorData([
      knownId: [
        "reservationId": request.reservationId,
        "occurrenceId": request.occurrenceId,
        "wakePlanId": request.wakePlanId,
        "platformAlarmId": knownId,
      ]
    ])

    let scheduleFake = FakeAlarmKitNativeClient()
    scheduleFake.inventoryIdsOverride = [unrelatedId.uppercased()]
    let scheduleBridge = AlarmKitBridge(nativeClient: scheduleFake)
    clearMirror()
    let scheduleResult = await scheduleBridge.scheduleAlarm(request)
    XCTAssertEqual(scheduleResult.failureReason, "unknown")
    XCTAssertEqual(scheduleFake.scheduleAttempts, 0)
    XCTAssertNil(UserDefaults.standard.data(forKey: mirrorKey))

    let inventoryFake = FakeAlarmKitNativeClient()
    inventoryFake.inventoryIdsOverride = [unrelatedId.uppercased()]
    let inventoryBridge = AlarmKitBridge(nativeClient: inventoryFake)
    UserDefaults.standard.set(originalData, forKey: mirrorKey)
    let inventoryResult = await inventoryValue(inventoryBridge)
    XCTAssertEqual((inventoryResult as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), originalData)

    let observerFake = FakeAlarmKitNativeClient()
    observerFake.inventoryIdsOverride = [unrelatedId.uppercased()]
    let observerBridge = AlarmKitBridge(nativeClient: observerFake)
    let observerData = UserDefaults.standard.data(forKey: mirrorKey)
    await observerBridge.reconcileMirror(withNativeAlarmIds: [unrelatedId.uppercased()])
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), observerData)
    let observerInventory = await inventoryValue(observerBridge)
    XCTAssertEqual((observerInventory as? FlutterError)?.code, "corrupt")

    let cleanupFake = FakeAlarmKitNativeClient()
    cleanupFake.failFirstSchedule = true
    cleanupFake.inventoryIdsByCall = [1: [], 2: [unrelatedId.uppercased()]]
    let cleanupBridge = AlarmKitBridge(nativeClient: cleanupFake)
    clearMirror()
    let cleanupResult = await cleanupBridge.scheduleAlarm(
      makeScheduleRequest("reservation-cleanup-unmapped")
    )
    XCTAssertEqual(cleanupResult.failureReason, "nativeError")
    XCTAssertNil(cleanupResult.platformAlarmId)
    XCTAssertTrue(pendingMirrorContains(calarmPlatformAlarmId(for: "reservation-cleanup-unmapped")))
    XCTAssertEqual(committedMirrorObject()?.count, 0)
    XCTAssertEqual(mirrorEnvelopeVersion(), 1)
    XCTAssertEqual(cleanupFake.cancelCalls, 0)
    clearMirror()
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeDuplicateAndMalformedInventorySnapshotsPreserveMirrorBytes() async {
    let request = makeScheduleRequest("reservation-invalid-inventory")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    let uppercasePlatformAlarmId = platformAlarmId.uppercased()
    let originalData = mirrorData([
      uppercasePlatformAlarmId: [
        "reservationId": request.reservationId,
        "occurrenceId": request.occurrenceId,
        "wakePlanId": request.wakePlanId,
        "platformAlarmId": uppercasePlatformAlarmId,
      ]
    ])
    let nativeIdCases = [
      ["not-a-uuid"],
      [platformAlarmId, uppercasePlatformAlarmId],
      [calarmPlatformAlarmId(for: "unrelated"), calarmPlatformAlarmId(for: "unrelated")],
    ]

    for nativeIds in nativeIdCases {
      let fake = FakeAlarmKitNativeClient()
      fake.inventoryIdsOverride = nativeIds
      let bridge = AlarmKitBridge(nativeClient: fake)
      clearMirror()
      UserDefaults.standard.set(originalData, forKey: mirrorKey)

      let value = await inventoryValue(bridge)
      XCTAssertEqual((value as? FlutterError)?.code, "corrupt")
      XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), originalData)
    }
    clearMirror()
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeObserverAuthoritativeReadAndValidationFailuresPreserveMirrorBytes() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-invalid-observer")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    let uppercasePlatformAlarmId = platformAlarmId.uppercased()
    clearMirror()
    defer { clearMirror() }
    let scheduleResult = await bridge.scheduleAlarm(request)
    XCTAssertEqual(scheduleResult.status, "success")
    let artifactKeys = [mirrorKey, pendingMirrorKey, envelopeKey, transactionKey]
    let originalArtifacts = artifactKeys.map {
      UserDefaults.standard.data(forKey: $0)
    }

    fake.inventoryError = true
    await bridge.reconcileMirror(withNativeAlarmIds: [])
    XCTAssertEqual(
      artifactKeys.map { UserDefaults.standard.data(forKey: $0) },
      originalArtifacts
    )
    fake.inventoryError = false
    fake.inventoryIdsOverride = [uppercasePlatformAlarmId, "not-a-uuid"]
    await bridge.reconcileMirror(withNativeAlarmIds: [platformAlarmId])
    XCTAssertEqual(
      artifactKeys.map { UserDefaults.standard.data(forKey: $0) },
      originalArtifacts
    )
    fake.inventoryIdsOverride = [platformAlarmId, uppercasePlatformAlarmId]
    await bridge.reconcileMirror(withNativeAlarmIds: [])
    XCTAssertEqual(
      artifactKeys.map { UserDefaults.standard.data(forKey: $0) },
      originalArtifacts
    )
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeUnknownScheduleCleanupPreservesUppercaseMirrorBytes() async {
    let fake = FakeAlarmKitNativeClient()
    fake.failFirstSchedule = true
    fake.insertBeforeFailFirstSchedule = true
    let bridge = AlarmKitBridge(nativeClient: fake)
    let request = makeScheduleRequest("reservation-cleanup-casing")
    let platformAlarmId = calarmPlatformAlarmId(for: request.reservationId)
    let uppercasePlatformAlarmId = platformAlarmId.uppercased()
    let originalData = mirrorData([
      uppercasePlatformAlarmId: [
        "reservationId": request.reservationId,
        "occurrenceId": request.occurrenceId,
        "wakePlanId": request.wakePlanId,
        "platformAlarmId": uppercasePlatformAlarmId,
      ]
    ])
    clearMirror()
    UserDefaults.standard.set(originalData, forKey: mirrorKey)
    defer { clearMirror() }

    let result = await bridge.scheduleAlarm(request)
    XCTAssertEqual(result.failureReason, "nativeError")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), originalData)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsKeyMismatchBeforePruningEmptyNativeInventory() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let key = calarmPlatformAlarmId(for: "reservation-1")
    let wrongPlatformId = calarmPlatformAlarmId(for: "reservation-2")
    let data = mirrorData([
      key: [
        "reservationId": "reservation-1",
        "occurrenceId": "occurrence-1",
        "wakePlanId": "wake-plan-1",
        "platformAlarmId": wrongPlatformId,
      ]
    ])
    clearMirror()
    UserDefaults.standard.set(data, forKey: mirrorKey)
    defer { clearMirror() }

    let value = await inventoryValue(bridge)
    XCTAssertEqual((value as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), data)
    XCTAssertEqual(fake.inventoryCalls, 1)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeRejectsDuplicateMirrorIdentityBeforePruning() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    let firstId = calarmPlatformAlarmId(for: "reservation-1")
    let secondId = calarmPlatformAlarmId(for: "reservation-2")
    let data = mirrorData([
      firstId: [
        "reservationId": "same-reservation",
        "occurrenceId": "occurrence-1",
        "wakePlanId": "wake-plan-1",
        "platformAlarmId": firstId,
      ],
      secondId: [
        "reservationId": "same-reservation",
        "occurrenceId": "occurrence-2",
        "wakePlanId": "wake-plan-2",
        "platformAlarmId": secondId,
      ],
    ])
    clearMirror()
    UserDefaults.standard.set(data, forKey: mirrorKey)
    defer { clearMirror() }

    let value = await inventoryValue(bridge)
    XCTAssertEqual((value as? FlutterError)?.code, "corrupt")
    XCTAssertEqual(UserDefaults.standard.data(forKey: mirrorKey), data)
    XCTAssertEqual(fake.inventoryCalls, 1)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testBridgeReportsCorruptPersistedMirrorExplicitly() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    UserDefaults.standard.set(Data("not-json".utf8), forKey: mirrorKey)
    defer { clearMirror() }

    let value: Any? = await withCheckedContinuation {
      (continuation: CheckedContinuation<Any?, Never>) in
      bridge.getInventory { result in
        continuation.resume(returning: result)
      }
    }
    guard let error = value as? FlutterError else {
      XCTFail("Expected a corrupt inventory FlutterError")
      return
    }
    XCTAssertEqual(error.code, "corrupt")
  }

  @available(iOS 26.0, *)
  @MainActor
  func testReservationGenerationPayloadIsExactNonNegativeAndLegacyDefaultsToZero() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    defer { clearMirror() }

    let legacy = await bridge.scheduleOccurrence(makeSchedulePayload())
    XCTAssertEqual(legacy["status"] as? String, "success")
    XCTAssertEqual(legacy["reservationGeneration"] as? Int, 0)
    XCTAssertEqual(fake.scheduleAttempts, 1)

    let encodedZeroGenerations: [Any] = [NSNumber(value: 0), Int32(0), Int64(0)]
    for (index, generation) in encodedZeroGenerations.enumerated() {
      var payload = makeSchedulePayload(occurrenceId: "typed-zero-\(index)")
      payload["reservationId"] = "reservation-typed-zero-\(index)"
      payload["reservationGeneration"] = generation
      let row = await bridge.scheduleOccurrence(payload)
      XCTAssertEqual(row["status"] as? String, "success")
      XCTAssertEqual(row["reservationGeneration"] as? Int, 0)
    }
    XCTAssertEqual(fake.scheduleAttempts, 4)

    for invalid: Any in [-1, 1.25, true, "1"] {
      var payload = makeSchedulePayload(occurrenceId: "invalid-\(String(describing: invalid))")
      payload["reservationId"] = "reservation-invalid-\(String(describing: invalid))"
      payload["reservationGeneration"] = invalid
      let row = await bridge.scheduleOccurrence(payload)
      XCTAssertEqual(row["status"] as? String, "failure")
      XCTAssertEqual(row["failureReason"] as? String, "invalidRequest")
      XCTAssertEqual(fake.scheduleAttempts, 4)
    }
  }

  @available(iOS 26.0, *)
  @MainActor
  func testReservationGenerationRejectsLowerEqualMismatchAndCrossPlanBeforeMutation() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    defer { clearMirror() }

    let initial = makeScheduleRequest("reservation-generation-order")
    let initialResult = await bridge.scheduleAlarm(initial)
    let exactRetryResult = await bridge.scheduleAlarm(initial)
    XCTAssertEqual(initialResult.status, "success")
    XCTAssertEqual(exactRetryResult.status, "success")
    XCTAssertEqual(fake.scheduleAttempts, 1, "an exact equal-generation retry is idempotent")

    let equalMismatch = makeScheduleRequest(
      initial.reservationId,
      occurrenceId: "occurrence-equal-mismatch",
      reservationGeneration: 0
    )
    let equalMismatchResult = await bridge.scheduleAlarm(equalMismatch)
    XCTAssertEqual(equalMismatchResult.failureReason, "invalidRequest")

    let higher = makeScheduleRequest(
      initial.reservationId,
      occurrenceId: "occurrence-generation-five",
      reservationGeneration: 5
    )
    let higherResult = await bridge.scheduleAlarm(higher)
    XCTAssertEqual(higherResult.status, "success")
    XCTAssertEqual(fake.scheduleAttempts, 2, "generation gaps are accepted")

    let delayedResult = await bridge.scheduleAlarm(initial)
    XCTAssertEqual(delayedResult.failureReason, "invalidRequest")
    let otherPlan = makeScheduleRequest(
      initial.reservationId,
      occurrenceId: "occurrence-other-plan",
      reservationGeneration: 6,
      wakePlanId: "wake-plan-2"
    )
    let otherPlanResult = await bridge.scheduleAlarm(otherPlan)
    XCTAssertEqual(otherPlanResult.failureReason, "invalidRequest")
    XCTAssertEqual(fake.scheduleAttempts, 2, "replays fail before native mutation")

    let inventory = await inventoryValue(bridge) as? [String: Any?]
    let rows = inventory?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["reservationGeneration"] as? Int, 5)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testReservationFirstSightingAtNonZeroGenerationIsAccepted() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    defer { clearMirror() }

    let request = makeScheduleRequest(
      "reservation-first-sighting",
      reservationGeneration: 3
    )
    let result = await bridge.scheduleAlarm(request)
    XCTAssertEqual(result.status, "success")
    XCTAssertEqual(fake.scheduleAttempts, 1)

    let older = await bridge.scheduleAlarm(makeScheduleRequest(request.reservationId))
    XCTAssertEqual(older.failureReason, "invalidRequest", "it is durable authority now")
    XCTAssertEqual(fake.scheduleAttempts, 1)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testReservationRetirementSurvivesCancelAndAllowsOnlyHigherSamePlanGeneration() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    defer { clearMirror() }

    let initial = makeScheduleRequest("reservation-retirement")
    let initialResult = await bridge.scheduleAlarm(initial)
    let initialId = try! XCTUnwrap(initialResult.platformAlarmId)
    let generationThree = makeScheduleRequest(
      initial.reservationId,
      occurrenceId: "occurrence-generation-three",
      reservationGeneration: 3
    )
    let replacement = await bridge.scheduleAlarm(generationThree)
    let replacementId = try! XCTUnwrap(replacement.platformAlarmId)

    let cancel: [String: Any?] = [
      "occurrenceId": generationThree.occurrenceId,
      "reservationId": generationThree.reservationId,
      "reservationGeneration": generationThree.reservationGeneration,
      "platformAlarmId": replacementId,
    ]
    let cancelResult = await bridge.cancelAlarm(cancel)
    XCTAssertEqual(cancelResult["status"] as? String, "success")
    let cancelCalls = fake.cancelCalls
    let cancelRetryResult = await bridge.cancelAlarm(cancel)
    XCTAssertEqual(cancelRetryResult["status"] as? String, "success")
    XCTAssertEqual(fake.cancelCalls, cancelCalls, "retired exact cancellation is idempotent")
    XCTAssertNotNil(UserDefaults.standard.data(forKey: authorityKey))

    let retiredReplay = await bridge.scheduleAlarm(generationThree)
    XCTAssertEqual(retiredReplay.failureReason, "invalidRequest")
    let generationNine = makeScheduleRequest(
      initial.reservationId,
      occurrenceId: "occurrence-generation-nine",
      reservationGeneration: 9
    )
    let generationNineResult = await bridge.scheduleAlarm(generationNine)
    XCTAssertEqual(generationNineResult.status, "success")
    XCTAssertNotEqual(initialId, replacementId)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testReservationGenerationReplacementRollbackCanReupgradeAfterReopen() async {
    enum Crash: Error { case injected }
    let fake = FakeAlarmKitNativeClient()
    clearMirror()
    defer { clearMirror() }
    let initial = makeScheduleRequest("reservation-reupgrade")
    let crashingBridge = AlarmKitBridge(
      nativeClient: fake,
      replacementBeforeCommit: { throw Crash.injected }
    )
    let initialResult = await crashingBridge.scheduleAlarm(initial)
    XCTAssertEqual(initialResult.status, "success")
    let upgraded = makeScheduleRequest(
      initial.reservationId,
      occurrenceId: "occurrence-reupgrade",
      reservationGeneration: 8
    )
    let crashedUpgrade = await crashingBridge.scheduleAlarm(upgraded)
    XCTAssertEqual(crashedUpgrade.status, "failure")

    let reopenedBridge = AlarmKitBridge(nativeClient: fake)
    let retryResult = await reopenedBridge.scheduleAlarm(upgraded)
    XCTAssertEqual(retryResult.status, "success")
    let inventory = await inventoryValue(reopenedBridge) as? [String: Any?]
    let rows = inventory?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, upgraded.occurrenceId)
    XCTAssertEqual(rows?.first?["reservationGeneration"] as? Int, 8)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testReservationGenerationJournalCommitsSoleCandidateAfterReopen() async {
    enum Crash: Error { case injected }
    let fake = FakeAlarmKitNativeClient()
    clearMirror()
    defer { clearMirror() }
    let initial = makeScheduleRequest("reservation-journal-generation")
    let crashingBridge = AlarmKitBridge(
      nativeClient: fake,
      replacementAfterRetireBeforeCommit: { throw Crash.injected }
    )
    let initialResult = await crashingBridge.scheduleAlarm(initial)
    XCTAssertEqual(initialResult.status, "success")
    let upgraded = makeScheduleRequest(
      initial.reservationId,
      occurrenceId: "occurrence-journal-generation",
      reservationGeneration: 4
    )
    let crashedUpgrade = await crashingBridge.scheduleAlarm(upgraded)
    XCTAssertEqual(crashedUpgrade.status, "failure")
    XCTAssertNotNil(UserDefaults.standard.data(forKey: replacementJournalKey))

    let reopenedBridge = AlarmKitBridge(nativeClient: fake)
    let inventory = await inventoryValue(reopenedBridge) as? [String: Any?]
    let rows = inventory?["reservations"] as? [[String: Any?]]
    XCTAssertEqual(rows?.count, 1)
    XCTAssertEqual(rows?.first?["occurrenceId"] as? String, upgraded.occurrenceId)
    XCTAssertEqual(rows?.first?["reservationGeneration"] as? Int, 4)
    XCTAssertNil(UserDefaults.standard.data(forKey: replacementJournalKey))
  }

  @available(iOS 26.0, *)
  @MainActor
  func testDisappearancePersistsRetirementAndRejectsDelayedReplayAfterReopen() async {
    let fake = FakeAlarmKitNativeClient()
    clearMirror()
    defer { clearMirror() }
    let initial = makeScheduleRequest("reservation-disappeared")
    let bridge = AlarmKitBridge(nativeClient: fake)
    let initialResult = await bridge.scheduleAlarm(initial)
    XCTAssertEqual(initialResult.status, "success")
    fake.nativeAlarmIds.removeAll()
    _ = await inventoryValue(bridge)
    XCTAssertFalse(mirrorContains(calarmPlatformAlarmId(for: initial.reservationId)))
    XCTAssertNotNil(UserDefaults.standard.data(forKey: authorityKey))

    let reopenedBridge = AlarmKitBridge(nativeClient: fake)
    let delayedReplay = await reopenedBridge.scheduleAlarm(initial)
    XCTAssertEqual(delayedReplay.failureReason, "invalidRequest")
    let later = makeScheduleRequest(
      initial.reservationId,
      occurrenceId: "occurrence-after-disappearance",
      reservationGeneration: 2
    )
    let laterResult = await reopenedBridge.scheduleAlarm(later)
    XCTAssertEqual(laterResult.status, "success")
  }

  @available(iOS 26.0, *)
  @MainActor
  func testCorruptReservationAuthorityFailsClosedBeforeNativeMutation() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    defer { clearMirror() }
    UserDefaults.standard.set(Data("not-json".utf8), forKey: authorityKey)

    let result = await bridge.scheduleAlarm(makeScheduleRequest("reservation-corrupt-authority"))
    XCTAssertNotEqual(result.status, "success")
    XCTAssertEqual(fake.scheduleAttempts, 0)
    XCTAssertEqual(fake.cancelCalls, 0)
  }

  @available(iOS 26.0, *)
  @MainActor
  func testDuplicateReservationAuthorityFailsClosedBeforeNativeMutation() async {
    let fake = FakeAlarmKitNativeClient()
    let bridge = AlarmKitBridge(nativeClient: fake)
    clearMirror()
    defer { clearMirror() }
    let first = makeScheduleRequest("reservation-authority-one", occurrenceId: "occurrence-one")
    let second = makeScheduleRequest("reservation-authority-two", occurrenceId: "occurrence-two")
    let firstResult = await bridge.scheduleAlarm(first)
    let secondResult = await bridge.scheduleAlarm(second)
    XCTAssertEqual(firstResult.status, "success")
    XCTAssertEqual(secondResult.status, "success")

    let data = try! XCTUnwrap(UserDefaults.standard.data(forKey: authorityKey))
    var ledger = try! XCTUnwrap(
      JSONSerialization.jsonObject(with: data) as? [String: Any]
    )
    var reservations = try! XCTUnwrap(ledger["reservations"] as? [String: Any])
    var secondRecord = try! XCTUnwrap(
      reservations[second.reservationId] as? [String: Any]
    )
    secondRecord["occurrenceId"] = first.occurrenceId
    reservations[second.reservationId] = secondRecord
    ledger["reservations"] = reservations
    UserDefaults.standard.set(
      try! JSONSerialization.data(withJSONObject: ledger, options: [.sortedKeys]),
      forKey: authorityKey
    )
    let attempts = fake.scheduleAttempts

    let result = await bridge.scheduleAlarm(makeScheduleRequest("reservation-authority-three"))
    XCTAssertNotEqual(result.status, "success")
    XCTAssertEqual(fake.scheduleAttempts, attempts)
  }
}

private let mirrorKey = "net.xpadev.calarm/native_alarm_mirror"
private let pendingMirrorKey = "net.xpadev.calarm/native_alarm_pending_mirror"
private let envelopeKey = "net.xpadev.calarm/native_alarm_mirror_envelope"
private let transactionKey = "net.xpadev.calarm/native_alarm_mirror_transaction"
private let replacementJournalKey = "net.xpadev.calarm/native_alarm_replacement_journal"
private let authorityKey = "net.xpadev.calarm/native_alarm_reservation_authority"

@MainActor
private final class FakeAlarmKitNativeClient: AlarmKitNativeClient {
  enum FakeError: Error {
    case scheduleFailed
    case inventoryFailed
  }

  var isAuthorized = true
  var nativeAlarmIds = Set<String>()
  var scheduleAttempts = 0
  var activeSchedules = 0
  var maxActiveSchedules = 0
  var firstScheduleStarted = false
  var allowFirstScheduleToFinish = false
  var gateFirstSchedule = false
  var failFirstSchedule = false
  var failedScheduleAttempts = Set<Int>()
  var removeBeforeFailScheduleAttempts = Set<Int>()
  var throwAfterMutationScheduleAttempts = Set<Int>()
  var insertBeforeFailFirstSchedule = false
  var cancelCalls = 0
  var failedCancelAttempts = Set<Int>()
  var throwAfterMutationCancelAttempts = Set<Int>()
  var scheduledRequests: [String: ScheduleRequest] = [:]
  var inventoryCalls = 0
  var inventoryError = false
  var inventoryErrorOnCall: Int?
  var inventoryIdsOverride: [String]?
  var inventoryIdsByCall: [Int: [String]] = [:]
  var gatedScheduleAttempts = Set<Int>()
  var gatedScheduleStartedAttempts = Set<Int>()
  var allowGatedSchedules = false
  var alarmLimit: Int?

  func inventory() throws -> [NativeAlarmSnapshot] {
    inventoryCalls += 1
    if inventoryError || inventoryErrorOnCall == inventoryCalls {
      throw FakeError.inventoryFailed
    }
    let ids = inventoryIdsByCall[inventoryCalls]
      ?? inventoryIdsOverride
      ?? Array(nativeAlarmIds)
    return ids.map {
      NativeAlarmSnapshot(platformAlarmId: $0, status: "scheduled")
    }
  }

  func schedule(id: UUID, request: ScheduleRequest) async throws -> String {
    scheduleAttempts += 1
    activeSchedules += 1
    maxActiveSchedules = max(maxActiveSchedules, activeSchedules)
    defer { activeSchedules -= 1 }

    if gateFirstSchedule && scheduleAttempts == 1 {
      firstScheduleStarted = true
      while !allowFirstScheduleToFinish {
        await Task.yield()
      }
    }
    if gatedScheduleAttempts.contains(scheduleAttempts) {
      gatedScheduleStartedAttempts.insert(scheduleAttempts)
      while !allowGatedSchedules {
        await Task.yield()
      }
    }
    if failFirstSchedule && scheduleAttempts == 1 {
      if insertBeforeFailFirstSchedule {
        nativeAlarmIds.insert(id.uuidString)
      }
      throw FakeError.scheduleFailed
    }
    if failedScheduleAttempts.contains(scheduleAttempts) {
      if removeBeforeFailScheduleAttempts.contains(scheduleAttempts) {
        nativeAlarmIds.remove(id.uuidString)
        scheduledRequests.removeValue(forKey: id.uuidString.lowercased())
      }
      throw FakeError.scheduleFailed
    }
    if #available(iOS 26.0, *), let alarmLimit, nativeAlarmIds.count >= alarmLimit {
      throw AlarmManager.AlarmError.maximumLimitReached
    }
    nativeAlarmIds.insert(id.uuidString)
    scheduledRequests[id.uuidString.lowercased()] = request
    if throwAfterMutationScheduleAttempts.contains(scheduleAttempts) {
      throw FakeError.scheduleFailed
    }
    return id.uuidString
  }

  func cancel(id: UUID) throws {
    cancelCalls += 1
    if failedCancelAttempts.contains(cancelCalls) {
      throw FakeError.scheduleFailed
    }
    nativeAlarmIds.remove(id.uuidString)
    scheduledRequests.removeValue(forKey: id.uuidString.lowercased())
    if throwAfterMutationCancelAttempts.contains(cancelCalls) {
      throw FakeError.scheduleFailed
    }
  }
}

private func makeScheduleRequest(
  _ reservationId: String = "reservation-1",
  occurrenceId: String = "occurrence-1",
  reservationGeneration: Int = 0,
  wakePlanId: String = "wake-plan-1"
) -> ScheduleRequest {
  let date = Date(timeIntervalSince1970: 1_900_000_000)
  return ScheduleRequest(
    occurrenceId: occurrenceId,
    reservationId: reservationId,
    reservationGeneration: reservationGeneration,
    wakePlanId: wakePlanId,
    scheduledAt: date,
    targetAt: date,
    soundId: "default",
    vibrationEnabled: true
  )
}

private func makeSchedulePayload(
  occurrenceId: String = "occurrence-1"
) -> [String: Any?] {
  let date = "2030-04-05T06:07:08.000Z"
  return [
    "occurrenceId": occurrenceId,
    "wakePlanId": "wake-plan-1",
    "scheduledAt": date,
    "targetAt": date,
    "soundId": "default",
    "vibrationEnabled": true,
  ]
}

private func clearMirror() {
  UserDefaults.standard.removeObject(forKey: mirrorKey)
  UserDefaults.standard.removeObject(forKey: pendingMirrorKey)
  UserDefaults.standard.removeObject(forKey: envelopeKey)
  UserDefaults.standard.removeObject(forKey: transactionKey)
  UserDefaults.standard.removeObject(forKey: replacementJournalKey)
  UserDefaults.standard.removeObject(forKey: authorityKey)
}

private func clearMirrorSynchronously() {
  clearMirror()
  _ = UserDefaults.standard.synchronize()
}

@available(iOS 26.0, *)
@MainActor
private func prepareMirrorTest(
  _ bridge: AlarmKitBridge,
  fake: FakeAlarmKitNativeClient
) async {
  clearMirrorSynchronously()
  // The application bridge starts launch reconciliation before XCTest. Drain
  // that shared coordinator work so a focused test cannot have its newly
  // persisted scenario pruned by the startup wake hint.
  await bridge.reconcileMirrorOnObservationStart()
  clearMirrorSynchronously()
  fake.inventoryCalls = 0
}

private func mirrorData(_ records: [String: [String: String]]) -> Data {
  try! JSONSerialization.data(withJSONObject: records, options: [.sortedKeys])
}

private func completeMirrorData(_ records: [String: [String: Any]]) throws -> Data {
  try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys])
}

private func mirrorEnvelopeData(
  committed: [String: [String: String]],
  pending: [String: [String: String]]
) -> Data {
  try! JSONSerialization.data(
    withJSONObject: [
      "version": 1,
      "committed": committed,
      "pending": pending,
    ],
    options: [.sortedKeys]
  )
}

private func mirrorContains(_ platformAlarmId: String) -> Bool {
  committedMirrorObject()?[platformAlarmId] != nil
}

private func pendingMirrorContains(_ platformAlarmId: String) -> Bool {
  guard let data = UserDefaults.standard.data(forKey: pendingMirrorKey),
    let mirror = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  else {
    guard let envelope = mirrorEnvelopeObject() else { return false }
    let pending = envelope["pending"] as? [String: Any]
    return pending?[platformAlarmId] != nil
  }
  return mirror[platformAlarmId] != nil
}

private func mirrorEnvelopeObject() -> [String: Any]? {
  guard let data = UserDefaults.standard.data(forKey: envelopeKey)
      ?? UserDefaults.standard.data(forKey: mirrorKey),
    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
    object["version"] != nil
  else { return nil }
  return object
}

private func committedMirrorObject() -> [String: Any]? {
  guard let data = UserDefaults.standard.data(forKey: envelopeKey)
      ?? UserDefaults.standard.data(forKey: mirrorKey),
    let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
  else { return nil }
  return (object["committed"] as? [String: Any]) ?? object
}

private func mirrorEnvelopeVersion() -> Int? {
  mirrorEnvelopeObject()?["version"] as? Int
}

@MainActor
private func inventoryValue(_ bridge: AlarmKitBridge) async -> Any? {
  await withCheckedContinuation {
    (continuation: CheckedContinuation<Any?, Never>) in
    bridge.getInventory { result in
      continuation.resume(returning: result)
    }
  }
}

@MainActor
private func methodChannelValue(
  _ bridge: AlarmKitBridge,
  method: String,
  arguments: Any?
) async -> Any? {
  await withCheckedContinuation {
    (continuation: CheckedContinuation<Any?, Never>) in
    bridge.handle(
      FlutterMethodCall(methodName: method, arguments: arguments)
    ) { result in
      continuation.resume(returning: result)
    }
  }
}
