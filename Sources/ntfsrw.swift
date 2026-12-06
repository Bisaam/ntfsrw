// ntfsrw: mounts NTFS drives read-write, automatically.
//
// Runs as a root LaunchDaemon. Through Disk Arbitration it stops macOS's own
// (read-only) NTFS driver from mounting NTFS volumes and mounts them with
// ntfs-3g instead. ntfs-3g is linked against OpenMacFUSE, which serves the
// volume to macOS over a local NFS socket, so no kernel extension is needed.
// If ntfs-3g can't mount a volume read-write (for example because Windows
// Fast Startup left it hibernated), macOS mounts it read-only as usual.
//
//   ntfsrw daemon   run the service (launchd does this)
//   ntfsrw status   show what's mounted and how
//
// Every piece of state below is touched only on `queue`. Disk Arbitration
// delivers its callbacks there too.

import DiskArbitration
import Foundation
import SystemConfiguration

let version = "1.1"

// MARK: - Settings

let env = ProcessInfo.processInfo.environment
let isRoot = getuid() == 0
let selfDir = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
    .resolvingSymlinksInPath().deletingLastPathComponent()
let ntfs3gPath = env["NTFSRW_NTFS3G"] ?? selfDir.appendingPathComponent("ntfs-3g").path
let mountRoot = realPath(env["NTFSRW_MOUNT_ROOT"] ?? "/Volumes")
let stateFile = env["NTFSRW_STATE_FILE"] ?? "/var/run/ntfsrw.state"
// For testing: handle only these whole disks (e.g. "disk8"), leave every other disk alone.
let onlyDisks = env["NTFSRW_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }

// ntfs-3g exit codes (include/ntfs-3g/volume.h)
let exitReasons: [Int32: String] = [
    12: "It isn't a readable NTFS volume (BitLocker-encrypted?).",
    13: "The volume has errors. Run \"chkdsk /f\" on it in Windows.",
    14: "Windows is hibernated or Fast Startup is on. In Windows, turn off Fast Startup and shut down fully.",
    15: "Windows didn't shut it down cleanly. Connect it to Windows and eject it properly.",
    16: "The volume is in use by another program.",
]

// MARK: - State

let needsFullDiskAccess = "macOS blocked access to the disk. Turn on Full Disk Access for ntfsrw in System Settings > Privacy & Security."

final class Volume {
    let bsd: String          // e.g. disk6s2
    let disk: DADisk
    let name: String
    let mountPoint: String
    var pid: pid_t = 0
    var process: Process?    // nil when adopted from an earlier run of the service
    var mounted = false
    var stopping = false
    var timedOut = false
    var ejectWhenDone = false
    var readOnlyReason: String?   // set when ntfs-3g itself could only mount it read-only
    var output = ""               // what ntfs-3g printed

    init(bsd: String, disk: DADisk, name: String, mountPoint: String) {
        self.bsd = bsd; self.disk = disk; self.name = name; self.mountPoint = mountPoint
    }
}

let queue = DispatchQueue(label: "ntfsrw")
var present: [String: DADisk] = [:]    // NTFS volumes that are attached
var volumes: [String: Volume] = [:]    // volumes ntfs-3g is mounting or serving
var readOnly: [String: String] = [:]   // volumes left to macOS's read-only driver, with the reason
var waitingForLogin: Set<String> = []
var shuttingDown = false

// MARK: - Small helpers

let timestamp: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func log(_ message: String) {
    FileHandle.standardError.write(Data("\(timestamp.string(from: Date())) \(message)\n".utf8))
}

func realPath(_ path: String) -> String {
    guard let p = realpath(path, nil) else { return path }
    defer { free(p) }
    return String(cString: p)
}

func bsdName(_ disk: DADisk) -> String? {
    DADiskGetBSDName(disk).map { String(cString: $0) }
}

func describe(_ disk: DADisk) -> [String: Any] {
    (DADiskCopyDescription(disk) as? [String: Any]) ?? [:]
}

func isNTFS(_ d: [String: Any]) -> Bool {
    (d[kDADiskDescriptionVolumeKindKey as String] as? String) == "ntfs"
}

func handled(_ disk: DADisk) -> Bool {
    guard let only = onlyDisks else { return true }
    return wholeDiskName(disk).map(only.contains) ?? false
}

func volumePath(_ d: [String: Any]) -> URL? {
    d[kDADiskDescriptionVolumePathKey as String] as? URL
}

func isDiskImage(_ d: [String: Any]) -> Bool {
    (d[kDADiskDescriptionDeviceModelKey as String] as? String)?.trimmingCharacters(in: .whitespaces) == "Disk Image"
}

/// Seconds since the disk was attached. (Disk Arbitration sets this key but doesn't declare it;
/// without it every mount counts as late, which still ends up read-write.)
func age(_ d: [String: Any]) -> TimeInterval {
    guard let t = d["DAAppearanceTime"] as? Double else { return .infinity }
    return CFAbsoluteTimeGetCurrent() - t
}

func wholeDiskName(_ disk: DADisk) -> String? {
    DADiskCopyWholeDisk(disk).flatMap(bsdName)
}

func dissent(_ status: Int, _ message: String) -> Unmanaged<DADissenter> {
    Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, DAReturn(truncatingIfNeeded: status), message as CFString))
}

