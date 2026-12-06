// ntfsrw.app: a menu bar icon that lists your NTFS drives, and the installer for the service that
// mounts them read-write.
//
// The app runs as you. On first launch, or when it carries a newer service than the one installed,
// it runs Resources/service.sh as root; macOS asks for your password first. After that it only
// reads the service's state file. Eject goes through Disk Arbitration like Finder's, so the service
// saves the volume before the disk is ejected.
//
//   ntfsrw-menu           run the app (it opens at login)
//   ntfsrw-menu --list    print the drive list the menu shows, and exit (for testing)
//   ntfsrw-menu --check   print whether the installed service matches this app, and exit
import AppKit
import DiskArbitration
import ServiceManagement

let env = ProcessInfo.processInfo.environment
let stateFile = env["NTFSRW_STATE_FILE"] ?? "/var/run/ntfsrw.state"
let resources = Bundle.main.resourcePath ?? ""
let prefix = "/Library/Application Support/ntfsrw"
let daemonPlist = "/Library/LaunchDaemons/local.ntfsrw.plist"
let oldMenuAgent = "/Library/LaunchAgents/local.ntfsrw.menu.plist"   // from a development build; installing removes it
let fullDiskAccessSettings = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!

// MARK: - The service

/// Whether the installed, running service is the one this app carries.
func serviceIsCurrent() -> Bool {
    let fm = FileManager.default
    let same = { (a: String, b: String) in fm.contentsEqual(atPath: "\(resources)/\(a)", andPath: b) }
    guard same("ntfsrw", "\(prefix)/ntfsrw"), same("ntfs-3g", "\(prefix)/ntfs-3g"),
          same("local.ntfsrw.plist", daemonPlist), !fm.fileExists(atPath: oldMenuAgent) else { return false }
    let launchctl = Process()
    launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    launchctl.arguments = ["print", "system/local.ntfsrw"]
    launchctl.standardOutput = FileHandle.nullDevice
    launchctl.standardError = FileHandle.nullDevice
    guard (try? launchctl.run()) != nil else { return false }
    launchctl.waitUntilExit()
    return launchctl.terminationStatus == 0
}

func serviceIsInstalled() -> Bool { FileManager.default.fileExists(atPath: daemonPlist) }

/// Runs service.sh as root; macOS asks for an administrator password first, showing `prompt`.
/// Returns nil on success, "" if you cancelled, or the error.
func runService(_ action: String, prompt: String) -> String? {
    let shellQuoted = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    let asQuoted = { (s: String) in "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
    let command = shellQuoted("\(resources)/service.sh") + " " + action
    let source = "do shell script \(asQuoted(command)) with prompt \(asQuoted(prompt)) with administrator privileges"
    var error: NSDictionary?
    NSAppleScript(source: source)?.executeAndReturnError(&error)
    guard let error else { return nil }
    if (error[NSAppleScript.errorNumber] as? Int) == -128 { return "" }   // cancelled
    return (error[NSAppleScript.errorMessage] as? String) ?? "Unknown error."
}

// MARK: - Drives

struct Drive {
    let bsd: String, state: String, path: String, reason: String?
    var isMounted: Bool { path.hasPrefix("/") }
    var needsFullDiskAccess: Bool { reason?.contains("Full Disk Access") ?? false }
    var status: String {
        switch state {
        case "read-write": return "Read-write"
        case "read-only": return isMounted ? "Read-only" : "Not mounted"
        case "mounting": return "Mounting…"
        case "waiting": return "Waiting for login"
        default: return state
        }
    }
}

/// The drives in the service's state file, or nil if the service isn't running.
func readDrives() -> [Drive]? {
    guard let text = try? String(contentsOfFile: stateFile, encoding: .utf8) else { return nil }
    return text.split(separator: "\n").compactMap { line in
        let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 3 else { return nil }
        return Drive(bsd: f[0], state: f[1], path: f[2], reason: f.count > 3 ? f[3] : nil)
    }
}

func volumeName(_ d: Drive, _ session: DASession) -> String {
    if d.isMounted { return (d.path as NSString).lastPathComponent }
    if let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, d.bsd),
       let desc = DADiskCopyDescription(disk) as? [String: Any],
       let name = desc[kDADiskDescriptionVolumeNameKey as String] as? String, !name.isEmpty { return name }
    return d.bsd
}

