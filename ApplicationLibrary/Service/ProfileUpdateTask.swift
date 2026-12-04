import Foundation
import Library
#if canImport(UIKit)
    import UIKit
#endif

@MainActor
public enum ProfileUpdateTask {
    private static var timer: Timer?
    #if os(iOS) || os(tvOS)
        private static var foregroundObserver: NSObjectProtocol?
    #endif

    public static func configure() async throws {
        #if os(iOS) || os(tvOS)
            if foregroundObserver == nil {
                foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                    Task { @MainActor in
                        do {
                            try await configure()
                        } catch {
                            NSLog("configure profile update task failed: \(error.localizedDescription)")
                        }
                    }
                }
            }
        #endif
        let profiles = try await ProfileManager.listAutoUpdateEnabled()
        let extensionProfileID = await extensionManagedProfileID()
        timer?.invalidate()
        timer = nil
        if profiles.isEmpty {
            return
        }
        var updateInterval = profiles.map { it in
            it.autoUpdateIntervalOrDefault
        }.min()!
        if updateInterval < Profile.minAutoUpdateInterval {
            updateInterval = Profile.minAutoUpdateInterval
        }
        let nextDate = profiles.filter { it in
            it.id != extensionProfileID || KokoroAPI.isAuthenticatedConfigurationURL(it.remoteURL)
        }.map { it in
            dueDate(it)
        }.min() ?? Date(timeIntervalSinceNow: updateInterval)
        let newTimer = Timer(fire: max(nextDate, .now), interval: updateInterval, repeats: true) { _ in
            Task {
                await updateDueProfiles()
            }
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private nonisolated static func dueDate(_ profile: Profile) -> Date {
        (profile.lastUpdated ?? .distantPast).addingTimeInterval(profile.autoUpdateIntervalOrDefault)
    }

    private nonisolated static func extensionManagedProfileID() async -> Int64? {
        #if os(iOS) || os(tvOS)
            if let extensionProfile = try? await ExtensionProfile.load(), await extensionProfile.status.isStarted {
                return await SharedPreferences.selectedProfileID.get()
            }
        #endif
        return nil
    }

    @discardableResult
    public nonisolated static func updateDueProfiles() async -> Bool {
        let profiles: [Profile]
        do {
            profiles = try await ProfileManager.listAutoUpdateEnabled()
        } catch {
            NSLog("profile update task failed: \(error.localizedDescription)")
            return false
        }
        return await updateProfiles(profiles)
    }

    nonisolated static func updateProfiles(_ profiles: [Profile]) async -> Bool {
        var success = true
        let extensionProfileID = await extensionManagedProfileID()
        for profile in profiles {
            if Task.isCancelled { return false }
            if (profile.id == extensionProfileID && !KokoroAPI.isAuthenticatedConfigurationURL(profile.remoteURL)) || dueDate(profile) > .now {
                continue
            }
            let profileName = profile.name
            do {
                try await profile.updateRemoteProfile()
                NSLog("Updated profile %@", profileName)
            } catch {
                NSLog("Update profile %@ failed: %@", profileName, error.localizedDescription)
                success = false
            }
        }
        return success
    }

    /// Rules affect all generated Kokoro configurations, regardless of periodic update settings.
    @MainActor
    static func updateKokoroSubscriptions() async throws {
        let profiles = try await ProfileManager.listRemote().filter {
            KokoroAPI.isAuthenticatedConfigurationURL($0.remoteURL)
        }
        var lastError: Error?
        for profile in profiles {
            do {
                try Task.checkCancellation()
                try await profile.updateRemoteProfile(forceRefresh: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
    }

    nonisolated static func autoUpdateKokoroProfiles() async throws -> [Profile] {
        try await ProfileManager.listAutoUpdateEnabled().filter {
            KokoroAPI.isAuthenticatedConfigurationURL($0.remoteURL)
        }
    }

    nonisolated static func updateDueKokoroProfiles() async -> Bool {
        do { return await updateProfiles(try await autoUpdateKokoroProfiles()) }
        catch { return false }
    }

    nonisolated static func calculateEarliestBeginDate(_ profiles: [Profile]) -> Date {
        max(profiles.map(dueDate).min() ?? .now, .now)
    }
}