/// The user at the Mac's screen. The volume is mounted as them so it's theirs to write to and eject.
func consoleUser() -> (name: String, uid: uid_t, gid: gid_t)? {
    if !isRoot { return (NSUserName(), getuid(), getgid()) }
    var uid: uid_t = 0, gid: gid_t = 0
    guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) as String?,
          name != "loginwindow", uid != 0 else { return nil }
    return (name, uid, gid)
}

func isMountPoint(_ path: String) -> Bool {
    var s = statfs()
    guard statfs(path, &s) == 0 else { return false }
    let on = withUnsafeBytes(of: &s.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    return on == path
}

/// A volume name that is safe as a folder name and inside ntfs-3g's comma-separated options.
func cleanName(_ raw: String?) -> String {
    var name = (raw ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        .map(String.init).joined()
    name = name.replacingOccurrences(of: "/", with: ":")   // Finder shows ":" as "/"
        .replacingOccurrences(of: ",", with: " ")
        .trimmingCharacters(in: .whitespaces)
    return (name.isEmpty || name == "." || name == "..") ? "NTFS" : name
}

/// Creates /Volumes/<name> (or "<name> 1", ...) owned by the user. Never removes anything but an empty folder.
func makeMountPoint(_ name: String, uid: uid_t, gid: gid_t) -> String? {
    for i in 0..<100 {
        let path = mountRoot + "/" + (i == 0 ? name : "\(name) \(i)")
        if isMountPoint(path) { continue }
        if access(path, F_OK) == 0 && rmdir(path) != 0 { continue }   // a leftover empty folder is fine
        guard mkdir(path, 0o755) == 0 else { continue }
        if isRoot { chown(path, uid, gid) }
        return path
    }
    return nil
}

/// PID of the process holding ntfs-3g's write lock on the device, if any.
/// The service may open a disk only with Full Disk Access. Without it ntfs-3g's open fails with
/// EPERM, which ntfs-3g reports as a hibernated volume, so this is checked first.
func accessBlocked(_ bsd: String) -> Bool {
    let fd = open("/dev/\(bsd)", O_RDONLY | O_NONBLOCK)
    if fd >= 0 { close(fd); return false }
    return errno == EPERM
}

func lockHolder(_ bsd: String) -> pid_t? {
    let fd = open("/dev/\(bsd)", O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var fl = flock()
    fl.l_type = Int16(F_WRLCK)
    fl.l_whence = Int16(SEEK_SET)
    guard fcntl(fd, F_GETLK, &fl) == 0, fl.l_type != Int16(F_UNLCK), fl.l_pid > 0 else { return nil }
    return fl.l_pid
}

/// Command-line arguments of another process (to find an adopted ntfs-3g's mount point).
func arguments(of pid: pid_t) -> [String] {
    var mib = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
    var buf = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return [] }
    let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
    var i = 4
    while i < size && buf[i] != 0 { i += 1 }   // executable path
    while i < size && buf[i] == 0 { i += 1 }   // padding
    var args: [String] = []
    while args.count < argc && i < size {
        let start = i
        while i < size && buf[i] != 0 { i += 1 }
        args.append(String(decoding: buf[start..<i], as: UTF8.self))
        i += 1
    }
    return args
}

func notify(_ title: String, _ message: String) {
    guard isRoot, let user = consoleUser() else { return }
    let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["asuser", "\(user.uid)", "/usr/bin/sudo", "-u", user.name, "/usr/bin/osascript", "-e",
                   "display notification \"\(esc(message))\" with title \"\(esc(title))\""]
    try? p.run()
}

func saveState() {
    var lines: [String] = []
    for v in volumes.values.sorted(by: { $0.bsd < $1.bsd }) {
        if let why = v.readOnlyReason {
            lines.append("\(v.bsd)\tread-only\t\(v.mountPoint)\t\(why)")
        } else {
            lines.append("\(v.bsd)\t\(v.mounted ? "read-write" : "mounting")\t\(v.mountPoint)")
        }
    }
    for (bsd, why) in readOnly.sorted(by: { $0.key < $1.key }) {
        let path = present[bsd].flatMap { volumePath(describe($0))?.path } ?? "not mounted"
        lines.append("\(bsd)\tread-only\t\(path)\t\(why)")
    }
    for bsd in waitingForLogin.sorted() { lines.append("\(bsd)\twaiting\tmounts when someone logs in") }
    try? (lines.joined(separator: "\n") + "\n").write(toFile: stateFile, atomically: true, encoding: .utf8)
}

// MARK: - Mounting

func mount(_ disk: DADisk) {
    guard !shuttingDown, let bsd = bsdName(disk), present[bsd] != nil,
          volumes[bsd] == nil, readOnly[bsd] == nil else { return }
    let desc = describe(disk)
    guard isNTFS(desc), volumePath(desc) == nil else { return }

    guard let user = consoleUser() else {
        if waitingForLogin.insert(bsd).inserted {
            log("\(bsd): nobody is logged in; it will be mounted after login")
            saveState()
        }
        return
    }
    waitingForLogin.remove(bsd)

    // Still served by ntfs-3g from before the service restarted? Then adopt it and never open the disk twice.
    if let pid = lockHolder(bsd) {
        let args = arguments(of: pid)
        let mp = args.count > 2 ? args[2] : ""
        let v = Volume(bsd: bsd, disk: disk, name: cleanName(desc[kDADiskDescriptionVolumeNameKey as String] as? String), mountPoint: mp)
        v.pid = pid
        v.mounted = isMountPoint(mp)
        volumes[bsd] = v
        watchExit(v)
        log("\(bsd): already served by ntfs-3g (pid \(pid)) at \(mp)")
        saveState()
        return
    }

    let name = cleanName(desc[kDADiskDescriptionVolumeNameKey as String] as? String)
    if accessBlocked(bsd) {
        log("\(bsd): macOS denied access to the disk; ntfsrw needs Full Disk Access")
        fallBackToReadOnly(disk, bsd, name, needsFullDiskAccess)
        return
    }
    guard let mp = makeMountPoint(name, uid: user.uid, gid: user.gid) else {
        log("\(bsd): couldn't create a mount point for \"\(name)\" in \(mountRoot)")
        fallBackToReadOnly(disk, bsd, name, "Couldn't create a folder for it in \(mountRoot).")
        return
    }

    let v = Volume(bsd: bsd, disk: disk, name: name, mountPoint: mp)
    let options = [
        "volname=\(name)",
        "uid=\(user.uid)", "gid=\(user.gid)", "umask=022",   // same owner and modes macOS's driver shows
        "windows_names",                 // refuse file names Windows couldn't open
        "streams_interface=openxattr",   // keep macOS extended attributes (as NTFS streams)
        "openmacfuse_xattr=adfile",      // ...without writing ._ files to the drive
        "openmacfuse_case=insensitive",  // like Windows and APFS
        "noatime", "nodev", "nosuid", "no_detach",
    ].joined(separator: ",")

    let p = Process()
    p.executableURL = URL(fileURLWithPath: ntfs3gPath)
    p.arguments = ["/dev/\(bsd)", mp, "-o", options]
    var penv = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": "/private/tmp"]
    if isRoot {
        penv["NTFSRW_RUN_AS_UID"] = "\(user.uid)"   // ntfs-3g opens the disk as root, then mounts as the user
        penv["NTFSRW_RUN_AS_GID"] = "\(user.gid)"
    }
    p.environment = penv

    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    out.fileHandleForReading.readabilityHandler = { h in
        let data = h.availableData
        guard !data.isEmpty else { h.readabilityHandler = nil; return }
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        for line in lines { log("\(bsd): ntfs-3g: \(line)") }
        let text = lines.joined(separator: "\n")
        queue.async { if v.output.count < 16_384 { v.output += text + "\n" } }
    }
    // Give the output a moment to arrive before acting on the exit.
    p.terminationHandler = { proc in
        queue.asyncAfter(deadline: .now() + 0.3) { finished(v, status: proc.terminationStatus) }
    }

    do {
        try p.run()
    } catch {
        rmdir(mp)
        log("\(bsd): couldn't start \(ntfs3gPath): \(error.localizedDescription)")
        fallBackToReadOnly(disk, bsd, name, "The ntfs-3g driver is missing. Reinstall ntfsrw.")
        return
    }
    v.process = p
    v.pid = p.processIdentifier
    volumes[bsd] = v
    log("\(bsd): mounting \"\(name)\" read-write at \(mp)")
    saveState()
    waitForMount(v, until: Date().addingTimeInterval(120))
}

func waitForMount(_ v: Volume, until deadline: Date) {
    guard volumes[v.bsd] === v, !v.mounted, !v.stopping else { return }
    if isMountPoint(v.mountPoint) {
        v.mounted = true
        // Give ntfs-3g's messages a moment to arrive, then check what kind of mount it made.
        queue.asyncAfter(deadline: .now() + 0.3) {
            var s = statfs()
            if statfs(v.mountPoint, &s) == 0, s.f_flags & UInt32(MNT_RDONLY) != 0 {
                let why = v.output.contains("hibernated") ? exitReasons[14]!
                    : "ntfs-3g could only mount it read-only. Details are in /var/log/ntfsrw.log."
                v.readOnlyReason = why
                log("\(v.bsd): mounted READ-ONLY at \(v.mountPoint): \(why)")
                notify("\(v.name) is read-only", why)
            } else {
                log("\(v.bsd): mounted read-write at \(v.mountPoint)")
            }
            saveState()
        }
    } else if Date() > deadline {
        log("\(v.bsd): mount timed out")
        v.timedOut = true
        stop(v, force: true)
    } else {
        queue.asyncAfter(deadline: .now() + 0.2) { waitForMount(v, until: deadline) }
    }
}

/// For an adopted ntfs-3g (not our child), learn about its exit through kqueue.
func watchExit(_ v: Volume) {
    let src = DispatchSource.makeProcessSource(identifier: v.pid, eventMask: .exit, queue: queue)
    src.setEventHandler { src.cancel(); finished(v, status: 0) }
    src.resume()
    if kill(v.pid, 0) != 0 { src.cancel(); finished(v, status: 0) }   // exited before we started watching
}

func finished(_ v: Volume, status: Int32) {
    guard volumes[v.bsd] === v else { return }
    volumes[v.bsd] = nil
    if isMountPoint(v.mountPoint) { unmount(v.mountPoint, MNT_FORCE) }   // never leave a dead mount behind
    if !v.mountPoint.isEmpty { rmdir(v.mountPoint) }

    if v.mounted || (v.stopping && !v.timedOut) {
        log("\(v.bsd): unmounted" + (status == 0 ? "" : " (ntfs-3g exit status \(status))"))
    } else if !shuttingDown, present[v.bsd] != nil {
        let lastLine = v.output.split(whereSeparator: \.isNewline).last.map(String.init)
        let why = v.timedOut ? "ntfs-3g took too long to mount it."
            : exitReasons[status] ?? lastLine ?? "ntfs-3g exit status \(status)."
        log("\(v.bsd): couldn't mount read-write: \(why)")
        fallBackToReadOnly(v.disk, v.bsd, v.name, why)
    }

    if v.ejectWhenDone, let whole = DADiskCopyWholeDisk(v.disk), let wholeName = bsdName(whole),
       !volumes.values.contains(where: { wholeDiskName($0.disk) == wholeName }) {
        log("\(wholeName): ejecting")
        DADiskEject(whole, DADiskEjectOptions(kDADiskEjectOptionDefault), nil, nil)
    }
    saveState()
    if shuttingDown && volumes.isEmpty { exit(0) }
}

func fallBackToReadOnly(_ disk: DADisk, _ bsd: String, _ name: String, _ why: String) {
    readOnly[bsd] = why
    saveState()
    DADiskMount(disk, nil, DADiskMountOptions(kDADiskMountOptionDefault), nil, nil)
    notify("\(name) is read-only", why)
}

/// Asks ntfs-3g to unmount (it flushes everything to the disk first).
func stop(_ v: Volume, force: Bool) {
    v.stopping = true
    guard v.pid > 0, kill(v.pid, 0) == 0 else { finished(v, status: 0); return }
    if force && isMountPoint(v.mountPoint) { unmount(v.mountPoint, MNT_FORCE) }
    kill(v.pid, SIGTERM)
    let pid = v.pid
    queue.asyncAfter(deadline: .now() + (force ? 5 : 25)) {
        if volumes[v.bsd] === v, kill(pid, 0) == 0 {
            log("\(v.bsd): ntfs-3g didn't stop in time; killing it")
            kill(pid, SIGKILL)
        }
    }
}

// MARK: - Disk Arbitration callbacks

func bsd(_ disk: DADisk) -> String { bsdName(disk) ?? "?" }

let onUnmounted: DADiskUnmountCallback = { disk, dissenter, _ in
    if let dissenter {
        let name = cleanName(describe(disk)[kDADiskDescriptionVolumeNameKey as String] as? String)
        let why = (DADissenterGetStatusString(dissenter) as String?) ?? "it's in use"
        log("\(bsd(disk)): couldn't unmount the read-only mount (\(why)); leaving it read-only")
        if let b = bsdName(disk) { readOnly[b] = "Files on it were open. Eject it and plug it back in." }
        notify("\(name) is still read-only", "Files on it are open. Eject it and plug it back in to make it writable.")
        saveState()
    } else {
        mount(disk)
    }
}

/// A volume macOS mounted read-only: unmount it and mount it read-write.
func takeOver(_ disk: DADisk, _ bsd: String, _ path: URL) {
    guard readOnly[bsd] == nil, volumes[bsd] == nil, !shuttingDown else { return }
    log("\(bsd): \(path.path) is mounted read-only by macOS; switching it to read-write")
    DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionDefault), onUnmounted, nil)
}

