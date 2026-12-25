import Foundation

public enum SwitchTrigger: Equatable, Hashable, Sendable {
    case manual
    case auto(viewScope: String)
}

public enum SwitchRejectionReason: Error, Equatable, Hashable, Sendable {
    case groupUnavailable
    case readOnlyGroup
    case alreadyCurrent(nodeName: String)
    case switchInProgress(groupName: String, activeTargetNode: String)
    case pendingAutoSwitchReconciliation(groupName: String, targetNode: String)
    case guardInactive
}

public enum NodeSwitchOutcome: Equatable, Sendable {
    case rejected(SwitchRejectionReason)
    case staleGeneration
    case writeFailed(errorDescription: String)
    case confirmed(snapshot: ProxiesSnapshot, targetNode: String, fetchSequence: UInt64)
    case readBackMismatch(snapshot: ProxiesSnapshot, expectedNode: String, actualNode: String?, fetchSequence: UInt64)
    case readBackFailed(targetNode: String, errorDescription: String, writeCompletedSequence: UInt64)
}

public struct InFlightNodeSwitch: Equatable, Hashable, Sendable {
    public let groupName: String
    public let targetNode: String
    public let trigger: SwitchTrigger
    public let connectionGeneration: UInt64
    public let token: UInt64

    public init(
        groupName: String,
        targetNode: String,
        trigger: SwitchTrigger,
        connectionGeneration: UInt64,
        token: UInt64
    ) {
        self.groupName = groupName
        self.targetNode = targetNode
        self.trigger = trigger
        self.connectionGeneration = connectionGeneration
        self.token = token
    }
}

public struct PendingAutoSwitch: Equatable, Hashable, Sendable {
    public let groupName: String
    public let fromNode: String
    public let targetNode: String
    public let viewScope: String
    public let connectionGeneration: UInt64
    public let initiatedAt: Date
    public let writeCompletedSequence: UInt64

    public init(
        groupName: String,
        fromNode: String,
        targetNode: String,
        viewScope: String,
        connectionGeneration: UInt64,
        initiatedAt: Date,
        writeCompletedSequence: UInt64 = 0
    ) {
        self.groupName = groupName
        self.fromNode = fromNode
        self.targetNode = targetNode
        self.viewScope = viewScope
        self.connectionGeneration = connectionGeneration
        self.initiatedAt = initiatedAt
        self.writeCompletedSequence = writeCompletedSequence
    }
}

public enum PendingAutoSwitchResolution: Equatable, Hashable, Sendable {
    case confirmedRecordCooldown(PendingAutoSwitch)
    case notAppliedResetStreak(PendingAutoSwitch, actualNode: String?)
    case discarded(PendingAutoSwitch)
}

public struct NodeSwitchStateMachine: Sendable {
    public private(set) var inFlightByGroup: [String: InFlightNodeSwitch] = [:]
    public private(set) var pendingAutoSwitchByGroup: [String: PendingAutoSwitch] = [:]
    public private(set) var logicalSequence: UInt64 = 0
    public private(set) var lastAppliedFetchSequence: UInt64 = 0
    public private(set) var lastWriteCompletedSequenceByGroup: [String: UInt64] = [:]
    public private(set) var lastConfirmedSequenceByGroup: [String: UInt64] = [:]
    public private(set) var lastDeletedSequenceByGroup: [String: UInt64] = [:]
    private var nextToken: UInt64 = 0

    public init() {}

    public mutating func allocateFetchSequence() -> UInt64 {
        logicalSequence &+= 1
        return logicalSequence
    }

    public mutating func markGroupWriteCompleted(groupName: String) -> UInt64 {
        logicalSequence &+= 1
        lastWriteCompletedSequenceByGroup[groupName] = logicalSequence
        return logicalSequence
    }

    public func lastWriteCompletedSequence(forGroup groupName: String) -> UInt64 {
        lastWriteCompletedSequenceByGroup[groupName] ?? 0
    }

    public var switchingNodeByGroup: [String: String] {
        var map: [String: String] = [:]
        map.reserveCapacity(inFlightByGroup.count)
        for (groupName, flight) in inFlightByGroup {
            map[groupName] = flight.targetNode
        }
        return map
    }

    public func isSwitching(group: String) -> Bool {
        inFlightByGroup[group] != nil
    }

    public func hasPendingAutoSwitch(forGroup group: String) -> Bool {
        pendingAutoSwitchByGroup[group] != nil
    }

