#if canImport(HealthKit)
import HealthKit

public enum HealthKitReadTypeCatalog {
    public static func objectTypes(for healthTypes: [HealthBridgeHealthType]) -> Set<HKObjectType> {
        Set(healthTypes.compactMap { objectType(for: $0.typeCode) })
    }

    public static func sampleTypes(for healthTypes: [HealthBridgeHealthType]) -> [HKSampleType] {
        healthTypes.compactMap { objectType(for: $0.typeCode) as? HKSampleType }
    }

    public static func objectTypes(forTypeCodes typeCodes: [String]) -> [HKObjectType] {
        Array(Set(typeCodes))
            .compactMap(objectType(for:))
            .sorted { $0.identifier < $1.identifier }
    }

    public static func availableTypeCodes(forTypeCodes typeCodes: [String]) -> [String] {
        typeCodes
            .filter { objectType(for: $0) != nil }
            .sorted()
    }

    public static func sampleTypes(forTypeCodes typeCodes: [String]) -> [HKSampleType] {
        objectTypes(forTypeCodes: typeCodes).compactMap { $0 as? HKSampleType }
    }

    private static func objectType(for typeCode: String) -> HKObjectType? {
        guard let entry = HealthKitTypeCatalog.entry(for: typeCode) else {
            return nil
        }
        switch entry.objectKind {
        case .quantity:
            return HealthKitQuantitySampleMapper.quantityType(for: entry)
        case .category:
            return categoryType(for: entry)
        case .workout:
            return HKObjectType.workoutType()
        }
    }

    private static func categoryType(for entry: HealthKitTypeCatalogEntry) -> HKCategoryType? {
        switch entry.typeCode {
        case "sleep_analysis":
            return HKObjectType.categoryType(forIdentifier: .sleepAnalysis)
        default:
            return nil
        }
    }
}

public enum HealthKitAuthorizationError: Error, Equatable {
    case healthDataUnavailable
    case emptyReadTypeSet
}

public final class HealthStoreAuthorizer {
    private let healthStoreProvider: () -> HKHealthStore

    public init(healthStore: HKHealthStore? = nil) {
        if let healthStore {
            healthStoreProvider = { healthStore }
        } else {
            healthStoreProvider = { HKHealthStore() }
        }
    }

    public func requestReadAuthorization(healthTypes: [HealthBridgeHealthType]) async throws {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw HealthKitAuthorizationError.healthDataUnavailable
        }
        let readTypes = HealthKitReadTypeCatalog.objectTypes(for: healthTypes)
        guard !readTypes.isEmpty else {
            throw HealthKitAuthorizationError.emptyReadTypeSet
        }
        try await healthStoreProvider().requestAuthorization(toShare: Set<HKSampleType>(), read: readTypes)
    }

    public func requestReadAuthorization(typeCodes: [String]) async throws {
        let readTypes = try readTypesForAuthorization(typeCodes: typeCodes)
        try await healthStoreProvider().requestAuthorization(toShare: Set<HKSampleType>(), read: readTypes)
    }

    public func requestStatusForReadAuthorization(typeCodes: [String]) async throws -> HKAuthorizationRequestStatus {
        let readTypes = try readTypesForAuthorization(typeCodes: typeCodes)
        return try await healthStoreProvider().statusForAuthorizationRequest(toShare: Set<HKSampleType>(), read: readTypes)
    }

    private func readTypesForAuthorization(typeCodes: [String]) throws -> Set<HKObjectType> {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw HealthKitAuthorizationError.healthDataUnavailable
        }
        let readTypes = Set(HealthKitReadTypeCatalog.objectTypes(forTypeCodes: typeCodes))
        guard !readTypes.isEmpty else {
            throw HealthKitAuthorizationError.emptyReadTypeSet
        }
        return readTypes
    }
}

@MainActor
public final class HealthKitBackgroundDeliveryCoordinator {
    private let healthDataAvailable: () -> Bool
    private let executeQuery: (HKQuery) -> Void
    private let stopQuery: (HKQuery) -> Void
    private let enableDelivery: (HKSampleType, @escaping @Sendable (Bool, Error?) -> Void) -> Void
    private let disableDelivery: (HKSampleType) -> Void
    typealias ObserverDelivery = @MainActor @Sendable (
        String, UUID, Date, TimeInterval, Bool, BackgroundObserverAcknowledgement
    ) async -> Void
    #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
    private(set) var deliverForTesting: ObserverDelivery?
    private(set) var willDeliverForTesting: (@Sendable (UUID, TimeInterval, BackgroundObserverAcknowledgement) -> BackgroundObserverAcknowledgement)?
    #endif
    private var activeObserverQueries: [HKObserverQuery] = []
    private var callbackGeneration: UInt64 = 0
    private var enabledOrEnabling = Set<String>()
    private var registrationTypes: [String: HKSampleType] = [:]
    private var registrationHandler: @MainActor (String, Bool) -> Void = { _, _ in }
    private var isCurrent: @MainActor () -> Bool = { false }

    public init(
        healthStore: HKHealthStore = HKHealthStore(),
        healthDataAvailable: @escaping () -> Bool = { HKHealthStore.isHealthDataAvailable() },
        executeQuery: ((HKQuery) -> Void)? = nil,
        stopQuery: ((HKQuery) -> Void)? = nil,
        enableDelivery: ((HKSampleType, @escaping @Sendable (Bool, Error?) -> Void) -> Void)? = nil,
        disableDelivery: ((HKSampleType) -> Void)? = nil
    ) {
        self.healthDataAvailable = healthDataAvailable
        self.executeQuery = executeQuery ?? { healthStore.execute($0) }
        self.stopQuery = stopQuery ?? { healthStore.stop($0) }
        self.enableDelivery = enableDelivery ?? { sampleType, completion in
            healthStore.enableBackgroundDelivery(for: sampleType, frequency: .immediate, withCompletion: completion)
        }
        self.disableDelivery = disableDelivery ?? { sampleType in
            healthStore.disableBackgroundDelivery(for: sampleType) { _, _ in }
        }
    }

