import AppKit
import ApplicationServices
import Carbon
import Combine
import LinkCore
import os

/// Display layout changes refresh the cached bounds used to clamp injected pointer motion.
private let displayReconfigured: CGDisplayReconfigurationCallBack = { _, flags, info in
    guard let info, !flags.contains(.beginConfigurationFlag) else { return }
    let controller = Unmanaged<InputController>.fromOpaque(info).takeUnretainedValue()
    if Thread.isMainThread { controller.refreshDisplays() }
    else { DispatchQueue.main.async { [weak controller] in controller?.refreshDisplays() } }
}

/// One of this Mac's monitors, as listed in the shared-display picker.
struct DisplayInfo: Equatable, Identifiable {
    let key: String
    let identity: DisplayIdentity
    var name: String
    let bounds: CGRect
    var id: String { key }
    var choice: DisplayChoice { DisplayChoice(key: key, identity: identity) }
}

/// One change of which Mac the keyboard and mouse control, and why.
struct ControlChange: Identifiable, Equatable {
    let id = UUID()
    let time: Date
    let text: String
}

/// Core Graphics capture/injection stays on the main run loop. No keystrokes are logged.
final class InputController: ObservableObject {
    var keyboardMac: Bool { roles?.localIsKeyboard == true }
    @Published private(set) var roleConfirmed = false
    @Published private(set) var rolePromptVisible = false
    @Published private(set) var roleSummary = "Connect both Macs to choose the keyboard and mouse source."
    @Published private(set) var peerName = "Other Mac"
    @Published private(set) var localAddress = ""
    @Published private(set) var peerAddress = ""
    let localName = String((Host.current().localizedName ?? ProcessInfo.processInfo.hostName).prefix(80))
    private var roles: PairRoles?
    private var deviceID: String = {
        if CommandLine.arguments.contains("--probe") { return UUID().uuidString }
        if let saved = UserDefaults.standard.string(forKey: "deviceID"), UUID(uuidString: saved) != nil { return saved }
        let id = UUID().uuidString; UserDefaults.standard.set(id, forKey: "deviceID"); return id
    }()
    @Published var switchShortcut = SwitchShortcut.defaultShortcut
    var recordingShortcut = false
    @Published private(set) var status = "Enable sharing on both Macs after granting permissions."
    @Published private(set) var remote = false
    @Published private(set) var enabled = false
    @Published private(set) var sharingRequested = false
    @Published private(set) var accessibilityGranted = false
    @Published private(set) var monitoringGranted = false
    @Published private(set) var secureInputActive = false
    /// The most recent control changes on this Mac, newest first, with the reason for each.
    @Published private(set) var recentChanges: [ControlChange] = []
    private let changeLog = Logger(subsystem: "local.EtherLink", category: "control")
    /// Receiving Mac: when the last forwarded click arrived (a menu may be open at the menu bar).
    private var lastClick: TimeInterval = -.infinity
    /// Keyboard Mac: when secure input began, to log how long it lasted.
    private var secureSince: TimeInterval?
    /// Keyboard Mac: control went back here only because of secure input, at this time. When it
    /// ends soon after, with no click here meanwhile, control returns to the other Mac.
    private var resumeAfterSecure: TimeInterval?
    /// Secure input that ends within this long after taking control back is treated as a blip.
    static let secureResumeWindow: TimeInterval = 60
    /// Keyboard Mac: when control last went back to the other Mac by itself after secure input.
    /// The switching shortcut pressed just after that was meant to get there too, not to come back.
    private var lastAutoResume: TimeInterval = -.infinity
    private var paired = false
    private var pending = false
    private var controlRequest = UUID()
    private var displayBounds: [CGRect] = []
    private var receiving = false
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var suppressedKeys = Set<UInt16>()
    private var pressed = PressedInputState()
    private var savedCursor = CGPoint.zero
    private var cursorHidden = false
    /// Where the local pointer waits while the other Mac is controlled.
    private var parkedCursor = CGPoint.zero
    private var permissionTimer: Timer?
    /// Keyboard Mac: the side of this Mac's desktop where the other Mac's screen sits (nil = off).
    var edgeSide: ScreenSide? { didSet { resetEdgePushes(); resolveSharedDisplay() } }
    /// How firm a push against the edge switches control, on this Mac and for the return.
    var pushLevel = EdgePushLevel.medium { didSet { resetEdgePushes() } }
    /// The display next to the other Mac's screen, when chosen by hand (nil = detect automatically).
    var edgeDisplayChoice: DisplayChoice? { didSet { resolveSharedDisplay() } }
    @Published private(set) var displays: [DisplayInfo] = []
    /// Explains the automatic choice, or why edge switching is paused. Empty when there is nothing to say.
    @Published private(set) var edgeDisplayNote = ""
    private var peerDisplays: [DisplayIdentity] = []
    private var sharedDisplay = SharedDisplay.Resolution.any
    private var screenObserver: NSObjectProtocol?
    /// Receiving Mac: stay awake while the keyboard Mac is in use, even when control is not here.
    var keepAwake = true { didSet { if !keepAwake && !receiving { wake.release() } } }
    /// The other Mac's screen is locked; it needs its own keyboard, Touch ID or Apple Watch.
    @Published private(set) var peerLocked = false
    private let wake = WakeKeeper()
    private var lockObservers: [NSObjectProtocol] = []
    private var lastActivityPing: TimeInterval = -.infinity
    /// Keyboard Mac: send each key's character so the other Mac can match it on its own layout.
    var translateLayouts = true
    private lazy var layout = KeyboardLayout()
    private var edgePush = EdgePushLevel.medium.push(for: .right)
    /// Keyboard Mac: the push used instead when the edge is the top of a display with a menu bar.
    private var edgeMenuPush = EdgePushLevel.medium.menuBarPush
    /// Receiving Mac: the push that returns control, set up when control arrives, and its
    /// menu-bar version for a top edge.
    private var returnPush = EdgePushLevel.medium.push(for: .left)
    private var returnMenuPush = EdgePushLevel.medium.menuBarPush
    private var lastSwitch: TimeInterval = 0
    /// Keyboard Mac: the display the pointer left from, so an edge return lands back there.
    private var crossDisplay: CGRect?
    /// Receiving Mac: its side facing the keyboard Mac (entry and return edge) for this control session.
    private var receiverEdge: ScreenSide?
    /// Receiving Mac: how each held source key was typed here, so its key-up matches its key-down.
    private var translatedKeys: [UInt16: (code: UInt16, shift: Bool?, option: Bool?, text: String?)] = [:]
    private var secureNotice = false
    private let marker: Int64 = 0x454C494E4B
    var send: ((WireMessage) -> Void)?