// MARK: - Helpers

/// Splits text into lines of about `width` characters, for the reason shown under a drive.
func wrap(_ text: String, _ width: Int = 46) -> String {
    var lines: [String] = [], line = ""
    for word in text.split(separator: " ") {
        if !line.isEmpty && line.count + word.count + 1 > width { lines.append(line); line = "" }
        line += (line.isEmpty ? "" : " ") + word
    }
    if !line.isEmpty { lines.append(line) }
    return lines.joined(separator: "\n")
}

func symbol(_ name: String) -> NSImage? {
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    image?.isTemplate = true
    return image
}

@discardableResult
func alert(_ title: String, _ message: String, buttons: [String] = ["OK"]) -> Int {
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    for b in buttons { a.addButton(withTitle: b) }
    return a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
}

// Eject = unmount everything on the disk, then eject it (what Finder and `diskutil eject` do).
let onEjected: DADiskEjectCallback = { _, dissenter, _ in
    // The service answers "busy" while it saves an NTFS volume, then ejects the disk itself.
    guard let dissenter, DADissenterGetStatus(dissenter) != DAReturn(kDAReturnBusy) else { return }
    alert("The disk couldn't be ejected.", (DADissenterGetStatusString(dissenter) as String?) ?? "It's in use.")
}
let onUnmountedForEject: DADiskUnmountCallback = { disk, dissenter, _ in
    if let dissenter {
        alert("The disk couldn't be ejected.", (DADissenterGetStatusString(dissenter) as String?) ?? "Files on it are open.")
        return
    }
    DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), onEjected, nil)
}

