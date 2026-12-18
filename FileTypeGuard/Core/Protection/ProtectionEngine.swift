import Foundation

enum AssociationTarget: Hashable {
    case file(String)
    case scheme(String)

    var identifier: String {
        switch self {
        case .file(let value), .scheme(let value): return value
        }
    }

    var storageKey: String {
        switch self {
        case .file: return "file:" + identifier
        case .scheme: return "scheme:" + identifier
        }
    }
}

protocol AssociationService {
    func preferredFileType(for fileExtension: String) -> String?
    func currentHandler(for target: AssociationTarget) throws -> String?
    @MainActor func changeHandler(for target: AssociationTarget, to bundleID: String) async throws
}

/// Coordinates explicit changes and background recovery through the same authorization request.
@MainActor
final class ProtectionEngine {
    private typealias Configuration = ConfigurationManager.Configuration
    private let service: AssociationService
    private let loadConfiguration: () -> Configuration
    private let log: (LogEntry) -> Void
    private let defaults: UserDefaults?
    private let verificationDelays: [UInt64]
    private static let pendingKey = "FileTypeGuard.unconfirmedAssociations.v1"

    private struct Change: Hashable {
        let target: AssociationTarget
        let expected: String
        let previous: String?
    }

    private var requestInFlight: Change?
    private var monitoringGeneration = 0
    private var pendingExplicitRules: [ProtectionRule] = []
    private var observedChanges: [Change: Date] = [:]
    private var retryAfterSuccess: [AssociationTarget: Date] = [:]
    private var scheduledScan: Task<Void, Never>?
    // Persist before requesting authorization. A restart must not resubmit an unresolved request.
    private var unconfirmed: [String: String] {
        didSet { defaults?.set(unconfirmed, forKey: Self.pendingKey) }
    }

    var onRecoverySuccess: ((String, String, String) -> Void)?
    var onRecoveryFailure: ((String, Error) -> Void)?

    init(
        service: AssociationService = LaunchServicesManager.shared,
        loadConfiguration: @escaping () -> ConfigurationManager.Configuration = { ConfigurationManager.shared.loadConfiguration() },
        log: @escaping (LogEntry) -> Void = { EventLogger.shared.log($0) },
        defaults: UserDefaults? = .standard,
        verificationDelays: [UInt64] = [500_000_000, 1_500_000_000]
    ) {
        self.service = service
        self.loadConfiguration = loadConfiguration
        self.log = log
        self.defaults = defaults
        self.verificationDelays = verificationDelays
        self.unconfirmed = defaults?.dictionary(forKey: Self.pendingKey) as? [String: String] ?? [:]
    }

    func applySavedRule(_ rule: ProtectionRule) {
        if let active = requestInFlight, active.expected.caseInsensitiveCompare(rule.expectedApplication.bundleID) == .orderedSame,
           associationTargets(for: rule).contains(active.target) {
            return
        }
        pendingExplicitRules.removeAll { $0.id == rule.id }
        pendingExplicitRules.append(rule)
        validateAllRules()
    }

    func cancelScheduledScan() {
        monitoringGeneration += 1
        scheduledScan?.cancel()
        scheduledScan = nil
        observedChanges.removeAll()
    }

