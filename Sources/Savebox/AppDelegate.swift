import AppKit
import SwiftUI
import SaveboxCore

/// The main window. In automated runs it may live off screen so tests never cover the desktop.
final class MainWindow: NSWindow {
    var allowsOffscreen = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        allowsOffscreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    let automation = Automation()
    private(set) var model: AppModel!
    private(set) var mainWindow: MainWindow!
    private(set) var settingsWindow: NSWindow?
    private var activityWindow: NSWindow?
    private var quitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        automation.delegate = self
        model = AppModel(automation: automation)
        NSApp.mainMenu = buildMenu()

        let root = RootView()
            .environmentObject(model)
            .environmentObject(model.session)
            .environmentObject(model.preferences)
        let hosting = NSHostingController(rootView: root)
        hosting.sceneBridgingOptions = [.all]

        let window = MainWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hosting
        window.title = "Savebox"
        window.minSize = NSSize(width: 860, height: 560)
        window.toolbarStyle = .unified
        window.delegate = self
        window.isReleasedWhenClosed = false
        mainWindow = window

        if automation.keepsWindowOffscreen {
            window.allowsOffscreen = true
            window.setContentSize(NSSize(width: 1120, height: 740))
            window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
            window.orderFrontRegardless()
        } else {
            window.setFrameAutosaveName("Main")
            if !window.setFrameUsingName("Main") { window.center() }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        model.start()
        automation.snapshot("1-welcome", after: 2.5)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Closing the window during a backup keeps it running; click the Dock icon to come back.
        !model.isBackingUp
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { mainWindow.makeKeyAndOrderFront(nil) }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.isBackingUp, !quitting else { return .terminateNow }
        if !automation.isTesting {
            let alert = NSAlert()
            alert.messageText = "Stop the backup and quit?"
            alert.informativeText = "Everything downloaded so far is kept. The next backup carries on where this one stopped."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Keep Backing Up")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        quitting = true
        Task { @MainActor in
            await self.model.finishBackupForQuit()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: Windows

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            let hosting = NSHostingController(
                rootView: SettingsView()
                    .environmentObject(model)
                    .environmentObject(model.session)
                    .environmentObject(model.preferences)
            )
            let window = MainWindow(contentViewController: hosting)
            window.title = "Savebox Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            if automation.keepsWindowOffscreen {
                window.allowsOffscreen = true
                window.setFrameOrigin(NSPoint(x: -32000, y: -30000))
            } else {
                window.center()
            }
            settingsWindow = window
        }
        if automation.keepsWindowOffscreen {
            settingsWindow?.orderFrontRegardless()
        } else {
            settingsWindow?.makeKeyAndOrderFront(nil)
        }
    }