    init() {
        refreshDisplays()
        // Warping the pointer normally suppresses local mouse input for 0.25 s, which would drop
        // the first forwarded movements after switching. Parking needs no suppression.
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0
        CGDisplayRegisterReconfigurationCallback(displayReconfigured, Unmanaged.passUnretained(self).toOpaque())
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            lockObservers.append(DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] note in
                self?.sendLockState(note.name.rawValue == "com.apple.screenIsLocked")
            })
        }
        // Display names come from AppKit, which can update slightly after Core Graphics does.
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refreshDisplays()
        }
    }
    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        lockObservers.forEach(DistributedNotificationCenter.default().removeObserver)
        CGDisplayRemoveReconfigurationCallback(displayReconfigured, Unmanaged.passUnretained(self).toOpaque())
    }
    fileprivate func refreshDisplays() {
        var count: UInt32 = 0
        var ids: [CGDirectDisplayID] = []
        if CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 {
            ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            if CGGetActiveDisplayList(count, &ids, &count) == .success { ids = Array(ids.prefix(Int(count))) } else { ids = [] }
        }
        let screenNumber = NSDeviceDescriptionKey("NSScreenNumber")
        var found = ids.map { id -> DisplayInfo in
            let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
            let screen = NSScreen.screens.first { ($0.deviceDescription[screenNumber] as? NSNumber)?.uint32Value == id }
            return DisplayInfo(key: uuid ?? "display-\(id)",
                               identity: DisplayIdentity(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id)),
                               name: screen?.localizedName ?? "Display", bounds: CGDisplayBounds(id))
        }
        // Mirrored displays share one area; keep the first of each.
        var seen: [CGRect] = []
        found = found.filter { info in seen.contains(info.bounds) ? false : { seen.append(info.bounds); return true }() }
        // Identical monitors get a number, left to right, so the picker can tell them apart.
        let order = found.indices.sorted { (found[$0].bounds.minX, found[$0].bounds.minY) < (found[$1].bounds.minX, found[$1].bounds.minY) }
        for name in Set(found.map(\.name)) {
            let same = order.filter { found[$0].name == name }
            guard same.count > 1 else { continue }
            for (n, index) in same.enumerated() { found[index].name = "\(name) (\(n + 1))" }
        }
        displayBounds = found.map(\.bounds)
        if let crossed = crossDisplay, !displayBounds.contains(crossed) { crossDisplay = nil }
        guard found != displays else { return }
        let identitiesChanged = found.map(\.identity) != displays.map(\.identity)
        displays = found
        resolveSharedDisplay()
        if identitiesChanged { sendDisplays() }
    }
    /// Tells the other Mac whether this Mac's screen is locked, so it can say so before you switch.
    private func sendLockState(_ locked: Bool) {
        guard paired else { return }
        var message = WireMessage(.heartbeat); message.locked = locked
        send?(message)
    }
    /// Keyboard Mac: while its user is active, the other Mac is told every 20 seconds so its
    /// display does not sleep and lock while you work here.
    private func pingActivity() {
        let now = ProcessInfo.processInfo.systemUptime
        guard paired, roleConfirmed, keyboardMac, now - lastActivityPing >= 20, SystemState.secondsSinceUserInput < 30 else { return }
        lastActivityPing = now
        var message = WireMessage(.heartbeat); message.active = true
        send?(message)
    }
    /// Tells the other Mac which monitors this one has. Sent on a heartbeat, which 0.4.0 and
    /// earlier accept and ignore.
    private func sendDisplays() {
        guard paired else { return }
        var message = WireMessage(.heartbeat)
        message.displays = displays.prefix(8).map(\.identity)
        send?(message)
    }
    /// Works out which display's edge faces the other Mac: the chosen one, the only one, or the
    /// one monitor both Macs report being plugged into.
    private func resolveSharedDisplay() {
        let result = SharedDisplay.resolve(choice: edgeDisplayChoice, local: displays.map { ($0.key, $0.identity) }, peer: peerDisplays)
        sharedDisplay = result.resolution
        var note = ""
        switch result.source {
        case .chosen: break
        case .onlyDisplay: if edgeDisplayChoice != nil && displays.count == 1 { note = "The chosen display is not connected, so this Mac’s only display is used." }
        case .matchedPeer:
            if case .display(let index) = result.resolution { note = "Automatic: using \(displays[index].name), which the other Mac is also connected to." }
        case .undetected:
            note = paired ? "Automatic could not tell which display is next to the other Mac, so every display’s outer edge on that side switches. Choose the display here."
                          : "Connect to the other Mac to detect the shared display automatically, or choose it here."
        case .missing: note = "The chosen display is not connected, so edge switching is paused. Choose another display."
        }
        if edgeDisplayNote != note { edgeDisplayNote = note }
    }
    /// The display next to the other Mac, when known.
    private var sharedBounds: CGRect? {
        if case .display(let index) = sharedDisplay, index < displays.count { return displays[index].bounds }
        return nil
    }
    /// The display whose outer `side` edge the point is against, if that edge may switch control.
    private func switchingEdgeDisplay(at point: CGPoint, side: ScreenSide) -> CGRect? {
        guard sharedDisplay != .unavailable,
              let display = EdgeGeometry.outerEdgeDisplay(at: point, side: side, displays: displayBounds) else { return nil }
        if let only = sharedBounds, only != display { return nil }
        return display
    }
    /// Published values are assigned only on change so the 1-second permission poll does not redraw the window.
    private func setStatus(_ text: String) { if status != text { status = text } }

    func restoreSharingPreference() {
        if UserDefaults.standard.bool(forKey: "sharingRequested") { enable(prompt: false) }
        else { refreshPermissions() }
    }
    func enable(prompt: Bool = true) {
        sharingRequested = true
        UserDefaults.standard.set(true, forKey: "sharingRequested")
        if permissionTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tryEnable() }
            permissionTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        if prompt { requestPermissions() }
        tryEnable()
    }
    func requestPermissions() {
        refreshPermissions()
        if !accessibilityGranted {
            let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(prompt)
        }
        if !monitoringGranted { _ = CGRequestListenEventAccess() }
    }
    private func refreshPermissions() {
        let accessibility = AXIsProcessTrusted(), monitoring = CGPreflightListenEventAccess(), secure = IsSecureEventInputEnabled()
        if accessibilityGranted != accessibility { accessibilityGranted = accessibility }
        if monitoringGranted != monitoring { monitoringGranted = monitoring }
        if secureInputActive != secure { secureInputActive = secure; secureInputChanged(secure) }
    }
    /// Keyboard Mac: logs each secure-input change with the app responsible, and tells the other
    /// Mac so it appears in both logs.
    private func secureInputChanged(_ on: Bool) {
        guard keyboardMac else { secureSince = nil; return }
        let now = ProcessInfo.processInfo.systemUptime
        let text: String
        if on { secureSince = now; text = "secure input on in \(SystemState.secureInputDetails())" }
        else { text = "secure input off" + (secureSince.map { String(format: " after %.0f s", now - $0) } ?? ""); secureSince = nil }
        record("This Mac: \(text)")
        if paired { var message = WireMessage(.heartbeat); message.secure = String(text.prefix(240)); send?(message) }
    }
    private func tryEnable() {
        refreshPermissions()
        pingActivity()
        guard sharingRequested else { return }
        if !accessibilityGranted || !monitoringGranted {
            if enabled { removeTap(why: "Accessibility or Input Monitoring permission was lost") }
            let missing = [accessibilityGranted ? nil : "Accessibility", monitoringGranted ? nil : "Input Monitoring"].compactMap { $0 }.joined(separator: " and ")
            setStatus("Waiting for \(missing). Enable EtherLink in Privacy & Security. Sharing will start automatically when macOS reports access. If both toggles are already on, their entries may belong to an older build: remove EtherLink from both lists with the minus button, add /Applications/EtherLink.app with the plus button, then reopen it.")
            return
        }
        // Secure input only matters on the keyboard Mac: macOS then hides its keystrokes from the
        // event tap, so they would go to the local app instead of the other Mac. The receiving Mac
        // can still type into its own password fields, because posted events are not blocked.
        if secureInputActive && keyboardMac {
            if remote || pending {
                returnLocal(why: "secure input turned on in \(SystemState.secureInputOwner() ?? "another app") on \(localName)")
                resumeAfterSecure = ProcessInfo.processInfo.systemUptime
            }
            secureNotice = true
            setStatus("Secure input is on in \(SystemState.secureInputOwner() ?? "another app") on this Mac, so macOS hides its keystrokes. Control stays here until it ends: leave the password field, or turn off Secure Keyboard Entry in Terminal’s menu.")
        } else if secureNotice {
            secureNotice = false
            setStatus("Secure input ended. Ready to switch control.")
            if let since = resumeAfterSecure, ProcessInfo.processInfo.systemUptime - since < Self.secureResumeWindow,
               !remote, !pending, paired, roleConfirmed, enabled {
                resumeAfterSecure = nil
                lastAutoResume = ProcessInfo.processInfo.systemUptime
                toggle(why: "secure input ended")
                record("Control resumed on \(peerName) after secure input ended")
                return
            }
        }
        guard tap == nil else { return }
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            return Unmanaged<InputController>.fromOpaque(context).takeUnretainedValue().capture(type, event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            status = "Could not enable input capture. Check Accessibility and Input Monitoring permissions, then reopen EtherLink."
            return
        }
        self.tap = tap
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        enabled = true
        status = roleConfirmed ? (keyboardMac ? "Ready. Your switching shortcut changes control; Control–Option–Escape returns here." : "Ready to receive input from the Keyboard Mac.") : "Permissions ready. Choose the keyboard and mouse source on either Mac."
    }

    private func removeTap(why: String) {
        returnLocal(why: why)
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil; enabled = false
    }
    func disable() {
        sharingRequested = false
        UserDefaults.standard.set(false, forKey: "sharingRequested")
        permissionTimer?.invalidate(); permissionTimer = nil
        removeTap(why: "sharing was disabled")
        status = "Sharing disabled. Keyboard and mouse control this Mac."
    }
    /// Restore input on app exit without forgetting the user's enable choice.
    func terminate() {
        permissionTimer?.invalidate(); permissionTimer = nil
        removeTap(why: "EtherLink quit")
        UserDefaults.standard.set(sharingRequested, forKey: "sharingRequested")
    }
    func connected(coordinator: Bool, localAddress: String, peerAddress: String) {
        paired = true
        self.localAddress = localAddress; self.peerAddress = peerAddress
        roles = PairRoles(localID: deviceID, localName: localName, coordinator: coordinator)
        syncRoleUI(); send?(roles!.hello)
        sendDisplays(); resolveSharedDisplay()
        sendLockState(SystemState.screenLocked)
    }
    func disconnected(reason: String? = nil) {
        if remote || pending || receiving { record("Control returned to \(keyboardMac ? "this Mac" : peerName): the connection ended (\(reason ?? "disconnected"))") }
        paired = false; pending = false
        peerDisplays = []; resolveSharedDisplay()
        if peerLocked { peerLocked = false }
        wake.release(); lastActivityPing = -.infinity
        restoreCursor(); releaseInjected(); receiving = false
        roles = nil; syncRoleUI()
        if enabled { status = "Connection lost. Keyboard and mouse control this Mac." }
    }
    private func pauseForRoleSetup() {
        pending = false; restoreCursor(); releaseInjected(); receiving = false
    }
    func requestRoleSetup() {
        guard var roles else { status = "Pair the Macs before choosing the keyboard source."; return }
        returnLocal(why: "keyboard source setup started"); pauseForRoleSetup()
        let messages = roles.requestSetup(); self.roles = roles; syncRoleUI()
        messages.forEach { send?($0) }
    }
    func chooseKeyboardSource(here: Bool) {
        guard var roles else { return }
        let messages = roles.choose(local: here); self.roles = roles; syncRoleUI()
        messages.forEach { send?($0) }
    }
    func cancelRoleSetup() {
        guard var roles else { return }
        let messages = roles.cancel(); self.roles = roles; syncRoleUI()
        messages.forEach { send?($0) }
    }
    private func syncRoleUI() {
        let wasPrompt = rolePromptVisible
        roleConfirmed = roles?.isConfirmed == true
        rolePromptVisible = roles?.needsChoice == true
        peerName = roles?.peerName ?? "Other Mac"
        if roleConfirmed {
            roleSummary = keyboardMac ? "Keyboard and mouse source: this Mac (\(localName)). \(peerName) receives forwarded input." : "Keyboard and mouse source: \(peerName). This Mac receives forwarded input."
            if enabled { status = keyboardMac ? "Ready to switch control." : "Ready to receive input." }
            if !CommandLine.arguments.contains("--probe"), let peerID = roles?.peerID, let sourceID = roles?.confirmedSourceID {
                var saved = UserDefaults.standard.dictionary(forKey: "confirmedKeyboardSources") as? [String:String] ?? [:]
                saved[peerID] = sourceID; UserDefaults.standard.set(saved, forKey: "confirmedKeyboardSources")
            }
        } else if paired {
            roleSummary = rolePromptVisible ? "Choose which Mac receives input through your keyboard/mouse or monitor USB hub. Answer on either screen." : "No confirmed keyboard source. Choose the source on either Mac to continue."
            if enabled { status = "Sharing is paused until the keyboard and mouse source is confirmed." }
        } else { roleSummary = "Connect both Macs to choose the keyboard and mouse source." }
        if rolePromptVisible && !wasPrompt, let app = NSApp {
            app.activate(ignoringOtherApps: true)
            for window in app.windows where window.canBecomeMain { window.deminiaturize(nil); window.makeKeyAndOrderFront(nil) }
        }
    }
    func receive(_ message: WireMessage) throws {
        if message.kind.isRoleMessage {
            guard var roles else { throw LinkError.invalid("Role setup arrived before connection.") }
            if [.roleSetupRequest, .rolePrompt, .roleAssignment, .roleCancel].contains(message.kind) {
                if remote || pending || receiving { record("Control returned: keyboard source setup started on \(peerName)") }
                pauseForRoleSetup()
            }
            let saved = UserDefaults.standard.dictionary(forKey: "confirmedKeyboardSources") as? [String:String] ?? [:]
            let outgoing = try roles.receive(message, savedSourceID: saved[message.deviceID ?? ""])
            self.roles = roles; syncRoleUI(); outgoing.forEach { send?($0) }
            return
        }
        switch message.kind {
        case .heartbeat:
            if let list = message.displays { peerDisplays = list; resolveSharedDisplay() }
            if let locked = message.locked, locked != peerLocked {
                peerLocked = locked
                if keyboardMac, enabled {
                    status = locked ? "\(peerName) is locked. Unlock it with its own keyboard, Touch ID or Apple Watch; macOS ignores forwarded typing at the lock screen."
                                    : "\(peerName) is unlocked."
                }
            }
            if message.active == true, keepAwake, roleConfirmed, !keyboardMac { wake.noteActivity() }
            if let secure = message.secure, !keyboardMac { record("\(peerName): \(secure)") }
        case .takeControl:
            guard roleConfirmed, !keyboardMac, enabled, AXIsProcessTrusted() else {
                var denied = WireMessage(.denied)
                denied.reason = "\(localName) is not ready. Click Enable sharing there and grant Accessibility and Input Monitoring."
                send?(denied); return
            }
            releaseInjected(); receiving = true
            wake.noteActivity(force: true)   // wakes the display if it had gone to sleep
            translatedKeys.removeAll(); lastSwitch = ProcessInfo.processInfo.systemUptime
            receiverEdge = message.edge.flatMap(ScreenSide.init(rawValue:))?.opposite
            if let side = receiverEdge {
                let level = message.push.flatMap(EdgePushLevel.init(rawValue:)) ?? pushLevel
                returnPush = level.push(for: side); returnMenuPush = level.menuBarPush
            }
            // The pointer arrives on the display next to the keyboard Mac, when that is known.
            if let side = receiverEdge, let position = message.position,
               let display = sharedBounds ?? EdgeGeometry.extremeDisplay(side: side, displays: displayBounds) {
                moveInjectedPointer(to: EdgeGeometry.point(on: display, side: side, position: position))
            }
            status = "Receiving keyboard and mouse. Control–Option–Escape returns control to the Keyboard Mac."
            record("\(peerName) took control" + (message.edge != nil && message.position != nil ? " through its screen edge" : ""))
            var granted = WireMessage(.granted)
            if SystemState.screenLocked {
                granted.reason = "\(localName) is locked. macOS may ignore forwarded typing at the lock screen; unlock it with its own keyboard, Touch ID or Apple Watch."
            }
            send?(granted)
        case .granted:
            guard roleConfirmed, keyboardMac, pending, enabled else { send?(.init(.releaseControl)); return }
            pending = false; remote = true; lastSwitch = ProcessInfo.processInfo.systemUptime
            savedCursor = CGEvent(source: nil)?.location ?? .zero
            record("Controlling \(peerName)" + (crossDisplay != nil ? " (through the screen edge)" : " (shortcut or button)"))
            releaseLocalModifiers()
            parkCursor()
            status = message.reason ?? "Controlling \(peerName). Control–Option–Escape always returns here."
        case .denied:
            pending = false
            status = message.reason ?? "Other Mac is not ready. Click Enable sharing there and grant Accessibility and Input Monitoring."
        case .releaseControl:
            guard !keyboardMac else { return }
            if receiving { record("\(peerName) took control back: \(message.reason ?? "no reason given (older version)")") }
            releaseInjected(); receiving = false; status = "Ready to receive input."
        case .returnControl:
            guard keyboardMac else { return }
            // An edge return puts the pointer back on the edge it crossed, at the matching position.
            if remote, let position = message.position, let side = edgeSide,
               let display = crossDisplay ?? sharedBounds ?? EdgeGeometry.extremeDisplay(side: side, displays: displayBounds) {
                savedCursor = EdgeGeometry.point(on: display, side: side, position: position)
            }
            // Recorded here with the other Mac's reason; nothing is sent back.
            let active = remote || pending
            if active { record("\(peerName) returned control: \(message.reason ?? "no reason given (older version)")") }
            pending = false; resetEdgePushes(); lastSwitch = ProcessInfo.processInfo.systemUptime
            restoreCursor()
            if enabled { status = "Keyboard and mouse control this Mac." }
        case .input:
            guard roleConfirmed, !keyboardMac, receiving, enabled, let input = message.input else { return }
            wake.noteActivity()
            try inject(input)
        default: break
        }
    }
    func toggle(edgePosition: Double? = nil, why: String = "the Switch button or menu") {
        if remote || pending { returnLocal(why: why); return }
        guard roleConfirmed, keyboardMac, paired, enabled else {
            status = "Pair both Macs, choose the keyboard source on either screen, and enable sharing on both before switching."; return
        }
        guard !IsSecureEventInputEnabled() else {
            status = "Secure input is on in \(SystemState.secureInputOwner() ?? "another app") on this Mac, so macOS hides its keystrokes. Leave the password field, or turn off Secure Keyboard Entry in Terminal’s menu, then switch."
            return
        }
        if edgePosition == nil { crossDisplay = nil }
        resumeAfterSecure = nil
        let request = UUID(); controlRequest = request
        pending = true; status = "Requesting control of \(peerName)…"
        var take = WireMessage(.takeControl)
        take.edge = edgeSide?.rawValue   // also lets the other Mac return control through its edge
        take.position = edgePosition
        take.push = pushLevel.rawValue
        send?(take)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            // Only the request that armed this timer may time out; a later request has its own.
            guard let self, self.pending, self.controlRequest == request else { return }
            self.pending = false; self.send?(.init(.releaseControl))
            self.record("\(self.peerName) did not accept control within 3 seconds")
            self.status = "The Other Mac did not accept control. Check Enable sharing and permissions there."
        }
    }
    /// Hands control back to the keyboard Mac. `why` says what caused it; it is shown in the window,
    /// written to the system log, and sent to the other Mac so both record the same reason.
    func returnLocal(edgePosition: Double? = nil, why: String) {
        let active = remote || pending || receiving
        pending = false; resetEdgePushes(); lastSwitch = ProcessInfo.processInfo.systemUptime
        if keyboardMac {
            var message = WireMessage(.releaseControl); message.reason = String(why.prefix(240))
            if paired { send?(message) }; restoreCursor()
        } else {
            releaseInjected(); receiving = false; receiverEdge = nil
            var message = WireMessage(.returnControl); message.position = edgePosition; message.reason = String(why.prefix(240))
            if paired { send?(message) }
        }
        if active { record("Control returned to \(keyboardMac ? "this Mac" : peerName): \(why)") }
        if enabled { status = keyboardMac ? "Keyboard and mouse control this Mac." : "Ready to receive input." }
    }
    /// Notes a control change in the window's list and in the system log (Console, or
    /// `/usr/bin/log show --predicate 'subsystem == "local.EtherLink"'`). Never called per input event.
    func record(_ text: String) {
        changeLog.notice("\(text, privacy: .public)")
        recentChanges.insert(ControlChange(time: Date(), text: text), at: 0)
        if recentChanges.count > 20 { recentChanges.removeLast(recentChanges.count - 20) }
    }
    /// Hides the local pointer and holds it at a resting spot while the other Mac is controlled.
    /// An event tap sees each movement only after macOS has already moved the pointer, so the
    /// pointer is put back on every mouse event; hiding it is what makes that invisible.
    private func parkCursor() {
        parkedCursor = Self.restingPoint(displays: displayBounds, near: savedCursor)
        CGWarpMouseCursorPosition(parkedCursor)
        CGAssociateMouseAndMouseCursorPosition(0)
        if !cursorHidden { SystemState.allowBackgroundCursorHiding(); CGDisplayHideCursor(CGMainDisplayID()); cursorHidden = true }
    }
    /// Halfway down the right-hand edge of the desktop: away from hot corners, the menu bar and a
    /// bottom Dock, and with no display beyond it for the pointer to slip onto.
    static func restingPoint(displays: [CGRect], near point: CGPoint) -> CGPoint {
        let display = EdgeGeometry.extremeDisplay(side: .right, displays: displays)
            ?? displays.first { $0.contains(point) } ?? CGDisplayBounds(CGMainDisplayID())
        return CGPoint(x: display.maxX - 1, y: display.midY)
    }
    private func holdParkedCursor(_ event: CGEvent) {
        CGAssociateMouseAndMouseCursorPosition(0)
        let at = event.location
        if abs(at.x - parkedCursor.x) > 1 || abs(at.y - parkedCursor.y) > 1 { CGWarpMouseCursorPosition(parkedCursor) }
    }
    private func restoreCursor() {
        if remote {
            CGAssociateMouseAndMouseCursorPosition(1)
            CGWarpMouseCursorPosition(savedCursor)
        }
        if cursorHidden { CGDisplayShowCursor(CGMainDisplayID()); cursorHidden = false }
        remote = false
    }
    private func capture(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            returnLocal(why: type == .tapDisabledByTimeout ? "macOS paused input capture because EtherLink did not respond in time" : "macOS paused input capture for secure user input")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            status = "Input capture was interrupted. Control returned locally."
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == marker { return Unmanaged.passUnretained(event) }
        let key = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
        // Recording is scoped to the settings window, with local control restored first.
        if recordingShortcut && !remote { return Unmanaged.passUnretained(event) }
        let flags = event.flags
        let modifiers = (flags.contains(.maskControl) ? SwitchShortcut.control : 0)
            | (flags.contains(.maskAlternate) ? SwitchShortcut.option : 0)
            | (flags.contains(.maskShift) ? SwitchShortcut.shift : 0)
            | (flags.contains(.maskCommand) ? SwitchShortcut.command : 0)
        let emergency = SwitchShortcut.emergency.matches(keyCode: key, modifiers: modifiers)
        let switching = keyboardMac && switchShortcut.matches(keyCode: key, modifiers: modifiers)
        if type == .keyDown, emergency || switching {
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                if emergency { returnLocal(why: "Control–Option–Escape") }
                else if (remote || pending), ProcessInfo.processInfo.systemUptime - lastAutoResume < 2 {
                    // Already on its way to the other Mac by itself: this press asked for the same thing.
                } else { toggle(why: "the switching shortcut") }
            }
            suppressedKeys.insert(key); return nil
        }
        if type == .keyUp, suppressedKeys.remove(key) != nil { return nil }
        if type == .mouseMoved, keyboardMac, !remote, !pending { checkEdgeCrossing(event) }
        if keyboardMac, !remote, [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type) {
            lastClick = ProcessInfo.processInfo.systemUptime; edgeMenuPush.reset()
        }
        // A click here means this Mac is in use again: no automatic return to the other Mac. Typing
        // does not count: the keyboard is plugged into this Mac, so keys pressed during a blip were
        // meant for the other Mac.
        if keyboardMac, !remote, resumeAfterSecure != nil, [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type) {
            resumeAfterSecure = nil
        }
        guard keyboardMac, remote else { return Unmanaged.passUnretained(event) }
        var p = InputPacket(kind: .move)
        p.key = key; p.flags = event.flags.rawValue
        p.autorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        p.button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        p.clicks = min(4, max(0, Int(event.getIntegerValueField(.mouseEventClickState))))
        switch type {
        case .keyDown: p.kind = .keyDown
        case .keyUp: p.kind = .keyUp
        case .flagsChanged: p.kind = .flags
        case .mouseMoved: p.kind = .move
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: p.kind = .drag
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: p.kind = .buttonDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: p.kind = .buttonUp
        case .scrollWheel:
            p.kind = .scroll; p.precise = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            p.dx = event.getDoubleValueField(p.precise ? .scrollWheelEventPointDeltaAxis2 : .scrollWheelEventDeltaAxis2)
            p.dy = event.getDoubleValueField(p.precise ? .scrollWheelEventPointDeltaAxis1 : .scrollWheelEventDeltaAxis1)
            p.phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
            p.momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        default: return Unmanaged.passUnretained(event)
        }
        if [.move, .drag, .buttonDown, .buttonUp].contains(p.kind) { holdParkedCursor(event) }
        if p.kind == .move || p.kind == .drag {
            p.dx = event.getDoubleValueField(.mouseEventDeltaX); p.dy = event.getDoubleValueField(.mouseEventDeltaY)
        }
        if p.kind != .keyDown && p.kind != .keyUp && p.kind != .flags { p.key = 0 }
        if translateLayouts, p.kind == .keyDown || p.kind == .keyUp,
           let text = layout.text(for: key, shift: flags.contains(.maskShift), option: flags.contains(.maskAlternate),
                                  capsLock: flags.contains(.maskAlphaShift)),
           KeyLayoutMap.isPrintable(text) {
            p.text = text
        }
        if p.isValid { send?(.init(.input, input: p)) }
        return nil
    }
    /// Keyboard Mac: a deliberate push against the outer edge of the display next to the other Mac
    /// switches control. The ends of the edge are left alone for hot corners.
    /// Only plain movement counts; a drag in progress never crosses.
    private func checkEdgeCrossing(_ event: CGEvent) {
        guard let side = edgeSide, roleConfirmed, paired, enabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSwitch > 0.5,
              let display = switchingEdgeDisplay(at: event.location, side: side) else {
            edgePush.reset(); edgeMenuPush.reset(); return
        }
        let position = EdgeGeometry.position(of: event.location, on: display, side: side)
        guard !EdgeGeometry.inCorner(position) else { edgePush.reset(); edgeMenuPush.reset(); return }
        let dx = event.getDoubleValueField(.mouseEventDeltaX), dy = event.getDoubleValueField(.mouseEventDeltaY)
        let menuBar = side == .top && hasMenuBar(display)
        if menuBar {
            guard now - lastClick > EdgePushLevel.menuBarClickQuiet else { edgeMenuPush.reset(); return }
            guard edgeMenuPush.push(side.pressure(dx: dx, dy: dy), sideways: side.sideways(dx: dx, dy: dy), now: now) else { return }
        } else {
            guard edgePush.push(side.pressure(dx: dx, dy: dy), now: now) else { return }
        }
        crossDisplay = display
        toggle(edgePosition: position, why: "the screen edge")
    }
    /// Receiving Mac: moves its pointer, with a move event so apps update hover state.
    private func moveInjectedPointer(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
        post(event)
    }
    private func post(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        event.post(tap: .cghidEventTap)
    }
    private func releaseLocalModifiers() {
        for key: CGKeyCode in [54, 55, 56, 60, 58, 61, 59, 62] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
            event?.flags = []; post(event)
        }
    }
    private func inject(_ p: InputPacket) throws {
        guard p.isValid else { throw LinkError.invalid("Invalid input packet.") }
        pressed.record(p)
        let location = CGEvent(source: nil)?.location ?? .zero
        var event: CGEvent?
        switch p.kind {
        case .keyDown, .keyUp:
            let typed = translatedKey(p)
            event = CGEvent(keyboardEventSource: nil, virtualKey: typed.code, keyDown: p.kind == .keyDown)
            event?.setIntegerValueField(.keyboardEventAutorepeat, value: p.autorepeat ? 1 : 0)
            var flags = CGEventFlags(rawValue: p.flags)
            if let shift = typed.shift { if shift { flags.insert(.maskShift) } else { flags.remove(.maskShift) } }
            if let option = typed.option { if option { flags.insert(.maskAlternate) } else { flags.remove(.maskAlternate) } }
            event?.flags = flags
            if let text = typed.text {
                let units = Array(text.utf16)
                event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            post(event)
            return
        case .flags:
            event = CGEvent(keyboardEventSource: nil, virtualKey: p.key, keyDown: false)
            event?.type = .flagsChanged
        case .move, .drag:
            let target = clamped(CGPoint(x: location.x + p.dx, y: location.y + p.dy))
            let type: CGEventType = p.kind == .move ? .mouseMoved : (p.button == 0 ? .leftMouseDragged : (p.button == 1 ? .rightMouseDragged : .otherMouseDragged))
            event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: target, mouseButton: CGMouseButton(rawValue: UInt32(p.button)) ?? .center)
            event?.setDoubleValueField(.mouseEventDeltaX, value: target.x - location.x)
            event?.setDoubleValueField(.mouseEventDeltaY, value: target.y - location.y)
            if p.kind == .move, checkEdgeReturn(target: target, packet: p) {
                event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(p.button))
                event?.flags = CGEventFlags(rawValue: p.flags)
                post(event)
                return
            }
        case .buttonDown, .buttonUp:
            let down = p.kind == .buttonDown
            if down { lastClick = ProcessInfo.processInfo.systemUptime; returnMenuPush.reset() }
            let type: CGEventType = p.button == 0 ? (down ? .leftMouseDown : .leftMouseUp) : (p.button == 1 ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .otherMouseDown : .otherMouseUp))
            event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: location, mouseButton: CGMouseButton(rawValue: UInt32(p.button)) ?? .center)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(p.clicks))
        case .scroll:
            event = CGEvent(scrollWheelEvent2Source: nil, units: p.precise ? .pixel : .line, wheelCount: 2, wheel1: Int32(p.dy), wheel2: Int32(p.dx), wheel3: 0)
            event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: p.phase)
            event?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: p.momentum)
            if p.precise {
                event?.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: p.dy)
                event?.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: p.dx)
            }
        }
        if [.move, .drag, .buttonDown, .buttonUp].contains(p.kind) {
            event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(p.button))
        }
        event?.flags = CGEventFlags(rawValue: p.flags)
        post(event)
    }
    /// Receiving Mac: how to type a forwarded key here. With the source's character available, the
    /// key that types that character on this Mac's layout is used (keeping Command/Control, so
    /// shortcuts follow the character too). A character this layout cannot type at all is posted as
    /// text on the original key, unless Command or Control is held. Key-ups reuse the key-down choice.
    private func translatedKey(_ p: InputPacket) -> (code: UInt16, shift: Bool?, option: Bool?, text: String?) {
        if p.kind == .keyUp, let previous = translatedKeys.removeValue(forKey: p.key) { return previous }
        guard p.kind == .keyDown, let text = p.text else { return (p.key, nil, nil, nil) }
        let flags = CGEventFlags(rawValue: p.flags)
        let result: (code: UInt16, shift: Bool?, option: Bool?, text: String?)
        if let chord = layout.map.resolve(text, original: p.key, shift: flags.contains(.maskShift), option: flags.contains(.maskAlternate)) {
            result = (chord.keyCode, chord.shift, chord.option, nil)
        } else if !flags.contains(.maskCommand) && !flags.contains(.maskControl) {
            result = (p.key, nil, nil, text)
        } else {
            result = (p.key, nil, nil, nil)
        }
        translatedKeys[p.key] = result
        return result
    }
    /// Receiving Mac: a deliberate push against the edge facing the keyboard Mac returns control.
    /// Returns true when control was handed back.
    private func checkEdgeReturn(target: CGPoint, packet p: InputPacket) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard receiving, let side = receiverEdge, now - lastSwitch > 0.5,
              let display = switchingEdgeDisplay(at: target, side: side) else {
            returnPush.reset(); returnMenuPush.reset(); return false
        }
        let position = EdgeGeometry.position(of: target, on: display, side: side)
        guard !EdgeGeometry.inCorner(position) else { returnPush.reset(); returnMenuPush.reset(); return false }
        let menuBar = side == .top && hasMenuBar(display)
        if menuBar {
            guard now - lastClick > EdgePushLevel.menuBarClickQuiet else { returnMenuPush.reset(); return false }
            guard returnMenuPush.push(side.pressure(dx: p.dx, dy: p.dy), sideways: side.sideways(dx: p.dx, dy: p.dy), now: now) else { return false }
        } else {
            guard returnPush.push(side.pressure(dx: p.dx, dy: p.dy), now: now) else { return false }
        }
        let why = "the pointer was pushed against the \(side.rawValue) edge of \(localName)" + (menuBar ? " (the menu bar)" : "")
        DispatchQueue.main.async { [weak self] in
            self?.returnLocal(edgePosition: position, why: why)
            self?.status = "Control returned to the Keyboard Mac through the screen edge."
        }
        return true
    }
    private func resetEdgePushes() {
        edgePush = pushLevel.push(for: edgeSide ?? .right); edgeMenuPush = pushLevel.menuBarPush
        returnPush.reset(); returnMenuPush.reset()
    }
    /// Whether a display shows the menu bar: every display when each has its own Spaces,
    /// otherwise only the main display.
    private func hasMenuBar(_ display: CGRect) -> Bool {
        NSScreen.screensHaveSeparateSpaces || display == CGDisplayBounds(CGMainDisplayID())
    }
    private func releaseInjected() {
        for release in pressed.drain() { try? inject(release) }
    }
    private func clamped(_ point: CGPoint) -> CGPoint {
        var closest = point; var distance = Double.infinity
        for bounds in displayBounds {
            if bounds.contains(point) { return point }
            let candidate = CGPoint(x: min(bounds.maxX - 1, max(bounds.minX, point.x)), y: min(bounds.maxY - 1, max(bounds.minY, point.y)))
            let d = pow(candidate.x - point.x, 2) + pow(candidate.y - point.y, 2)
            if d < distance { closest = candidate; distance = d }
        }
        return closest
    }
}