    public mutating func beginSwitch(
        groupName: String,
        targetNode: String,
        currentSnapshot: ProxiesSnapshot?,
        trigger: SwitchTrigger,
        connectionGeneration: UInt64
    ) -> Result<InFlightNodeSwitch, SwitchRejectionReason> {
        guard let group = currentSnapshot?.groups[groupName] else {
            return .failure(.groupUnavailable)
        }
        guard group.isSelector else {
            return .failure(.readOnlyGroup)
        }
        if let active = inFlightByGroup[groupName] {
            return .failure(.switchInProgress(groupName: groupName, activeTargetNode: active.targetNode))
        }
        if case .auto = trigger, let pending = pendingAutoSwitchByGroup[groupName] {
            return .failure(.pendingAutoSwitchReconciliation(groupName: groupName, targetNode: pending.targetNode))
        }
        guard group.now != targetNode else {
            return .failure(.alreadyCurrent(nodeName: targetNode))
        }

        if trigger == .manual {
            pendingAutoSwitchByGroup.removeValue(forKey: groupName)
        }

        nextToken &+= 1
        let flight = InFlightNodeSwitch(
            groupName: groupName,
            targetNode: targetNode,
            trigger: trigger,
            connectionGeneration: connectionGeneration,
            token: nextToken
        )
        inFlightByGroup[groupName] = flight
        return .success(flight)
    }

    public mutating func finishSwitch(_ flight: InFlightNodeSwitch) {
        if inFlightByGroup[flight.groupName]?.token == flight.token {
            inFlightByGroup.removeValue(forKey: flight.groupName)
        }
    }

    public mutating func recordPendingAutoSwitch(
        groupName: String,
        fromNode: String,
        targetNode: String,
        viewScope: String,
        connectionGeneration: UInt64,
        at now: Date,
        writeCompletedSequence: UInt64 = 0
    ) {
        pendingAutoSwitchByGroup[groupName] = PendingAutoSwitch(
            groupName: groupName,
            fromNode: fromNode,
            targetNode: targetNode,
            viewScope: viewScope,
            connectionGeneration: connectionGeneration,
            initiatedAt: now,
            writeCompletedSequence: writeCompletedSequence
        )
    }

    public mutating func clearPendingAutoSwitch(forGroup groupName: String) {
        pendingAutoSwitchByGroup.removeValue(forKey: groupName)
    }

    public mutating func invalidateForGenerationChange(newGeneration: UInt64) {
        inFlightByGroup = inFlightByGroup.filter { $0.value.connectionGeneration == newGeneration }
        pendingAutoSwitchByGroup = pendingAutoSwitchByGroup.filter { $0.value.connectionGeneration == newGeneration }
        lastWriteCompletedSequenceByGroup.removeAll()
        lastConfirmedSequenceByGroup.removeAll()
        lastDeletedSequenceByGroup.removeAll()
        lastAppliedFetchSequence = logicalSequence
    }

    public mutating func mergeFreshSnapshot(
        _ incoming: ProxiesSnapshot,
        fetchSequence: UInt64,
        current: ProxiesSnapshot?
    ) -> ProxiesSnapshot {
        guard let current else {
            lastAppliedFetchSequence = max(lastAppliedFetchSequence, fetchSequence)
            for groupName in incoming.groups.keys {
                lastConfirmedSequenceByGroup[groupName] = max(
                    lastConfirmedSequenceByGroup[groupName] ?? 0,
                    fetchSequence
                )
                lastDeletedSequenceByGroup.removeValue(forKey: groupName)
            }
            return incoming
        }

        if fetchSequence >= lastAppliedFetchSequence {
            var mergedGroups = incoming.groups
            for (groupName, existingGroup) in current.groups {
                if let confirmedSeq = lastConfirmedSequenceByGroup[groupName], confirmedSeq > fetchSequence {
                    mergedGroups[groupName] = existingGroup
                } else if let writeSeq = lastWriteCompletedSequenceByGroup[groupName],
                          writeSeq > fetchSequence,
                          mergedGroups[groupName]?.now != existingGroup.now {
                    mergedGroups[groupName] = existingGroup
                }
            }
            lastAppliedFetchSequence = fetchSequence
            for groupName in mergedGroups.keys {
                if (lastConfirmedSequenceByGroup[groupName] ?? 0) < fetchSequence,
                   (lastWriteCompletedSequenceByGroup[groupName] ?? 0) <= fetchSequence {
                    lastConfirmedSequenceByGroup[groupName] = fetchSequence
                    if (lastDeletedSequenceByGroup[groupName] ?? 0) < fetchSequence {
                        lastDeletedSequenceByGroup.removeValue(forKey: groupName)
                    }
                }
            }
            for groupName in current.groups.keys where mergedGroups[groupName] == nil {
                lastDeletedSequenceByGroup[groupName] = max(
                    lastDeletedSequenceByGroup[groupName] ?? 0,
                    fetchSequence
                )
                lastConfirmedSequenceByGroup[groupName] = max(
                    lastConfirmedSequenceByGroup[groupName] ?? 0,
                    fetchSequence
                )
            }
            return ProxiesSnapshot(nodes: incoming.nodes, groups: mergedGroups)
        } else {
            var mergedGroups = current.groups
            for (groupName, incomingGroup) in incoming.groups {
                guard mergedGroups[groupName] != nil else { continue }
                if fetchSequence > (lastDeletedSequenceByGroup[groupName] ?? 0),
                   (lastConfirmedSequenceByGroup[groupName] ?? 0) < fetchSequence,
                   (lastWriteCompletedSequenceByGroup[groupName] ?? 0) <= fetchSequence {
                    mergedGroups[groupName] = incomingGroup
                    lastConfirmedSequenceByGroup[groupName] = fetchSequence
                }
            }
            return ProxiesSnapshot(nodes: current.nodes, groups: mergedGroups)
        }
    }