// MARK: - The app

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let session = DASessionCreate(kCFAllocatorDefault)!
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()
    var watcher: DispatchSourceFileSystemObject?

    func applicationDidFinishLaunching(_ notification: Notification) {
        DASessionSetDispatchQueue(session, .main)
        menu.delegate = self
        item.menu = menu
        item.button?.toolTip = "NTFS drives"
        watchState()

        // Open at login, once; after that it's your choice, in the menu or System Settings.
        if !UserDefaults.standard.bool(forKey: "addedLoginItem") {
            try? SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: "addedLoginItem")
        }
        DispatchQueue.main.async { if !serviceIsCurrent() { self.installService() } }
    }

    /// Opening the app again (it has no window) shows its menu.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        item.button?.performClick(nil)
        return false
    }

    @objc func installService() {
        let prompt = serviceIsInstalled()
            ? "ntfsrw wants to update its background service."
            : "ntfsrw wants to install its background service, which mounts NTFS drives read-write."
        if let error = runService("install", prompt: prompt) {
            if !error.isEmpty { alert("ntfsrw couldn't install its service.", error) }
            return
        }
        // Give the service a moment to mount connected drives, then point out Full Disk Access if needed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.askForFullDiskAccess() }
    }

    func askForFullDiskAccess() {
        guard readDrives()?.contains(where: \.needsFullDiskAccess) == true else { return }
        let choice = alert("Allow Full Disk Access",
            "macOS lets ntfsrw open your drives only with Full Disk Access. In the list that opens, turn on ntfsrw. If it's on already, turn it off and on again.\n\nYour drives switch to read-write a few seconds later.",
            buttons: ["Open Settings", "Later"])
        if choice == 0 { openFullDiskAccess() }
    }

    @objc func uninstall() {
        let choice = alert("Uninstall ntfsrw?",
            "Your NTFS drives are saved and unmounted, then go back to macOS's read-only driver.",
            buttons: ["Uninstall", "Cancel"])
        guard choice == 0 else { return }
        if let error = runService("uninstall", prompt: "ntfsrw wants to remove its background service.") {
            if !error.isEmpty { alert("ntfsrw couldn't remove its service.", error) }
            return
        }
        try? SMAppService.mainApp.unregister()
        alert("ntfsrw is uninstalled.", "You can move ntfsrw to the Trash.")
        NSApp.terminate(nil)
    }

    @objc func toggleOpenAtLogin() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        } else {
            try? SMAppService.mainApp.register()
        }
    }

    /// Follows the state file. The service replaces it on every change, so the watch is renewed each time.
    func watchState() {
        watcher?.cancel()
        watcher = nil
        updateIcon()
        let fd = open(stateFile, O_EVTONLY)
        guard fd >= 0 else {   // the service isn't running (yet)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.watchState() }
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename], queue: .main)
        source.setEventHandler { [weak self] in self?.watchState() }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    func updateIcon() {
        let drives = readDrives() ?? []
        let name = drives.contains { $0.state == "read-only" } ? "externaldrive.badge.exclamationmark"
                 : drives.contains { $0.isMounted } ? "externaldrive.fill" : "externaldrive"
        item.button?.image = symbol(name)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        updateIcon()

        let installed = serviceIsInstalled()
        if !serviceIsCurrent() {
            menu.addItem(disabled: installed ? "The ntfsrw service needs an update" : "The ntfsrw service isn't installed")
            menu.addItem(action: installed ? "Update Service…" : "Install Service…", #selector(installService), self)
            menu.addItem(.separator())
        }

        if let drives = readDrives() {
            if drives.isEmpty { menu.addItem(disabled: "No NTFS drives connected") }
            for d in drives { addDrive(d, to: menu) }
            menu.addItem(.separator())
        }

        let login = menu.addItem(action: "Open at Login", #selector(toggleOpenAtLogin), self)
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        if installed { menu.addItem(action: "Uninstall ntfsrw…", #selector(uninstall), self) }
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    func addDrive(_ d: Drive, to menu: NSMenu) {
        let name = volumeName(d, session)
        let drive = menu.addItem(action: name, d.isMounted ? #selector(openDrive(_:)) : nil, self)
        drive.representedObject = d.path
        drive.image = symbol(d.state == "read-only" ? "externaldrive.badge.exclamationmark" : "externaldrive.fill")
        drive.toolTip = d.isMounted ? "Open in Finder" : nil
        if #available(macOS 14.4, *) { drive.subtitle = d.status } else { drive.title = "\(name) (\(d.status))" }

        if let reason = d.reason {
            let text = menu.addItem(disabled: reason)
            text.attributedTitle = NSAttributedString(string: wrap(reason), attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor])
            text.indentationLevel = 1
            if d.needsFullDiskAccess {
                menu.addItem(action: "Open Full Disk Access Settings…", #selector(openFullDiskAccess), self).indentationLevel = 1
            }
        }
        if d.state != "waiting" {
            let eject = menu.addItem(action: "Eject", #selector(eject(_:)), self)
            eject.representedObject = d.bsd
            eject.image = symbol("eject")
            eject.indentationLevel = 1
        }
    }

    @objc func openDrive(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    }

    @objc func openFullDiskAccess() {
        NSWorkspace.shared.open(fullDiskAccessSettings)
    }

    @objc func eject(_ sender: NSMenuItem) {
        guard let bsd = sender.representedObject as? String,
              let volume = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd),
              let whole = DADiskCopyWholeDisk(volume) else { return }
        DADiskUnmount(whole, DADiskUnmountOptions(kDADiskUnmountOptionWhole), onUnmountedForEject, nil)
    }
}

extension NSMenu {
    @discardableResult
    func addItem(disabled title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        addItem(item)
        return item
    }

    @discardableResult
    func addItem(action title: String, _ selector: Selector?, _ target: AnyObject) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = target
        addItem(item)
        return item
    }
}

// MARK: - Main

switch CommandLine.arguments.dropFirst().first {
case "--list":
    guard let drives = readDrives() else { print("The ntfsrw service isn't running"); exit(0) }
    let session = DASessionCreate(kCFAllocatorDefault)!
    if drives.isEmpty { print("No NTFS drives connected") }
    for d in drives { print("\(volumeName(d, session))  \(d.status)\(d.reason.map { "  (\($0))" } ?? "")") }
    exit(0)
case "--check":
    print("service installed: \(serviceIsInstalled()), matches this app: \(serviceIsCurrent())")
    print("open at login: \(SMAppService.mainApp.status == .enabled)")
    exit(0)
default:
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)   // menu bar only: no Dock icon, no app menu
    app.run()
}
