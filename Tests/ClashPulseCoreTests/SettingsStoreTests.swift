import XCTest
@testable import ClashPulseCore

final class SettingsStoreTests: XCTestCase {
    private var suiteName: String!
    private var store: SettingsStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.clashpulse.tests.\(UUID().uuidString)"
        store = SettingsStore(suiteName: suiteName)
    }

    override func tearDown() {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        store = nil
        suiteName = nil
        super.tearDown()
    }

    func testDefaultPresetsMatchPRD() {
        let presets = store.probeProfiles
        XCTAssertEqual(presets.count, 5)
        XCTAssertEqual(presets.map(\.name), ["Antigravity", "OpenAI", "Claude", "GitHub", "Gstatic 204"])
        XCTAssertEqual(presets[0].url, "https://cloudcode-pa.googleapis.com")
        XCTAssertEqual(presets[1].url, "https://api.openai.com/v1/models")
        XCTAssertEqual(presets[2].url, "https://api.anthropic.com")
        XCTAssertFalse(presets[2].isEnabled)
        XCTAssertEqual(presets[3].url, "https://api.github.com")
        XCTAssertEqual(presets[4].url, "https://www.gstatic.com/generate_204")
        XCTAssertTrue(presets.allSatisfy(\.isPreset))
    }

    func testRoundTripPersistenceOfProfilesStarredNodesAndSettings() {
        let skydive = ProbeProfile.custom(
            id: "custom.skydive",
            name: "Skydive",
            url: "skydive.example.com",
            boundGroupName: "PROXY",
            slowThresholdMs: 600
        )
        XCTAssertEqual(skydive.url, "https://skydive.example.com")

        store.addProfile(skydive)
        store.setStarred("🇯🇵 日本01", isStarred: true)
        store.setStarred("🇸🇬 新加坡01", isStarred: true)
        store.setStarred("🇯🇵 日本01", isStarred: false)
        store.selectedGroupName = "AIGC"
        store.controllerOverride = ControllerOverride(
            mode: .http,
            httpURL: "http://127.0.0.1:9097",
            secret: "my-secret"
        )
        XCTAssertEqual(store.failoverSettings.autoSwitchEnabled, false)
        XCTAssertEqual(store.probeIntervalSeconds, 30)
        store.failoverSettings = FailoverSettings(
            alertsEnabled: false,
            autoSwitchEnabled: true,
            consecutiveFailuresForAlert: 3,
            consecutiveFailuresForSwitch: 4,
            minScoreAdvantageToSwitch: 25,
            cooldownSeconds: 600
        )
        store.probeIntervalSeconds = 15

        // Reload via fresh SettingsStore instance backed by same suiteName.
        let reloaded = SettingsStore(suiteName: suiteName)
        XCTAssertEqual(reloaded.probeProfiles.count, 6)
        XCTAssertEqual(reloaded.probeProfiles.last, skydive)
        XCTAssertEqual(reloaded.starredNodes, Set(["🇸🇬 新加坡01"]))
        XCTAssertEqual(reloaded.selectedGroupName, "AIGC")
        XCTAssertEqual(reloaded.controllerOverride.mode, .http)
        XCTAssertEqual(reloaded.controllerOverride.httpURL, "http://127.0.0.1:9097")
        XCTAssertEqual(reloaded.controllerOverride.secret, "my-secret")
        XCTAssertEqual(reloaded.failoverSettings.autoSwitchEnabled, true)
        XCTAssertEqual(reloaded.failoverSettings.cooldownSeconds, 600)
        XCTAssertEqual(reloaded.probeIntervalSeconds, 15)

        var updatedSkydive = skydive
        updatedSkydive.slowThresholdMs = 450
        reloaded.updateProfile(updatedSkydive)
        XCTAssertEqual(store.probeProfiles.last?.slowThresholdMs, 450)

        reloaded.removeProfile(id: "custom.skydive")
        XCTAssertEqual(store.probeProfiles.count, 5)

        reloaded.resetAll()
        XCTAssertEqual(store.probeProfiles.count, 5)
        XCTAssertTrue(store.starredNodes.isEmpty)
        XCTAssertNil(store.selectedGroupName)
        XCTAssertEqual(store.controllerOverride, ControllerOverride(mode: .auto))
        XCTAssertEqual(store.probeIntervalSeconds, 30)
    }

    func testProbeProfileURLValidation() {
        XCTAssertEqual(
            ProbeProfile.validatedNormalizedURL("https://api.anthropic.com"),
            "https://api.anthropic.com"
        )
        XCTAssertEqual(
            ProbeProfile.validatedNormalizedURL("http://example.com:8080/health"),
            "http://example.com:8080/health"
        )
        XCTAssertEqual(
            ProbeProfile.validatedNormalizedURL("example.com:8443/ping"),
            "https://example.com:8443/ping"
        )
        XCTAssertEqual(
            ProbeProfile.validatedNormalizedURL("skydive.example.com"),
            "https://skydive.example.com"
        )

        let invalidURLs = ["", "   ", "http://", "https://", "ftp://a.com", "mailto:a@b.com", "a b.com", "javascript:alert(1)"]
        for raw in invalidURLs {
            XCTAssertNil(ProbeProfile.validatedNormalizedURL(raw), "Expected nil for invalid URL '\(raw)'")
        }
    }

    func testGroupFailoverPoliciesRoundTripAndBackwardCompatibility() {
        // Backward compatibility: absent key defaults to empty dictionary.
        XCTAssertEqual(store.groupFailoverPolicies, [:])

        let policies: [String: GroupFailoverPolicy] = [
            "PROXY": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil),
            "OpenAI": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai"),
            "Google": GroupFailoverPolicy(autoSwitchEnabled: false, probeScopeId: "preset.github")
        ]
        store.groupFailoverPolicies = policies

        let reloaded = SettingsStore(suiteName: suiteName)
        XCTAssertEqual(reloaded.groupFailoverPolicies, policies)

        reloaded.resetAll()
        XCTAssertEqual(store.groupFailoverPolicies, [:])
    }

    func testResolvedPolicyFallbacksAndSanitization() {
        let profiles = [
            ProbeProfile(
                id: "preset.openai",
                name: "OpenAI",
                url: "https://api.openai.com/v1/models",
                boundGroupName: "OpenAI",
                isEnabled: true,
                isPreset: true
            ),
            ProbeProfile(
                id: "preset.claude",
                name: "Claude",
                url: "https://api.anthropic.com",
                boundGroupName: "Claude",
                isEnabled: false,
                isPreset: true
            ),
            ProbeProfile(
                id: "custom.claude2",
                name: "Claude Backup",
                url: "https://status.anthropic.com",
                boundGroupName: "Claude",
                isEnabled: true,
                isPreset: false
            ),
            ProbeProfile(
                id: "preset.github",
                name: "GitHub",
                url: "https://api.github.com",
                boundGroupName: nil,
                isEnabled: true,
                isPreset: true
            )
        ]

        let saved: [String: GroupFailoverPolicy] = [
            "Valid": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai"),
            "DeletedRef": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "custom.removed"),
            "DisabledRef": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.claude"),
            "OpenAI": GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil)
        ]

        // Saved policy with enabled profile ID is preserved.
        XCTAssertEqual(
            GroupFailoverPolicy.resolvedPolicy(forGroup: "Valid", savedPolicies: saved, profiles: profiles),
            GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: "preset.openai")
        )
        // Deleted or disabled profile ID sanitizes to nil while preserving autoSwitchEnabled.
        XCTAssertEqual(
            GroupFailoverPolicy.resolvedPolicy(forGroup: "DeletedRef", savedPolicies: saved, profiles: profiles),
            GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil)
        )
        XCTAssertEqual(
            GroupFailoverPolicy.resolvedPolicy(forGroup: "DisabledRef", savedPolicies: saved, profiles: profiles),
            GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil)
        )
        // Explicit nil saved policy stays nil even when a profile is bound to that group.
        XCTAssertEqual(
            GroupFailoverPolicy.resolvedPolicy(forGroup: "OpenAI", savedPolicies: saved, profiles: profiles),
            GroupFailoverPolicy(autoSwitchEnabled: true, probeScopeId: nil)
        )
        // Unsaved group with enabled bound profile defaults to that profile with autoSwitch disabled.
        XCTAssertEqual(
            GroupFailoverPolicy.resolvedPolicy(forGroup: "Claude", savedPolicies: [:], profiles: profiles),
            GroupFailoverPolicy(autoSwitchEnabled: false, probeScopeId: "custom.claude2")
        )
        // Unsaved group with no enabled bound profile defaults to overall with autoSwitch disabled.
        XCTAssertEqual(
            GroupFailoverPolicy.resolvedPolicy(forGroup: "PROXY", savedPolicies: [:], profiles: profiles),
            GroupFailoverPolicy(autoSwitchEnabled: false, probeScopeId: nil)
        )
    }
}