    public mutating func reconcilePendingAutoSwitches(
        with snapshot: ProxiesSnapshot,
        fetchSequence: UInt64 = UInt64.max,
        connectionGeneration: UInt64,
        maxPendingAgeSeconds: TimeInterval,
        at now: Date = Date()
    ) -> [PendingAutoSwitchResolution] {
        var resolutions: [PendingAutoSwitchResolution] = []
        let keys = pendingAutoSwitchByGroup.keys.sorted()

        for groupName in keys {
            if inFlightByGroup[groupName] != nil {
                continue
            }
            guard let pending = pendingAutoSwitchByGroup[groupName] else {
                continue
            }
            if pending.connectionGeneration == connectionGeneration,
               fetchSequence <= pending.writeCompletedSequence {
                continue
            }
            pendingAutoSwitchByGroup.removeValue(forKey: groupName)

            if pending.connectionGeneration != connectionGeneration {
                resolutions.append(.discarded(pending))
                continue
            }

            if maxPendingAgeSeconds > 0 {
                let age = now.timeIntervalSince(pending.initiatedAt)
                if age < 0 || age >= maxPendingAgeSeconds {
                    resolutions.append(.discarded(pending))
                    continue
                }
            }

            guard let group = snapshot.groups[pending.groupName], group.isSelector else {
                resolutions.append(.discarded(pending))
                continue
            }

            if group.now == pending.targetNode {
                resolutions.append(.confirmedRecordCooldown(pending))
            } else {
                resolutions.append(.notAppliedResetStreak(pending, actualNode: group.now))
            }
        }

        return resolutions
    }
}

public enum NodeSwitchExecutor {
    public static func performWriteAndReadBack(
        client: any MihomoAPI,
        groupName: String,
        targetNode: String,
        isGenerationCurrent: @Sendable () async -> Bool,
        onWriteSucceeded: @Sendable () async -> UInt64 = { 0 },
        allocateFetchSequence: @Sendable () async -> UInt64 = { 0 }
    ) async -> NodeSwitchOutcome {
        do {
            try await client.selectProxy(group: groupName, proxyName: targetNode)
        } catch {
            guard await isGenerationCurrent() else {
                return .staleGeneration
            }
            return .writeFailed(errorDescription: error.localizedDescription)
        }

        guard await isGenerationCurrent() else {
            return .staleGeneration
        }

        let writeSeq = await onWriteSucceeded()
        let fetchSeq = await allocateFetchSequence()

        do {
            let snapshot = try await client.fetchProxies()
            guard await isGenerationCurrent() else {
                return .staleGeneration
            }
            if snapshot.groups[groupName]?.now == targetNode {
                return .confirmed(snapshot: snapshot, targetNode: targetNode, fetchSequence: fetchSeq)
            }
            return .readBackMismatch(
                snapshot: snapshot,
                expectedNode: targetNode,
                actualNode: snapshot.groups[groupName]?.now,
                fetchSequence: fetchSeq
            )
        } catch {
            guard await isGenerationCurrent() else {
                return .staleGeneration
            }
            return .readBackFailed(
                targetNode: targetNode,
                errorDescription: error.localizedDescription,
                writeCompletedSequence: writeSeq
            )
        }
    }
}