let onAppeared: DADiskAppearedCallback = { disk, _ in
    guard handled(disk), let bsd = bsdName(disk) else { return }
    let desc = describe(disk)
    guard isNTFS(desc) else { return }
    present[bsd] = disk
    if let path = volumePath(desc) {
        takeOver(disk, bsd, path)   // mounted before the service started
    } else if lockHolder(bsd) != nil {
        // Still served by ntfs-3g from before the service restarted.
        mount(disk)
    }
    // Otherwise macOS asks to mount it (onMountApproval), unless it was attached with "don't mount"
    // or ejected in Finder, in which case it stays unmounted.
}

let onMountApproval: DADiskMountApprovalCallback = { disk, _ in
    let desc = describe(disk)
    guard handled(disk), let bsd = bsdName(disk), isNTFS(desc), readOnly[bsd] == nil, !shuttingDown else { return nil }
    present[bsd] = disk
    if volumes[bsd] == nil {
        // A refused mount shows as an error in whatever asked for it, and hdiutil gives up on the
        // image. So only the automatic mount right after a disk is plugged in, which nothing shows,
        // is refused. Anything else (Disk Utility, diskutil mount, disk images) gets macOS's
        // read-only mount first, and onDescriptionChanged then switches it to read-write.
        if isDiskImage(desc) || age(desc) > 20 { return nil }
        queue.async { mount(disk) }
    }
    return dissent(kDAReturnNotPermitted, "Mounting it read-write with ntfsrw instead.")
}