    @objc func showActivity(_ sender: Any?) {
        if activityWindow == nil {
            let hosting = NSHostingController(rootView: ActivityView(log: model.log))
            let window = NSWindow(contentViewController: hosting)
            window.title = "Activity"
            window.setContentSize(NSSize(width: 720, height: 440))
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("Activity")
            if !window.setFrameUsingName("Activity") { window.center() }
            activityWindow = window
        }
        activityWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func showMainWindow(_ sender: Any?) {
        mainWindow.makeKeyAndOrderFront(nil)
    }

    // MARK: Snapshots (automation only)

    func saveSnapshots(named name: String) {
        saveSnapshot(of: mainWindow, named: name)
        if let sheet = mainWindow.attachedSheet {
            saveSnapshot(of: sheet, named: name + "-sheet")
        }
    }

    func saveSnapshot(of window: NSWindow?, named name: String) {
        guard let window, let directory = automation.snapshotDirectory else { return }
        window.displayIfNeeded()
        guard let image = WindowSnapshot.capture(window) else {
            model.log.warning("Snapshot \(name) failed.")
            return
        }
        WindowSnapshot.write(image, to: directory.appendingPathComponent("\(name).png"))
        model.log.info("Snapshot saved: \(name).png")
    }

    func showPostDetailForSnapshot(model: AppModel) {
        guard let manifest = model.manifest,
              let collection = manifest.collection(model.selection ?? RemoteCollection.allPostsID) ?? manifest.collections.first,
              let postID = collection.postIDs.first(where: { manifest.posts[$0]?.post.isCarousel == true })
                ?? collection.postIDs.first(where: { manifest.posts[$0]?.files.isEmpty == false })
        else { return }
        model.openPost = OpenPost(postID: postID, collectionID: collection.id)
    }

    func dismissPostDetailForSnapshot(model: AppModel) {
        model.openPost = nil
    }

    // MARK: Menu

    private func buildMenu() -> NSMenu {
        let main = NSMenu()

        let app = NSMenu(title: "Savebox")
        app.addItem(withTitle: "About Savebox", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(item("Settings…", #selector(showSettings(_:)), ","))
        app.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu(title: "Services")
        NSApp.servicesMenu = services.submenu
        app.addItem(services)
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Savebox", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Savebox", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenu(app))

        let file = NSMenu(title: "File")
        file.addItem(item("Sync Now", #selector(backUpNow(_:)), "b"))
        file.addItem(item("Refresh from Instagram", #selector(refresh(_:)), "r"))
        let full = item("Sync and Re-check Everything", #selector(backUpFull(_:)), "b")
        full.keyEquivalentModifierMask = [.command, .shift]
        file.addItem(full)
        file.addItem(item("Retry Failed Downloads", #selector(retryFailed(_:)), ""))
        file.addItem(item("Stop", #selector(stopBackup(_:)), "."))
        file.addItem(.separator())
        let choose = item("Choose Offline Folders…", #selector(chooseFolders(_:)), "o")
        choose.keyEquivalentModifierMask = [.command, .shift]
        file.addItem(choose)
        file.addItem(item("Sort Downloads into Folders", #selector(sortIntoFolders(_:)), ""))
        file.addItem(.separator())
        let reveal = item("Show Backup in Finder", #selector(revealBackup(_:)), "r")
        reveal.keyEquivalentModifierMask = [.command, .shift]
        file.addItem(reveal)
        file.addItem(item("Open Offline Gallery", #selector(openGallery(_:)), "g"))
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(submenu(file))

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(submenu(edit))

        let account = NSMenu(title: "Account")
        account.addItem(item("Log In to Instagram…", #selector(logIn(_:)), "l"))
        account.addItem(item("Log Out", #selector(logOut(_:)), ""))
        main.addItem(submenu(account))

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(item("Savebox", #selector(showMainWindow(_:)), "1"))
        let activity = item("Activity", #selector(showActivity(_:)), "l")
        activity.keyEquivalentModifierMask = [.command, .option]
        window.addItem(activity)
        window.addItem(.separator())
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = window
        main.addItem(submenu(window))

        let help = NSMenu(title: "Help")
        help.addItem(item("Show Log File", #selector(showLogFile(_:)), ""))
        NSApp.helpMenu = help
        main.addItem(submenu(help))
        return main
    }

    private func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func submenu(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    @objc func backUpNow(_ sender: Any?) { model.startBackup() }
    @objc func backUpFull(_ sender: Any?) { model.startBackup(mode: .full) }
    @objc func refresh(_ sender: Any?) { model.refresh() }
    @objc func retryFailed(_ sender: Any?) { model.selection = AppModel.failedSelection; model.retryFailed() }
    @objc func stopBackup(_ sender: Any?) { model.stopBackup() }
    @objc func chooseFolders(_ sender: Any?) { showMainWindow(nil); model.chooseFolders() }
    @objc func sortIntoFolders(_ sender: Any?) { model.sortDownloadsIntoFolders() }
    @objc func revealBackup(_ sender: Any?) { model.revealLibrary() }
    @objc func openGallery(_ sender: Any?) { model.openGallery() }
    @objc func logIn(_ sender: Any?) { showMainWindow(nil); model.logIn() }
    @objc func logOut(_ sender: Any?) { model.logOut() }
    @objc func showLogFile(_ sender: Any?) {
        guard let url = model.log.logFileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(backUpNow(_:)), #selector(backUpFull(_:)):
            return model.isSignedIn && !model.isBackingUp
        case #selector(refresh(_:)):
            return model.isSignedIn && !model.isBackingUp && !model.refreshingCollections
        case #selector(retryFailed(_:)):
            return model.isSignedIn && !model.isRetrying && !model.failedPostIDs.isEmpty
        case #selector(chooseFolders(_:)):
            return model.isSignedIn && model.libraryRoot != nil
        case #selector(sortIntoFolders(_:)):
            return model.manifest != nil && !model.isBackingUp && model.sorting == nil
        case #selector(stopBackup(_:)):
            return model.isBackingUp && !model.isStopping
        case #selector(openGallery(_:)):
            return model.galleryURL != nil
        case #selector(logIn(_:)):
            return !model.isSignedIn
        case #selector(logOut(_:)):
            return model.isSignedIn
        case #selector(showLogFile(_:)):
            return model.log.logFileURL != nil
        default:
            return true
        }
    }
}
