import Foundation

public final class SettingsStore: @unchecked Sendable {
    private enum Keys {
        static let controllerOverride = "clashpulse.controllerOverride"
        static let probeProfiles = "clashpulse.probeProfiles"
        static let starredNodes = "clashpulse.starredNodes"
        static let selectedGroupName = "clashpulse.selectedGroupName"
        static let failoverSettings = "clashpulse.failoverSettings"
        static let groupFailoverPolicies = "clashpulse.groupFailoverPolicies"
        static let probeIntervalSeconds = "clashpulse.probeIntervalSeconds"
    }

    private let defaults: UserDefaults
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(suiteName: String? = nil) {
        if let suiteName, let suiteDefaults = UserDefaults(suiteName: suiteName) {
            self.defaults = suiteDefaults
        } else {
            self.defaults = .standard
        }
    }

    public init(userDefaults: UserDefaults) {
        self.defaults = userDefaults
    }

    public var controllerOverride: ControllerOverride {
        get {
            lock.withLock {
                readCodable(ControllerOverride.self, forKey: Keys.controllerOverride)
                    ?? ControllerOverride(mode: .auto)
            }
        }
        set {
            lock.withLock {
                writeCodable(newValue, forKey: Keys.controllerOverride)
            }
        }
    }

    public var probeProfiles: [ProbeProfile] {
        get {
            lock.withLock {
                readCodable([ProbeProfile].self, forKey: Keys.probeProfiles)
                    ?? ProbeProfile.defaultPresets
            }
        }
        set {
            lock.withLock {
                writeCodable(newValue, forKey: Keys.probeProfiles)
            }
        }
    }

    public var starredNodes: Set<String> {
        get {
            lock.withLock {
                guard let array = defaults.array(forKey: Keys.starredNodes) as? [String] else {
                    return []
                }
                return Set(array)
            }
        }
        set {
            lock.withLock {
                defaults.set(newValue.sorted(), forKey: Keys.starredNodes)
            }
        }
    }

    public var selectedGroupName: String? {
        get {
            lock.withLock {
                defaults.string(forKey: Keys.selectedGroupName)
            }
        }
        set {
            lock.withLock {
                if let newValue {
                    defaults.set(newValue, forKey: Keys.selectedGroupName)
                } else {
                    defaults.removeObject(forKey: Keys.selectedGroupName)
                }
            }
        }
    }

    public var failoverSettings: FailoverSettings {
        get {
            lock.withLock {
                readCodable(FailoverSettings.self, forKey: Keys.failoverSettings)
                    ?? FailoverSettings()
            }
        }
        set {
            lock.withLock {
                writeCodable(newValue, forKey: Keys.failoverSettings)
            }
        }
    }

    public var groupFailoverPolicies: [String: GroupFailoverPolicy] {
        get {
            lock.withLock {
                readCodable([String: GroupFailoverPolicy].self, forKey: Keys.groupFailoverPolicies)
                    ?? [:]
            }
        }
        set {
            lock.withLock {
                writeCodable(newValue, forKey: Keys.groupFailoverPolicies)
            }
        }
    }

    public var probeIntervalSeconds: Int {
        get {
            lock.withLock {
                let stored = defaults.integer(forKey: Keys.probeIntervalSeconds)
                return stored > 0 ? stored : 30
            }
        }
        set {
            lock.withLock {
                defaults.set(max(5, newValue), forKey: Keys.probeIntervalSeconds)
            }
        }
    }

    public func addProfile(_ profile: ProbeProfile) {
        lock.withLock {
            var current = readCodable([ProbeProfile].self, forKey: Keys.probeProfiles)
                ?? ProbeProfile.defaultPresets
            if let existingIndex = current.firstIndex(where: { $0.id == profile.id }) {
                current[existingIndex] = profile
            } else {
                current.append(profile)
            }
            writeCodable(current, forKey: Keys.probeProfiles)
        }
    }

    public func updateProfile(_ profile: ProbeProfile) {
        lock.withLock {
            var current = readCodable([ProbeProfile].self, forKey: Keys.probeProfiles)
                ?? ProbeProfile.defaultPresets
            guard let index = current.firstIndex(where: { $0.id == profile.id }) else { return }
            current[index] = profile
            writeCodable(current, forKey: Keys.probeProfiles)
        }
    }

    public func removeProfile(id: String) {
        lock.withLock {
            var current = readCodable([ProbeProfile].self, forKey: Keys.probeProfiles)
                ?? ProbeProfile.defaultPresets
            current.removeAll { $0.id == id }
            writeCodable(current, forKey: Keys.probeProfiles)
        }
    }

    public func setStarred(_ nodeName: String, isStarred: Bool) {
        lock.withLock {
            var current = Set((defaults.array(forKey: Keys.starredNodes) as? [String]) ?? [])
            if isStarred {
                current.insert(nodeName)
            } else {
                current.remove(nodeName)
            }
            defaults.set(current.sorted(), forKey: Keys.starredNodes)
        }
    }

    public func resetAll() {
        lock.withLock {
            defaults.removeObject(forKey: Keys.controllerOverride)
            defaults.removeObject(forKey: Keys.probeProfiles)
            defaults.removeObject(forKey: Keys.starredNodes)
            defaults.removeObject(forKey: Keys.selectedGroupName)
            defaults.removeObject(forKey: Keys.failoverSettings)
            defaults.removeObject(forKey: Keys.groupFailoverPolicies)
            defaults.removeObject(forKey: Keys.probeIntervalSeconds)
        }
    }

    private func readCodable<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private func writeCodable<T: Encodable>(_ value: T, forKey key: String) {
        guard let data = try? encoder.encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}
