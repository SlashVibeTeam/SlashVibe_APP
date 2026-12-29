import AppKit
import SlashVibeDeviceProtocols
import Darwin
import SlashVibeInfrastructure
import SwiftUI

enum AppLaunchRoot<ProductionRoot> {
    case production(ProductionRoot)
    case testHost

    static func make(
        launchRole: AppLaunchRole,
        makeProductionRoot: () -> ProductionRoot
    ) -> AppLaunchRoot<ProductionRoot> {
        switch launchRole {
        case .production:
            return .production(makeProductionRoot())
        case .testHost:
            return .testHost
        }
    }
}

@main
struct SlashVibeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let ownedRuntime: AppOwnedRuntime<AppLaunchRoot<AppCompositionRoot>>

    private var root: AppCompositionRoot {
        guard case .production(let root) = ownedRuntime.root else {
            preconditionFailure("Test host must not access the production app composition")
        }
        return root
    }

    private var isProductionRuntime: Bool {
        if case .production = ownedRuntime.root {
            return true
        }
        return false
    }

    init() {
        if CommandLine.arguments.contains(ScreenRecordingPermissionManager.probeArgument) {
            Darwin.exit(ScreenRecordingPermissionManager.preflight() ? 0 : 1)
        }
        AppMenuComposition.configureSystemMenus()
        BundledInterfaceFonts.register()
        let launchRole = AppLaunchContext.launchRole
        do {
            guard let ownedRuntime = try AppSingletonGate().prepareForLaunch(
                launchRole: launchRole,
                bundleIdentifier: Bundle.main.bundleIdentifier,
                makeRoot: {
                    AppLaunchRoot.make(launchRole: launchRole) {
                        AppCompositionRoot(launchRole: launchRole)
                    }
                }
            ) else {
                Darwin.exit(EXIT_SUCCESS)
            }
            self.ownedRuntime = ownedRuntime
        } catch {
            fatalError("Cannot acquire SlashVibe app runtime ownership: \(error)")
        }
        switch launchRole {
        case .production:
            #if DEBUG
            DebugUIHotReloadComposition.start()
            #endif
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
            SlashVibeLog.log(
                "version=\(version) inApplications=\(AppBundleIdentity.isInApplications) bundleID=\(Bundle.main.bundleIdentifier ?? "nil") trusted=\(AccessibilityPermissionManager.isTrusted()) packaged=\(AppBundleIdentity.isPackagedApp)",
                category: .ui,
                level: .notice
            )
        case .testHost:
            break
        }
    }

    var body: some Scene {
        MenuBarExtra {
            if isProductionRuntime {
                StatusBarExtraContent(root: root)
            } else {
                EmptyView()
            }
        } label: {
            if isProductionRuntime {
                MenuBarSessionLabel(notices: root.appServices.notices)
                    .background(HomeWindowSceneBridge())
            } else {
                EmptyView()
            }
        }
        .menuBarExtraStyle(.window)

        Window(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as! String, id: AppWindowID.home) {
            if isProductionRuntime {
                homeWindowContent
            } else {
                EmptyView()
            }
        }
        .defaultSize(
            width: Theme.Layout.defaultWindowWidth,
            height: Theme.Layout.defaultWindowHeight
        )
        .windowStyle(.hiddenTitleBar)

        .commands { AppMenuCommands() }

    }

    @ViewBuilder
    private var homeWindowContent: some View {
        AppRootView()
            .environmentObject(root.appServices)
            .frame(
                minWidth: Theme.Layout.minWindowWidth,
                minHeight: Theme.Layout.minWindowHeight
            )
            .background(HomeWindowConfigurator())
    }
}

/// The menu bar label stays available after the home scene closes.
private struct HomeWindowSceneBridge: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                guard AppLaunchContext.launchRole == .production else { return }
                #if DEBUG
                let openAtLaunch = !DebugDeviceInputComposition.isEnabled
                #else
                let openAtLaunch = true
                #endif
                ApplicationShell.current?.homeWindow.connect(openAtLaunch: openAtLaunch) { [openWindow] in
                    openWindow(id: AppWindowID.home)
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard AppLaunchContext.launchRole == .production else { return }
        // Handle the link before SwiftUI routes it through document opening.
        // That path can hand focus back to the browser after activating this app.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(openURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )
        ApplicationShell.current?.finishLaunching()
        TextFieldBlankClickResigner.install()
        AppLaunchContext.presentMislaunchAlertIfNeeded()
    }

    /// The result page can only request the main window. Sign-in completes over the local callback.
    @objc private func openURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue == BrowserSignInConfiguration.appLink else { return }
        ApplicationShell.current?.homeWindow.requestOpen(systemActivates: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard AppLaunchContext.launchRole == .production else { return false }
        // A menu or floating panel can be visible even when the home window is closed.
        ApplicationShell.current?.homeWindow.requestOpen(systemActivates: true)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppLaunchContext.launchRole == .production else { return .terminateNow }
        return ApplicationShell.current?.shouldTerminateApplication() ?? .terminateNow
    }
}
