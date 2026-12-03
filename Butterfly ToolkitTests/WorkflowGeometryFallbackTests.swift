// 验证照片流逐图切换自适应比例、完整主体保护及保存后的恢复。
import XCTest
@testable import Butterfly_Toolkit

@MainActor
final class WorkflowGeometryFallbackTests: XCTestCase {
    func testFiveByFourFallsBackOnlyForFaceThatCannotFitAndPersistsResult() async throws {
        let fixture = try ExecutorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.batch.outputDirectory) }
        var batch = fixture.batch
        let request = GeometryRequest(ratio: .fiveByFour, targetMargin: 0.1, angleStrategy: .manual(degrees: 0))
        batch.specimens[0].front.geometryRequest = request
        batch.specimens[0].back.geometryRequest = request
        let executor = WorkflowExecutor(services: Self.services(fixture))
        try await executor.register(batch: batch, manifestURL: fixture.manifest)
        try await executor.runPending(batchID: batch.id)

        let result = try await executor.batch(batchID: batch.id)
        let front = result.specimens[0].front, back = result.specimens[0].back
        XCTAssertEqual(front[.geometry].state, .waitingReview)
        XCTAssertNil(front[.geometry].error)
        XCTAssertEqual(front.geometryRequest.ratio, .adaptive)
        XCTAssertEqual(front.geometryRequest.targetMargin, 0.1)
        XCTAssertEqual(front.geometryRequest.angleStrategy, request.angleStrategy)
        let solution = try XCTUnwrap(front.geometrySolution)
        XCTAssertTrue(solution.isApplicable)
        XCTAssertEqual(solution.outputSize, CGSize(width: 25, height: 100))
        XCTAssertTrue(solution.sourceCropRect.contains(solution.subjectBounds))
        XCTAssertTrue(solution.reason?.contains("自适应") == true)
        XCTAssertTrue(solution.reason?.contains("留白不足") == true)
        XCTAssertEqual(front.snapshot?.contentVersion, "geometry")
        XCTAssertEqual(front.snapshot?.pixelSize, solution.outputSize)

        // 另一面只缺目标留白，仍应使用能保住完整主体的 5:4。
        XCTAssertEqual(back[.geometry].state, .waitingReview)
        XCTAssertEqual(back.geometryRequest.ratio, .fiveByFour)
        XCTAssertEqual(back.geometrySolution?.outputSize, CGSize(width: 100, height: 80))
        XCTAssertTrue(back.geometrySolution?.reason?.contains("留白不足") == true)
        XCTAssertTrue(result.activeTasks.allSatisfy { $0[.hd].state == .pending })

        let saved = try await WorkflowBatchStore().load(from: fixture.manifest)
        XCTAssertEqual(saved.specimens[0].front.geometryRequest.ratio, .adaptive)
        XCTAssertEqual(saved.specimens[0].front.geometrySolution, solution)
        XCTAssertEqual(saved.specimens[0].back.geometryRequest.ratio, .fiveByFour)
    }

    func testFallbackStillRejectsBackgroundThatCannotContainCompleteSubject() async throws {
        let fixture = try ExecutorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.batch.outputDirectory) }
        var batch = fixture.batch
        batch.specimens[0].front.geometryRequest = GeometryRequest(ratio: .fiveByFour, angleStrategy: .manual(degrees: 0))
        let executor = WorkflowExecutor(services: Self.services(fixture, invalidBackground: true))
        try await executor.register(batch: batch, manifestURL: fixture.manifest)
        try await executor.runPending(batchID: batch.id)

        let result = try await executor.batch(batchID: batch.id)
        let front = result.specimens[0].front
        XCTAssertEqual(front[.geometry].state, .failed)
        XCTAssertFalse(try XCTUnwrap(front.geometrySolution).isApplicable)
        XCTAssertEqual(front.snapshot?.contentVersion, front.id.uuidString)
        XCTAssertEqual(front.snapshot?.pixelSize, CGSize(width: 100, height: 100))
        XCTAssertEqual(front[.hd].state, .pending)
        XCTAssertEqual(result.specimens[0].back[.geometry].state, .waitingReview)
    }

    func testInterruptedFallbackReplaysPersistedSolutionWithoutReanalysis() async throws {
        let fixture = try ExecutorFixture()
        defer { try? FileManager.default.removeItem(at: fixture.batch.outputDirectory) }
        var batch = fixture.batch
        let id = batch.specimens[0].front.id
        batch.specimens[0].front.geometryRequest = GeometryRequest(ratio: .fiveByFour, angleStrategy: .manual(degrees: 0))
        var interruptedServices = Self.services(fixture)
        let manifest = fixture.manifest
        interruptedServices.apply = { _, solution in
            let saved = try await WorkflowBatchStore().load(from: manifest)
            let front = saved.specimens[0].front
            XCTAssertEqual(front.geometryRequest.ratio, .adaptive)
            XCTAssertEqual(front.geometryApplySourceVersion, id.uuidString)
            XCTAssertEqual(front.geometrySolution, solution)
            throw WorkflowBridgeError.interruptedWrite("injected")
        }
        let executor = WorkflowExecutor(services: interruptedServices)
        try await executor.register(batch: batch, manifestURL: fixture.manifest)
        try await executor.runPending(batchID: batch.id)

        let saved = try await WorkflowBatchStore().load(from: fixture.manifest)
        let pending = try XCTUnwrap(saved.specimens[0].front.geometrySolution)
        XCTAssertTrue(saved.isPaused)
        XCTAssertEqual(saved.specimens[0].front.geometryRequest.ratio, .adaptive)
        XCTAssertEqual(saved.specimens[0].front.geometryApplySourceVersion, id.uuidString)
        var services = Self.services(fixture)
        let analyze = services.analyze, apply = services.apply
        services.analyze = { roles, request in
            guard roles.snapshotVersion != id.uuidString else { throw WorkflowBridgeError.invalidImage("不得重新求解待恢复方案") }
            return try await analyze(roles, request)
        }
        services.apply = { snapshot, solution in
            if snapshot.taskID == id, solution != pending { throw WorkflowBridgeError.invalidImage("恢复方案与已保存方案不同") }
            return try await apply(snapshot, solution)
        }
        let reopened = WorkflowExecutor(services: services)
        try await reopened.register(batch: saved, manifestURL: fixture.manifest)
        try await reopened.retryTasks(batchID: batch.id, taskIDs: [id], stage: .geometry)
        try await reopened.continueAutomatic(batchID: batch.id)

        let result = try await reopened.batch(batchID: batch.id)
        XCTAssertEqual(result.specimens[0].front[.geometry].state, .waitingReview)
        XCTAssertEqual(result.specimens[0].front.geometryRequest.ratio, .adaptive)
        XCTAssertEqual(result.specimens[0].front.geometrySolution?.outputSize, CGSize(width: 25, height: 100))
        XCTAssertNil(result.specimens[0].front.geometryApplySourceVersion)
        XCTAssertEqual(result.specimens[0].front.manualAdoptionRequired, false)
    }

    // 仅替代 Photoshop 读写；比例求解和写入前的完整性校验使用真实算法。
    nonisolated private static func services(_ fixture: ExecutorFixture, invalidBackground: Bool = false) -> WorkflowExecutor.Services {
        let frontID = fixture.batch.specimens[0].front.id
        let prepare: @Sendable (RoleImages) throws -> PreparedMaskGeometry = { roles in
            let isFront = roles.snapshotVersion == frontID.uuidString
            let bounds = isFront ? CGRect(x: 40, y: 0, width: 20, height: 100) : CGRect(x: 30, y: 15, width: 40, height: 70)
            var mask = [UInt8](repeating: 0, count: 10_000)
            for y in Int(bounds.minY)..<Int(bounds.maxY) {
                for x in Int(bounds.minX)..<Int(bounds.maxX) { mask[y * 100 + x] = 255 }
            }
            var alpha = [UInt8](repeating: 255, count: 10_000)
            if invalidBackground && isFront { alpha[50 * 100 + 50] = 0 }
            return try SpecimenGeometry.prepare(input: GeometryImageInput(sourceVersion: roles.snapshotVersion,
                sourcePixelSize: roles.pixelSize, coordinateOrigin: roles.coordinateOrigin, cropViewport: roles.cropViewport),
                mask: mask, backgroundAlpha: alpha)
        }
        var services = fixture.services
        services.selectSubject = { snapshot in
            var saved = ExecutorFixture.snapshot(snapshot.taskID, snapshot.workingURL, snapshot.taskID.uuidString, roles: true)
            saved.pixelSize = CGSize(width: 100, height: 100)
            try JSONEncoder().encode(saved).write(to: saved.workingURL)
            return saved
        }
        services.analyze = { roles, request in try prepare(roles).analyze(request: request) }
        services.apply = { snapshot, solution in
            try prepare(ExecutorFixture.roles(snapshot)).validate(solution: solution)
            var saved = snapshot
            saved.contentVersion = "geometry"
            saved.pixelSize = solution.outputSize
            try JSONEncoder().encode(saved).write(to: saved.workingURL)
            return saved
        }
        return services
    }
}