let onDescriptionChanged: DADiskDescriptionChangedCallback = { disk, _, _ in
    guard handled(disk), let bsd = bsdName(disk) else { return }
    let desc = describe(disk)
    guard isNTFS(desc), let path = volumePath(desc) else { return }
    present[bsd] = disk
    takeOver(disk, bsd, path)
}

let onEjectApproval: DADiskEjectApprovalCallback = { disk, _ in
    guard handled(disk), let whole = bsdName(disk) else { return nil }
    let ours = volumes.values.filter { wholeDiskName($0.disk) == whole }
    guard !ours.isEmpty else { return nil }
    log("\(whole): eject requested; unmounting its NTFS volume first")
    for v in ours {
        v.ejectWhenDone = true
        stop(v, force: false)
    }
    return dissent(kDAReturnBusy, "Saving the NTFS volume first. The disk will eject in a moment.")
}

let onDisappeared: DADiskDisappearedCallback = { disk, _ in
    guard let bsd = bsdName(disk) else { return }
    present[bsd] = nil
    readOnly[bsd] = nil
    waitingForLogin.remove(bsd)
    if let v = volumes[bsd] {
        log("\(bsd): the disk was disconnected while mounted (eject it first next time)")
        stop(v, force: true)
    }
    saveState()
}

// MARK: - Commands

