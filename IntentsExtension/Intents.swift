import AppIntents
import Foundation
import Library

struct StartServiceIntent: AppIntent {
    static var title: LocalizedStringResource = "Start Introway"

    static var description =
        IntentDescription("Start or reload Introway service with specified profile")

    static var parameterSummary: some ParameterSummary {
        Summary("Start Introway service with profile \(\.$profile).")
    }

    @Parameter(title: "Profile", optionsProvider: ProfileProvider())
    var profile: String

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let extensionProfile = try await (ExtensionProfile.load()) else {
            throw NSError(domain: "IntentsExtension", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "NetworkExtension not installed")])
        }
        let profileList = try await ProfileManager.list()
        let specifiedProfile = profileList.first { $0.name == profile }
        var profileChanged = false
        if let specifiedProfile {
            let specifiedProfileID = specifiedProfile.mustID
            if await SharedPreferences.selectedProfileID.get() != specifiedProfileID {
                await SharedPreferences.selectedProfileID.set(specifiedProfileID)
                profileChanged = true
            }
        } else if profile != "default" {
            throw NSError(domain: "IntentsExtension", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Specified profile not found: \(profile)")])
        }
        if await extensionProfile.status == .connected {
            if !profileChanged {
                return .result(value: true)
            }
            try await extensionProfile.reloadService()
        } else if await extensionProfile.status.isConnected {
            try await extensionProfile.restart()
        } else {
            try await extensionProfile.start()
        }
        return .result(value: true)
    }
}

struct RestartServiceIntent: AppIntent {
    static var title: LocalizedStringResource = "Restart Introway"

    static var description =
        IntentDescription("Restart Introway service")

    static var parameterSummary: some ParameterSummary {
        Summary("Restart Introway service")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let extensionProfile = try await (ExtensionProfile.load()) else {
            return .result(value: false)
        }
        if await extensionProfile.status == .connected {
            try await extensionProfile.reloadService()
        } else if await extensionProfile.status.isConnected {
            try await extensionProfile.restart()
        } else {
            try await extensionProfile.start()
        }
        return .result(value: true)
    }
}

struct StopServiceIntent: AppIntent {
    static var title: LocalizedStringResource = "Stop Introway"

    static var description =
        IntentDescription("Stop Introway service")

    static var parameterSummary: some ParameterSummary {
        Summary("Stop Introway service")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let extensionProfile = try await (ExtensionProfile.load()) else {
            return .result(value: false)
        }
        try await extensionProfile.stop()
        return .result(value: false)
    }
}

struct ToggleServiceIntent: AppIntent {
    static var title: LocalizedStringResource = "Toggle Introway"

    static var description =
        IntentDescription("Toggle Introway service")

    static var parameterSummary: some ParameterSummary {
        Summary("Toggle Introway service")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let extensionProfile = try await (ExtensionProfile.load()) else {
            return .result(value: false)
        }
        if await extensionProfile.status.isConnected {
            try await extensionProfile.stop()
            return .result(value: false)

        } else {
            try await extensionProfile.start()
            return .result(value: true)
        }
    }
}

struct GetServiceStatus: AppIntent {
    static var title: LocalizedStringResource = "Get is Introway service started"

    static var description =
        IntentDescription("Get is Introway service started")

    static var parameterSummary: some ParameterSummary {
        Summary("Get is Introway service started")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let extensionProfile = try await (ExtensionProfile.load()) else {
            return .result(value: false)
        }
        return await .result(value: extensionProfile.status.isConnected)
    }
}

struct GetCurrentProfile: AppIntent {
    static var title: LocalizedStringResource = "Get current Introway profile"

    static var description =
        IntentDescription("Get current Introway profile")

    static var parameterSummary: some ParameterSummary {
        Summary("Get current Introway profile")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let profile = try await ProfileManager.get(SharedPreferences.selectedProfileID.get()) else {
            throw NSError(domain: "IntentsExtension", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "No profile selected")])
        }
        return .result(value: profile.name)
    }
}

struct UpdateProfileIntent: AppIntent {
    static var title: LocalizedStringResource = "Update Introway profile"

    static var description =
        IntentDescription("Update specified Introway profile")

    static var parameterSummary: some ParameterSummary {
        Summary("Update Introway profile \(\.$profile).")
    }

    @Parameter(title: "Profile", optionsProvider: RemoteProfileProvider())
    var profile: String

    init() {}
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        guard let profile = try await ProfileManager.get(by: profile) else {
            throw NSError(domain: "IntentsExtension", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Specified profile not found: \(profile)")])
        }
        if profile.type != .remote {
            throw NSError(domain: "IntentsExtension", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Specified profile is not a remote profile")])
        }
        try await profile.updateRemoteProfile()
        return .result(value: true)
    }
}

class ProfileProvider: DynamicOptionsProvider {
    func results() async throws -> [String] {
        var profileNames = try await ProfileManager.list().map(\.name)
        if !profileNames.contains("default") {
            profileNames.insert("default", at: 0)
        }
        return profileNames
    }
}

class RemoteProfileProvider: DynamicOptionsProvider {
    func results() async throws -> [String] {
        try await ProfileManager.listRemote().map(\.name)
    }
}

struct ServiceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartServiceIntent(),
            phrases: ["Start \(.applicationName)"],
            shortTitle: "Start",
            systemImageName: "power"
        )
        AppShortcut(
            intent: StopServiceIntent(),
            phrases: ["Stop \(.applicationName)"],
            shortTitle: "Stop",
            systemImageName: "stop.fill"
        )
        AppShortcut(
            intent: RestartServiceIntent(),
            phrases: ["Restart \(.applicationName)"],
            shortTitle: "Restart",
            systemImageName: "arrow.clockwise"
        )
        AppShortcut(
            intent: ToggleServiceIntent(),
            phrases: ["Toggle \(.applicationName)"],
            shortTitle: "Toggle",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: UpdateProfileIntent(),
            phrases: ["Update \(.applicationName) profile"],
            shortTitle: "Update Profile",
            systemImageName: "arrow.down.circle"
        )
    }
}