    func validateAllRules() {
        guard requestInFlight == nil else { return }

        let config = loadConfiguration()
        let preferences = config.preferences
        let enabled = config.protectedTypes.filter(\.isEnabled)
        pendingExplicitRules.removeAll { !enabled.contains($0) }
        let explicitIDs = Set(pendingExplicitRules.map(\.id))
        let plans = enabled.map { ($0, associationTargets(for: $0)) }
        var expectedHandlers: [AssociationTarget: Set<String>] = [:]
        for (rule, targets) in plans {
            for target in targets {
                expectedHandlers[target, default: []].insert(rule.expectedApplication.bundleID.lowercased())
            }
        }

        let now = Date()
        var earliestCheck: Date?
        var changes: [Change: Date] = [:]
        var next: (change: Change, rule: ProtectionRule, explicit: Bool)?
        for (rule, targets) in plans {
            let explicit = explicitIDs.contains(rule.id)
            guard explicit || preferences.monitoringEnabled else { continue }

            let bundleID = rule.expectedApplication.bundleID
            for target in targets where expectedHandlers[target]?.count == 1 {
                let current: String?
                do {
                    current = try service.currentHandler(for: target)
                } catch {
                    continue
                }
                if current?.caseInsensitiveCompare(bundleID) == .orderedSame {
                    if unconfirmed[target.storageKey] != nil {
                        unconfirmed.removeValue(forKey: target.storageKey)
                    }
                    continue
                }

                let change = Change(target: target, expected: bundleID, previous: current)
                let observedAt = observedChanges[change] ?? changes[change] ?? now
                if observedChanges[change] == nil && changes[change] == nil {
                    record(.detected, change, rule)
                }
                changes[change] = observedAt
                let canRecover = preferences.monitoringEnabled && preferences.autoRecoveryEnabled
                    && preferences.recoveryStrategy != .askUser
                guard explicit || canRecover else { continue }

                // A failed or cancelled request is retried only after explicit user action or
                // after an independently observed return to the desired handler.
                guard explicit || unconfirmed[target.storageKey] != bundleID.lowercased() else { continue }
                let delay = explicit ? 0 : preferences.recoveryStrategy.delaySeconds
                let readyAt = max(observedAt.addingTimeInterval(delay),
                                  explicit ? .distantPast : retryAfterSuccess[target] ?? .distantPast)
                if readyAt > now {
                    earliestCheck = min(earliestCheck ?? readyAt, readyAt)
                } else if next == nil || (explicit && next?.explicit == false) {
                    next = (change, rule, explicit)
                }
            }
        }

        observedChanges = changes
        scheduledScan?.cancel()
        scheduledScan = nil
        // A save authorizes one system write. Remaining extensions follow normal monitoring policy.
        if let (change, rule, explicit) = next {
            pendingExplicitRules.removeAll { $0.id == rule.id }
            request(change, for: rule, explicit: explicit)
        } else {
            pendingExplicitRules.removeAll()
            if let earliestCheck {
                let delay = max(0, earliestCheck.timeIntervalSinceNow)
                scheduledScan = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    self?.validateAllRules()
                }
            }
        }
    }

    private func associationTargets(for rule: ProtectionRule) -> [AssociationTarget] {
        switch rule.target {
        case .urlScheme(let scheme):
            return [.scheme(scheme.scheme.lowercased())]
        case .fileType(let file):
            guard !file.extensions.isEmpty else { return [.file(file.uti)] }
            var seen = Set<String>()
            return file.extensions.compactMap {
                guard let uti = service.preferredFileType(for: $0.lowercased()),
                      seen.insert(uti).inserted else { return nil }
                return .file(uti)
            }
        }
    }

    private func request(_ change: Change, for rule: ProtectionRule, explicit: Bool) {
        requestInFlight = change
        let generation = monitoringGeneration
        Task {
            defer {
                requestInFlight = nil
                if !pendingExplicitRules.isEmpty { validateAllRules() }
            }

            // Settings or the rule may have changed before this task got its turn.
            let currentConfig = loadConfiguration()
            guard currentConfig.protectedTypes.contains(rule) else { return }
            if !explicit {
                let preferences = currentConfig.preferences
                guard generation == monitoringGeneration, preferences.monitoringEnabled,
                      preferences.autoRecoveryEnabled, preferences.recoveryStrategy != .askUser else { return }
            }
            do {
                if try matches(change) { return }
                unconfirmed[change.target.storageKey] = change.expected.lowercased()
                try await service.changeHandler(for: change.target, to: change.expected)

                var verified = try matches(change)
                for delay in verificationDelays where !verified {
                    try await Task.sleep(nanoseconds: delay)
                    verified = try matches(change)
                }
                guard verified else { throw VerificationError() }

                unconfirmed.removeValue(forKey: change.target.storageKey)
                retryAfterSuccess[change.target] = Date().addingTimeInterval(60)
                observedChanges.removeValue(forKey: change)
                record(.restored, change, rule)
                onRecoverySuccess?(rule.target.lookupKey, change.previous ?? "unknown", change.expected)
            } catch {
                record(.restoreFailed, change, rule, error: error)
                onRecoveryFailure?(rule.target.lookupKey, error)
            }
        }
    }

    private func matches(_ change: Change) throws -> Bool {
        try service.currentHandler(for: change.target)?.caseInsensitiveCompare(change.expected) == .orderedSame
    }

    private struct VerificationError: LocalizedError {
        var errorDescription: String? {
            String(localized: "The default application could not be verified.")
        }
    }

    private func record(_ type: LogEntry.EventType, _ change: Change, _ rule: ProtectionRule, error: Error? = nil) {
        log(LogEntry(
            eventType: type,
            fileType: change.target.identifier,
            fileTypeName: rule.target.displayName,
            fromApp: change.previous,
            fromAppName: change.previous.flatMap { Application.from(bundleID: $0)?.name },
            toApp: change.expected,
            toAppName: rule.expectedApplication.name,
            status: type == .detected ? .pending : (error == nil ? .success : .failed),
            errorMessage: error?.localizedDescription
        ))
    }
}
