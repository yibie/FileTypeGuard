import XCTest
@testable import FileTypeGuard

final class ProtectionEngineTests: XCTestCase {
    @MainActor
    private final class Fixture {
        var configuration = ConfigurationManager.Configuration()
        var events: [LogEntry.EventType] = []
        let service = FakeService()
        let rule = ProtectionRule(
            fileType: FileType(uti: "com.adobe.pdf", extensions: [".pdf"]),
            expectedApplication: Application(bundleID: "test.chrome", name: "Browser", path: "/test")
        )

        init() { configuration.protectedTypes = [rule] }

        func makeEngine(defaults: UserDefaults? = nil, delays: [UInt64] = []) -> ProtectionEngine {
            ProtectionEngine(service: service, loadConfiguration: { self.configuration },
                             log: { self.events.append($0.eventType) },
                             defaults: defaults, verificationDelays: delays)
        }
    }

    private final class FakeService: AssociationService {
        let pdf = AssociationTarget.file("com.adobe.pdf")
        var handlers: [AssociationTarget: String] = [.file("com.adobe.pdf"): "test.preview"]
        private(set) var requests: [AssociationTarget] = []
        private var response: CheckedContinuation<Void, Error>?

        func preferredFileType(for fileExtension: String) -> String? {
            fileExtension == ".pdf" ? pdf.identifier : nil
        }

        func currentHandler(for target: AssociationTarget) throws -> String? { handlers[target] }

        @MainActor
        func changeHandler(for target: AssociationTarget, to bundleID: String) async throws {
            requests.append(target)
            try await withCheckedThrowingContinuation { response = $0 }
        }

        func finish(error: Error? = nil) {
            let current = response
            response = nil
            if let error { current?.resume(throwing: error) }
            else { current?.resume() }
        }
    }

    @MainActor
    func testSavingPDFAndPollingShareOneRequestAndDenialSurvivesRestart() async {
        let suite = "ProtectionEngineTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture()
        var engine = fixture.makeEngine(defaults: defaults)
        engine.applySavedRule(fixture.rule)
        await drainTasks()
        for _ in 0..<30 {
            engine.applySavedRule(fixture.rule)
            engine.validateAllRules()
        }
        XCTAssertEqual(fixture.service.requests, [fixture.service.pdf])
        fixture.service.finish(error: CocoaError(.userCancelled))
        await drainTasks()

        engine = fixture.makeEngine(defaults: defaults)
        for _ in 0..<30 { engine.validateAllRules() }
        await drainTasks()
        XCTAssertEqual(fixture.service.requests, [fixture.service.pdf])
        XCTAssertEqual(fixture.events.filter { $0 == .restoreFailed }.count, 1)
    }

    @MainActor
    func testReadbackOnlyWaitsForDefaultApplicationToUpdate() async {
        let fixture = Fixture()
        let engine = fixture.makeEngine(delays: [20_000_000, 20_000_000])
        engine.validateAllRules()
        await drainTasks()
        fixture.service.finish()
        await drainTasks()
        fixture.service.handlers[fixture.service.pdf] = "test.chrome"
        try? await Task.sleep(nanoseconds: 70_000_000)
        XCTAssertEqual(fixture.service.requests, [fixture.service.pdf])
        XCTAssertEqual(fixture.events, [.detected, .restored])
    }

    @MainActor
    func testAutoRecoveryOffStillAllowsOneExplicitSave() async {
        let fixture = Fixture()
        fixture.configuration.preferences.autoRecoveryEnabled = false
        let engine = fixture.makeEngine()
        engine.validateAllRules()
        await drainTasks()
        XCTAssertTrue(fixture.service.requests.isEmpty)
        engine.applySavedRule(fixture.rule)
        await drainTasks()
        XCTAssertEqual(fixture.service.requests, [fixture.service.pdf])
        fixture.service.finish(error: CocoaError(.userCancelled))
        await drainTasks()
    }

    @MainActor
    func testDroppingQueuedBackgroundWriteWhenRuleIsRemoved() async {
        let fixture = Fixture()
        let engine = fixture.makeEngine()
        engine.validateAllRules()
        fixture.configuration.protectedTypes.removeAll()
        await drainTasks()
        XCTAssertTrue(fixture.service.requests.isEmpty)
    }

    @MainActor
    func testDroppingQueuedBackgroundWriteWhenMonitoringStops() async {
        let fixture = Fixture()
        let engine = fixture.makeEngine()
        engine.validateAllRules()
        engine.cancelScheduledScan()
        await drainTasks()
        XCTAssertTrue(fixture.service.requests.isEmpty)
    }

    @MainActor
    func testDroppingQueuedBackgroundWriteWhenRecoveryTurnsOff() async {
        let fixture = Fixture()
        let engine = fixture.makeEngine()
        engine.validateAllRules()
        fixture.configuration.preferences.autoRecoveryEnabled = false
        await drainTasks()
        XCTAssertTrue(fixture.service.requests.isEmpty)
    }

    @MainActor
    func testURLSchemeSaveWaitsForExistingFileAuthorization() async {
        let fixture = Fixture()
        let engine = fixture.makeEngine()
        let schemeRule = ProtectionRule(
            urlScheme: URLScheme(scheme: "example-test", displayName: "Example"),
            expectedApplication: fixture.rule.expectedApplication
        )
        engine.applySavedRule(fixture.rule)
        await drainTasks()

        fixture.configuration.protectedTypes.append(schemeRule)
        engine.applySavedRule(schemeRule)
        await drainTasks()
        XCTAssertEqual(fixture.service.requests, [fixture.service.pdf])

        fixture.service.handlers[fixture.service.pdf] = "test.chrome"
        fixture.service.finish()
        await drainTasks()
        XCTAssertEqual(fixture.service.requests, [fixture.service.pdf, .scheme("example-test")])

        fixture.service.handlers[.scheme("example-test")] = "test.chrome"
        fixture.service.finish()
        await drainTasks()
        XCTAssertEqual(fixture.events.filter { $0 == .restored }.count, 2)
    }

    @MainActor
    func testAlreadyMatchingPDFDoesNotWrite() async {
        let fixture = Fixture()
        fixture.service.handlers[fixture.service.pdf] = "test.chrome"
        let engine = fixture.makeEngine()
        engine.applySavedRule(fixture.rule)
        await drainTasks()
        XCTAssertTrue(fixture.service.requests.isEmpty)
        XCTAssertTrue(fixture.events.isEmpty)
    }

    @MainActor
    private func drainTasks() async {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}
