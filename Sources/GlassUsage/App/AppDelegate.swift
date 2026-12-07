import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: UsageStore!
    private var updater: Updater!
    private var statusController: StatusItemController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        installEditMenu()
        let settings = AppSettings()
        store = UsageStore(settings: settings)
        updater = Updater()
        statusController = StatusItemController(store: store, updater: updater)
        store.alerts.onNotificationClick = { [weak self] in
            self?.statusController.showPanelFromExternalTrigger()
        }
        store.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusController?.showPanelFromExternalTrigger()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusController?.shutdown()
        store?.shutdown()
    }

    /// LSUIElement menu bar apps start without a mainMenu, which disables ⌘A/⌘C/⌘V/⌘X/⌘Z in SwiftUI TextFields.
    private func installEditMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
    }
}
