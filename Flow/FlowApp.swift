//
//  FlowApp.swift
//  Flow
//
//  Created by Antoine BLEUZE on 18/11/2025.
//

import SwiftUI
import SwiftData
import AppIntents
#if os(iOS)
import BackgroundTasks

enum TrafficBackgroundRefreshManager {
    static let taskIdentifier = "com.antoinebleuze.flow.trafficRefresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handleAppRefresh(task: refreshTask)
        }
    }

    @MainActor
    static func scheduleNextRefreshIfNeeded() {
        guard !TrafficWatchlistService.shared.watchedLineKeys.isEmpty else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
            return
        }

        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)

        do {
            try BGTaskScheduler.shared.submit(request)
            print("⏱️ [BGTask] Rafraîchissement trafic planifié (15 min min.)")
        } catch {
            print("⚠️ [BGTask] Impossible de planifier le rafraîchissement: \(error.localizedDescription)")
        }
    }

    private static func handleAppRefresh(task: BGAppRefreshTask) {
        Task { @MainActor in
            scheduleNextRefreshIfNeeded()
        }

        let refreshJob = Task {
            let success = await TrafficService.shared.refreshForBackgroundTask()
            task.setTaskCompleted(success: success)
        }

        task.expirationHandler = {
            refreshJob.cancel()
            task.setTaskCompleted(success: false)
        }
    }
}
#endif

@main
struct FlowApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var preferences = UserPreferencesManager.shared

    init() {
        FlowShortcutsProvider.updateAppShortcutParameters()
        #if os(iOS)
        TrafficBackgroundRefreshManager.register()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .modelContainer(SwiftDataStack.shared.container)
                .preferredColorScheme(preferences.appearanceMode.colorScheme)
                .onOpenURL { url in
                    if let payload = PlannedItineraryPayload.parse(url: url) {
                        NavigationCoordinator.shared.openPlannedItinerary(payload)
                    }
                }
                .onContinueUserActivity(PlannedItineraryHandoffManager.activityType) { activity in
                    if let payload = PlannedItineraryPayload.parse(userActivity: activity) {
                        NavigationCoordinator.shared.openPlannedItinerary(payload)
                    }
                }
                #if os(iOS)
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .background {
                        TrafficBackgroundRefreshManager.scheduleNextRefreshIfNeeded()
                    }
                }
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 820)
        .windowStyle(.hiddenTitleBar)
        #endif
    }
}