func runDaemon() -> Never {
    guard FileManager.default.isExecutableFile(atPath: ntfs3gPath) else {
        log("ntfs-3g not found at \(ntfs3gPath)")
        exit(1)
    }
    log("ntfsrw \(version) starting (mounts in \(mountRoot))")

    guard let session = DASessionCreate(kCFAllocatorDefault) else {
        log("couldn't connect to Disk Arbitration")
        exit(1)
    }
    let ntfsOnly = [kDADiskDescriptionVolumeKindKey as String: "ntfs"] as CFDictionary
    let wholeDisks = [kDADiskDescriptionMediaWholeKey as String: true] as CFDictionary
    DARegisterDiskAppearedCallback(session, ntfsOnly, onAppeared, nil)
    DARegisterDiskDisappearedCallback(session, nil, onDisappeared, nil)
    DARegisterDiskMountApprovalCallback(session, ntfsOnly, onMountApproval, nil)
    DARegisterDiskDescriptionChangedCallback(session, ntfsOnly,
        [kDADiskDescriptionVolumePathKey] as CFArray, onDescriptionChanged, nil)
    DARegisterDiskEjectApprovalCallback(session, wholeDisks, onEjectApproval, nil)
    DASessionSetDispatchQueue(session, queue)

    // launchd sends SIGTERM on shutdown and uninstall: unmount everything cleanly, then exit.
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    var signalSources: [DispatchSourceSignal] = []
    for sig in [SIGTERM, SIGINT] {
        let s = DispatchSource.makeSignalSource(signal: sig, queue: queue)
        s.setEventHandler {
            guard !shuttingDown else { return }
            shuttingDown = true
            log("stopping: unmounting \(volumes.count) volume(s)")
            if volumes.isEmpty { exit(0) }
            for v in volumes.values { stop(v, force: false) }
        }
        s.resume()
        signalSources.append(s)
    }

    // Disks attached before anyone logged in get mounted once someone does, and disks macOS kept
    // from the service switch to read-write once Full Disk Access is turned on.
    let retryTimer = DispatchSource.makeTimerSource(queue: queue)
    retryTimer.schedule(deadline: .now() + 5, repeating: 5)
    retryTimer.setEventHandler {
        for bsd in waitingForLogin { if let d = present[bsd] { mount(d) } }
        for (bsd, why) in readOnly where why == needsFullDiskAccess {
            guard let d = present[bsd], !accessBlocked(bsd) else { continue }
            log("\(bsd): Full Disk Access is on now")
            readOnly[bsd] = nil
            saveState()
            if let path = volumePath(describe(d)) { takeOver(d, bsd, path) } else { mount(d) }
        }
    }
    retryTimer.resume()

    withExtendedLifetime((session, signalSources, retryTimer)) { dispatchMain() }
}

func printStatus() {
    guard let text = try? String(contentsOfFile: stateFile, encoding: .utf8) else {
        print("ntfsrw isn't running.")
        return
    }
    let rows = text.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    if rows.isEmpty { print("No NTFS drives connected."); return }
    for r in rows where r.count >= 3 {
        print("\(r[0])  \(r[1].padding(toLength: 10, withPad: " ", startingAt: 0))  \(r[2])" + (r.count > 3 ? "\n          \(r[3])" : ""))
    }
}

switch CommandLine.arguments.dropFirst().first ?? "status" {
case "daemon": runDaemon()
case "status": printStatus()
case "version", "--version": print("ntfsrw \(version)")
default:
    print("usage: ntfsrw [status | daemon | version]")
    exit(64)
}