    public var activeObserverCount: Int {
        activeObserverQueries.count
    }

    public func start(
        healthTypes: [HealthBridgeHealthType] = HealthBridgeBackgroundSync.observedHealthTypes,
        registrationHandler: @escaping @MainActor (_ typeCode: String, _ succeeded: Bool) -> Void = { _, _ in },
        observerEntryHandler: @escaping @Sendable (_ typeCode: String, _ runID: UUID) -> Void = { _, _ in },
        willDeliver: @escaping @Sendable (UUID, TimeInterval, BackgroundObserverAcknowledgement) -> BackgroundObserverAcknowledgement = { _, _, completion in completion },
        isCurrent: @escaping @MainActor () -> Bool,
        observerAdmissionHandler: @escaping @MainActor (_ typeCode: String, _ runID: UUID, _ enteredAt: TimeInterval, _ completion: BackgroundObserverAcknowledgement) async -> AutomaticSyncObserverEventAdmission,
        observerCompletionHandler: @escaping @MainActor (AutomaticSyncDiagnosticDraft, TimeInterval) -> Void = { _, _ in },
        eventHandler: @escaping @MainActor (_ typeCode: String, _ runID: UUID) async -> AutomaticSyncDiagnosticDraft?
    ) {
        callbackGeneration &+= 1
        let expectedCallbackGeneration = callbackGeneration
        self.registrationHandler = registrationHandler
        self.isCurrent = isCurrent
        enabledOrEnabling.removeAll()
        registrationTypes = [:]
        stopActiveObserverQueries()
        guard healthDataAvailable(), isCurrent() else { return }

        let deliver: ObserverDelivery = { [weak self] type, runID, startedAt, enteredAt, failed, completion in
            guard let self, self.callbackGeneration == expectedCallbackGeneration,
                  self.isCurrent() else {
                completion.call()
                return
            }
            defer {
                if self.callbackGeneration == expectedCallbackGeneration && self.isCurrent() {
                    observerEntryHandler(type, runID)
                }
            }
            await AutomaticSyncObserverEventLifecycle.process(
                startedAt: startedAt,
                admissionHandler: {
                    await observerAdmissionHandler(type, runID, enteredAt, completion)
                },
                eventHandler: {
                    guard self.callbackGeneration == expectedCallbackGeneration, self.isCurrent() else { return nil }
                    let result = await eventHandler(type, runID)
                    guard failed else { return result }
                    let diagnostic = AutomaticSyncDiagnosticDraft(
                        observerFailureLane: BackgroundRecoveryLane(typeCode: type),
                        runID: runID,
                        completionLatency: Date().timeIntervalSince(startedAt),
                        durableState: .available
                    )
                    diagnostic.noteCompletion(.deferred)
                    return diagnostic
                },
                acknowledge: completion.call,
                persistDiagnostic: { draft, latency in
                    guard self.callbackGeneration == expectedCallbackGeneration, self.isCurrent() else { return }
                    observerCompletionHandler(draft, latency)
                }
            )
        }
        #if HEALTH_BRIDGE_ISOLATED_APP_TEST_HOST
        deliverForTesting = deliver
        willDeliverForTesting = willDeliver
        #endif

        for healthType in healthTypes {
            guard let sampleType = HealthKitReadTypeCatalog.sampleTypes(for: [healthType]).first else {
                continue
            }
            registrationTypes[healthType.typeCode] = sampleType
            let observer = HKObserverQuery(sampleType: sampleType, predicate: nil) { _, completionHandler, error in
                let enteredAt = ProcessInfo.processInfo.systemUptime
                let startedAt = Date()
                let runID = UUID()
                let failed = error != nil
                let completion = willDeliver(runID, enteredAt, BackgroundObserverAcknowledgement(completionHandler))
                Task { @MainActor in
                    await deliver(healthType.typeCode, runID, startedAt, enteredAt, failed, completion)
                }
            }
            executeQuery(observer)
            activeObserverQueries.append(observer)
        }
        reconcileRegistrations()
    }

    public func reconcileRegistrations() {
        guard isCurrent() else { return }
        let expectedGeneration = callbackGeneration
        for (typeCode, sampleType) in registrationTypes where enabledOrEnabling.insert(typeCode).inserted {
            enableDelivery(sampleType) { [weak self] succeeded, error in
                let enabled = succeeded && error == nil
                Task { @MainActor [weak self] in
                    guard let self, self.callbackGeneration == expectedGeneration else { return }
                    guard self.isCurrent() else {
                        self.enabledOrEnabling.remove(typeCode)
                        return
                    }
                    if !enabled { self.enabledOrEnabling.remove(typeCode) }
                    self.registrationHandler(typeCode, enabled)
                }
            }
        }
    }

    public func stop(
        healthTypes: [HealthBridgeHealthType] = HealthBridgeBackgroundSync.observedHealthTypes
    ) {
        callbackGeneration &+= 1
        isCurrent = { false }
        enabledOrEnabling.removeAll()
        registrationTypes = [:]
        guard healthDataAvailable() else {
            activeObserverQueries.removeAll()
            return
        }
        stopActiveObserverQueries()

        let sampleTypes = HealthKitReadTypeCatalog.sampleTypes(for: healthTypes)
        for sampleType in sampleTypes {
            disableDelivery(sampleType)
        }
    }

    private func stopActiveObserverQueries() {
        for query in activeObserverQueries {
            stopQuery(query)
        }
        activeObserverQueries.removeAll()
    }
}
#endif
