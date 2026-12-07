import SwiftUI
import CoreAudio
import AppKit
internal import Combine

// MARK: - Models

struct AudioDevice: Hashable, Identifiable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

enum KeepAliveStatus: Equatable {
    case sleeping
    case universalOff
    case autoRunActive(deviceName: String?)
    case manualActive(deviceName: String?)
    case autoRunStandby(systemOutputName: String?)
    case standby
}

// MARK: - CoreAudio Helpers

nonisolated private func makeSystemPropertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
}

nonisolated private func silenceRenderCallback(
    inDevice: AudioObjectID,
    inNow: UnsafePointer<AudioTimeStamp>,
    inInputData: UnsafePointer<AudioBufferList>,
    inInputTime: UnsafePointer<AudioTimeStamp>,
    outOutputData: UnsafeMutablePointer<AudioBufferList>,
    inOutputTime: UnsafePointer<AudioTimeStamp>,
    inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    let bufferList = UnsafeMutableAudioBufferListPointer(outOutputData)
    for buffer in bufferList {
        if let dataPointer = buffer.mData, buffer.mDataByteSize > 0 {
            memset(dataPointer, 0, Int(buffer.mDataByteSize))
        }
    }
    return noErr
}

nonisolated func hardwareListenerCallback(
    objectID: AudioObjectID,
    numberAddresses: UInt32,
    addresses: UnsafePointer<AudioObjectPropertyAddress>,
    clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    if let clientData = clientData {
        let engine = Unmanaged<AudioEngine>.fromOpaque(clientData).takeUnretainedValue()
        DispatchQueue.main.async {
            engine.refreshDevices()
        }
    }
    return noErr
}

nonisolated func defaultOutputListenerCallback(
    objectID: AudioObjectID,
    numberAddresses: UInt32,
    addresses: UnsafePointer<AudioObjectPropertyAddress>,
    clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    if let clientData = clientData {
        let engine = Unmanaged<AudioEngine>.fromOpaque(clientData).takeUnretainedValue()
        DispatchQueue.main.async {
            engine.handleDefaultOutputChanged()
        }
    }
    return noErr
}

// MARK: - CoreAudio Engine

@MainActor
class AudioEngine: ObservableObject {
    static let shared = AudioEngine()

    private enum DefaultsKey {
        static let selectedUIDs = "SelectedDeviceUIDs"
        static let knownNames = "KnownDeviceNames"
        static let autoRunEnabled = "IsAutoRunEnabled"
        static let universalEnabled = "IsUniversalEnabled"
        static let runInMenuBarOnly = "RunInMenuBarOnly"
        static let outputsExpanded = "IsOutputsExpanded"
        static let legacySelectedUID = "LastSelectedDeviceUID"
    }

    // Playback state
    @Published var isRunning: Bool = false
    @Published var currentlyActiveDeviceUID: String?
    @Published var currentlyActiveDeviceName: String?

    // Connected hardware devices
    @Published var devices: [AudioDevice] = []

    // Multi-select interfaces (persisted UIDs, includes disconnected ones)
    @Published var selectedDeviceUIDs: Set<String> = []

    // Cache of known device names: UID -> Name (for disconnected devices)
    @Published var knownDeviceNames: [String: String] = [:]

    // Feature toggles
    @Published var isAutoRunEnabled: Bool = true
    @Published var isUniversalEnabled: Bool = true
    @Published var isAutoRunActive: Bool = false

    // Collapsible section state for window UI
    @Published var isOutputsExpanded: Bool = true

    // Sleep management state
    @Published var isSystemSleeping: Bool = false
    private var wasRunningBeforeSleep: Bool = false

    // Current macOS default output
    @Published var currentSystemOutputID: AudioDeviceID?
    @Published var currentSystemOutputUID: String?
    @Published var currentSystemOutputName: String?

    // App presentation preference
    @Published var runInMenuBarOnly: Bool = false

    // Manual single-device selection (used when Auto Run is disabled)
    @Published var manualSelectedDeviceUID: String?

    private var ioProcID: AudioDeviceIOProcID?
    private var currentDeviceID: AudioDeviceID?
    private var needsInitialDefaultSelection: Bool = false

    private let userDefaults = UserDefaults.standard

    var status: KeepAliveStatus {
        if isSystemSleeping {
            return .sleeping
        } else if !isUniversalEnabled {
            return .universalOff
        } else if isAutoRunActive {
            return .autoRunActive(deviceName: currentSystemOutputName)
        } else if isRunning {
            return .manualActive(deviceName: currentlyActiveDeviceName)
        } else if isAutoRunEnabled {
            return .autoRunStandby(systemOutputName: currentSystemOutputName)
        } else {
            return .standby
        }
    }

    var disconnectedSelectedDevices: [(uid: String, name: String)] {
        let connectedUIDs = Set(devices.map(\.uid))
        return selectedDeviceUIDs
            .filter { !connectedUIDs.contains($0) }
            .map { (uid: $0, name: knownDeviceNames[$0] ?? "Unknown Device") }
            .sorted { lhs, rhs in
                let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                return order == .orderedSame ? lhs.uid < rhs.uid : order == .orderedAscending
            }
    }

    init() {
        userDefaults.register(defaults: [
            DefaultsKey.runInMenuBarOnly: false,
            DefaultsKey.autoRunEnabled: true,
            DefaultsKey.universalEnabled: true,
            DefaultsKey.outputsExpanded: true
        ])

        self.runInMenuBarOnly = userDefaults.bool(forKey: DefaultsKey.runInMenuBarOnly)
        self.isAutoRunEnabled = userDefaults.bool(forKey: DefaultsKey.autoRunEnabled)
        self.isUniversalEnabled = userDefaults.bool(forKey: DefaultsKey.universalEnabled)
        self.isOutputsExpanded = userDefaults.bool(forKey: DefaultsKey.outputsExpanded)

        if let savedNames = userDefaults.dictionary(forKey: DefaultsKey.knownNames) as? [String: String] {
            self.knownDeviceNames = savedNames
        }

        if let savedUIDs = userDefaults.stringArray(forKey: DefaultsKey.selectedUIDs) {
            self.selectedDeviceUIDs = Set(savedUIDs)
        } else if let legacyUID = userDefaults.string(forKey: DefaultsKey.legacySelectedUID) {
            self.selectedDeviceUIDs = [legacyUID]
        } else {
            self.needsInitialDefaultSelection = true
        }

        self.manualSelectedDeviceUID = userDefaults.string(forKey: DefaultsKey.legacySelectedUID)

        configureAllowSleep()
        refreshDevices()
        setupListeners()
    }

    func shutdown() {
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        var devicesAddress = makeSystemPropertyAddress(kAudioHardwarePropertyDevices)
        AudioObjectRemovePropertyListener(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, hardwareListenerCallback, selfPointer)

        var outputAddress = makeSystemPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectRemovePropertyListener(AudioObjectID(kAudioObjectSystemObject), &outputAddress, defaultOutputListenerCallback, selfPointer)

        NSWorkspace.shared.notificationCenter.removeObserver(self)
        stop()
    }

    // MARK: - Power & Sleep Management

    /// Tells CoreAudio that this process allows the CPU to idle sleep even when audio IO is active.
    func configureAllowSleep() {
        var address = makeSystemPropertyAddress(kAudioHardwarePropertySleepingIsAllowed)
        var allowSleep: UInt32 = 1
        let size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            size,
            &allowSleep
        )
        if status != noErr {
            print("Notice: kAudioHardwarePropertySleepingIsAllowed returned: \(status)")
        }
    }

    @objc private func handleWillSleep(_ notification: Notification) {
        isSystemSleeping = true
        wasRunningBeforeSleep = isRunning
        if isRunning {
            stop()
        }
    }

    @objc private func handleDidWake(_ notification: Notification) {
        isSystemSleeping = false
        configureAllowSleep()
        refreshDevices()

        // External USB DACs and Bluetooth devices may take a moment to re-enumerate on wake.
        for delay in [0.8, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self = self, !self.isSystemSleeping else { return }
                self.refreshDevices()
            }
        }
    }

    // MARK: - Device Management

    func refreshDevices() {
        DispatchQueue.main.async {
            self._refreshDevicesInternal()
        }
    }

    private func _refreshDevicesInternal() {
        var propertyAddress = makeSystemPropertyAddress(kAudioHardwarePropertyDevices)
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize)
        guard sizeStatus == noErr else { return }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)
        let dataStatus = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &deviceIDs)
        guard dataStatus == noErr else { return }

        var newDevices: [AudioDevice] = []

        for id in deviceIDs {
            var outputStreamAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            let streamStatus = AudioObjectGetPropertyDataSize(id, &outputStreamAddress, 0, nil, &streamSize)

            if streamStatus == noErr && streamSize > 0 {
                let name = getDeviceStringProperty(id: id, selector: kAudioObjectPropertyName)
                let uid = getDeviceStringProperty(id: id, selector: kAudioDevicePropertyDeviceUID)

                newDevices.append(AudioDevice(id: id, uid: uid, name: name))
                recordKnownDeviceName(uid: uid, name: name)
            }
        }

        self.devices = newDevices

        // Stop active stream if the active hardware device was unplugged.
        if isRunning, let currentID = currentDeviceID, !newDevices.contains(where: { $0.id == currentID }) {
            stop()
        }

        updateCurrentSystemOutput()
        saveKnownNames()

        if needsInitialDefaultSelection, let currentUID = currentSystemOutputUID {
            needsInitialDefaultSelection = false
            selectedDeviceUIDs.insert(currentUID)
            saveSelectedUIDs()
        }

        if manualSelectedDeviceUID == nil, let first = newDevices.first {
            manualSelectedDeviceUID = first.uid
        }

        evaluateKeepAlive()
    }

    func updateCurrentSystemOutput() {
        var address = makeSystemPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)

        if status == noErr && deviceID != 0 {
            let name = getDeviceStringProperty(id: deviceID, selector: kAudioObjectPropertyName)
            let uid = getDeviceStringProperty(id: deviceID, selector: kAudioDevicePropertyDeviceUID)
            self.currentSystemOutputID = deviceID
            self.currentSystemOutputUID = uid
            self.currentSystemOutputName = name
            recordKnownDeviceName(uid: uid, name: name)
        } else {
            self.currentSystemOutputID = nil
            self.currentSystemOutputUID = nil
            self.currentSystemOutputName = nil
        }
    }

    func handleDefaultOutputChanged() {
        updateCurrentSystemOutput()
        saveKnownNames()
        evaluateKeepAlive()
    }

    // MARK: - Keep-Alive State Evaluation

    func evaluateKeepAlive() {
        guard !isSystemSleeping, isUniversalEnabled else {
            if isRunning { stop() }
            isAutoRunActive = false
            return
        }

        if isAutoRunEnabled {
            guard let curUID = currentSystemOutputUID,
                  !curUID.isEmpty,
                  selectedDeviceUIDs.contains(curUID),
                  let targetDevice = devices.first(where: { $0.uid == curUID }) else {
                if isRunning { stop() }
                isAutoRunActive = false
                return
            }

            if isRunning && currentDeviceID == targetDevice.id {
                isAutoRunActive = true
            } else {
                start(deviceID: targetDevice.id, uid: curUID, name: targetDevice.name)
                isAutoRunActive = isRunning
            }
        } else {
            isAutoRunActive = false
            if wasRunningBeforeSleep && !isRunning,
               let uid = manualSelectedDeviceUID,
               let dev = devices.first(where: { $0.uid == uid }) {
                start(deviceID: dev.id, uid: uid, name: dev.name)
            }
        }
    }

    // MARK: - User Intent Actions

    func toggleOutputsExpanded() {
        isOutputsExpanded.toggle()
        userDefaults.set(isOutputsExpanded, forKey: DefaultsKey.outputsExpanded)
        WindowManager.shared.updateWindowHeight(animated: true)
    }

    func toggleDeviceSelection(uid: String) {
        if selectedDeviceUIDs.contains(uid) {
            selectedDeviceUIDs.remove(uid)
        } else {
            selectedDeviceUIDs.insert(uid)
        }
        needsInitialDefaultSelection = false
        saveSelectedUIDs()
        evaluateKeepAlive()
    }

    func selectAllConnectedDevices() {
        for device in devices {
            selectedDeviceUIDs.insert(device.uid)
        }
        needsInitialDefaultSelection = false
        saveSelectedUIDs()
        evaluateKeepAlive()
    }

    func deselectAllDevices() {
        selectedDeviceUIDs.removeAll()
        needsInitialDefaultSelection = false
        saveSelectedUIDs()
        evaluateKeepAlive()
    }

    func toggleAutoRun() {
        isAutoRunEnabled.toggle()
        if isAutoRunEnabled {
            wasRunningBeforeSleep = false
        }
        userDefaults.set(isAutoRunEnabled, forKey: DefaultsKey.autoRunEnabled)
        evaluateKeepAlive()
        WindowManager.shared.updateWindowHeight(animated: true)
    }

    func toggleUniversalEnabled() {
        isUniversalEnabled.toggle()
        if !isUniversalEnabled {
            wasRunningBeforeSleep = false
        }
        userDefaults.set(isUniversalEnabled, forKey: DefaultsKey.universalEnabled)
        evaluateKeepAlive()
    }

    func toggleRunInMenuBarOnly() {
        setRunInMenuBarOnly(!runInMenuBarOnly)
    }

    func setRunInMenuBarOnly(_ value: Bool) {
        guard runInMenuBarOnly != value else { return }
        runInMenuBarOnly = value
        userDefaults.set(value, forKey: DefaultsKey.runInMenuBarOnly)
        WindowManager.shared.applyAppMode(menuBarOnly: value)
    }

    func manualStart() {
        guard let uid = manualSelectedDeviceUID,
              let device = devices.first(where: { $0.uid == uid }) else { return }
        start(deviceID: device.id, uid: uid, name: device.name)
    }

    func manualStop() {
        wasRunningBeforeSleep = false
        stop()
    }

    // MARK: - CoreAudio IOProc Operations

    func start(deviceID: AudioDeviceID, uid: String, name: String) {
        guard !isSystemSleeping else { return }

        if isRunning {
            if currentDeviceID == deviceID { return }
            stop()
        }

        configureAllowSleep()

        let status = AudioDeviceCreateIOProcID(deviceID, silenceRenderCallback, nil, &ioProcID)
        guard status == noErr, let procID = ioProcID else {
            print("Error creating IOProc: \(status)")
            resetPlaybackState()
            return
        }

        let startStatus = AudioDeviceStart(deviceID, procID)
        guard startStatus == noErr else {
            print("Error starting AudioDevice: \(startStatus)")
            AudioDeviceDestroyIOProcID(deviceID, procID)
            resetPlaybackState()
            return
        }

        currentDeviceID = deviceID
        currentlyActiveDeviceUID = uid
        currentlyActiveDeviceName = name
        isRunning = true
        wasRunningBeforeSleep = false
        userDefaults.set(uid, forKey: DefaultsKey.legacySelectedUID)
    }

    func stop() {
        if let deviceID = currentDeviceID, let procID = ioProcID {
            AudioDeviceStop(deviceID, procID)
            AudioDeviceDestroyIOProcID(deviceID, procID)
        }
        resetPlaybackState()
    }

    private func resetPlaybackState() {
        ioProcID = nil
        currentDeviceID = nil
        currentlyActiveDeviceUID = nil
        currentlyActiveDeviceName = nil
        isRunning = false
    }

    // MARK: - Hardware & Notification Listeners Setup

    private func setupListeners() {
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()

        var devicesAddress = makeSystemPropertyAddress(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListener(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, hardwareListenerCallback, selfPointer)

        var outputAddress = makeSystemPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListener(AudioObjectID(kAudioObjectSystemObject), &outputAddress, defaultOutputListenerCallback, selfPointer)

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(handleWillSleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(handleDidWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
    }

    private func getDeviceStringProperty(id: AudioDeviceID, selector: AudioObjectPropertySelector) -> String {
        var address = makeSystemPropertyAddress(selector)
        var stringRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &stringRef)
        if status == noErr, let existingRef = stringRef {
            return existingRef.takeRetainedValue() as String
        }
        return "Unknown"
    }

    private func recordKnownDeviceName(uid: String, name: String) {
        if uid != "Unknown" && name != "Unknown" && !name.isEmpty {
            knownDeviceNames[uid] = name
        }
    }

    private func saveSelectedUIDs() {
        userDefaults.set(Array(selectedDeviceUIDs), forKey: DefaultsKey.selectedUIDs)
    }

    private func saveKnownNames() {
        userDefaults.set(knownDeviceNames, forKey: DefaultsKey.knownNames)
    }
}

// MARK: - Window Manager

@MainActor
class WindowManager: NSObject, NSWindowDelegate {
    static let shared = WindowManager()

    var window: NSWindow?
    private var isConfigured = false

    private var targetWindowHeight: CGFloat {
        let engine = AudioEngine.shared
        let base: CGFloat = engine.isOutputsExpanded ? 550 : 310
        return engine.isAutoRunEnabled ? base : base + 70
    }

    func setupWindowIfNeeded() {
        guard !isConfigured else { return }
        isConfigured = true

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: targetWindowHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Keep Mac Audio Alive"
        win.minSize = NSSize(width: 400, height: 280)
        win.maxSize = NSSize(width: 650, height: 900)
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.contentViewController = NSHostingController(
            rootView: ContentView().environmentObject(AudioEngine.shared)
        )
        self.window = win
    }

    func updateWindowHeight(animated: Bool) {
        guard let win = window else { return }
        var frame = win.frame
        let targetHeight = targetWindowHeight
        let diff = targetHeight - frame.size.height
        guard abs(diff) > 10 else { return }

        // Keep top edge anchored when resizing in Cocoa's bottom-left coordinate system.
        frame.origin.y -= diff
        frame.size.height = targetHeight
        win.setFrame(frame, display: true, animate: animated)
    }

    func applyAppMode(menuBarOnly: Bool) {
        setupWindowIfNeeded()
        if menuBarOnly {
            NSApp.setActivationPolicy(.accessory)
            window?.orderOut(nil)
        } else {
            NSApp.setActivationPolicy(.regular)
            showWindow()
        }
    }

    func showWindow() {
        setupWindowIfNeeded()
        if !AudioEngine.shared.runInMenuBarOnly {
            NSApp.setActivationPolicy(.regular)
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hideWindow() {
        window?.orderOut(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}

// MARK: - Menu Bar Controller

@MainActor
class MenuBarController: NSObject, NSMenuDelegate {
    static let shared = MenuBarController()

    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var cancellables = Set<AnyCancellable>()
    private let engine = AudioEngine.shared

    func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        item.menu = menu
        self.statusItem = item

        updateStatusItemAppearance()

        engine.objectWillChange
            .sink { [weak self] _ in
                // objectWillChange emits on willSet; defer refresh until updated values are committed.
                DispatchQueue.main.async {
                    self?.updateStatusItemAppearance()
                }
            }
            .store(in: &cancellables)
    }

    func updateStatusItemAppearance() {
        guard let button = statusItem?.button else { return }

        let symbolName: String
        let tooltip: String

        switch engine.status {
        case .sleeping:
            symbolName = "moon.zzz.fill"
            tooltip = "KeepMacAudioAlive: Paused (Mac Sleeping)"
        case .universalOff:
            symbolName = "waveform.slash"
            tooltip = "KeepMacAudioAlive: Universal Off"
        case .autoRunActive(let deviceName):
            symbolName = "waveform.circle.fill"
            tooltip = "KeepMacAudioAlive: Auto Run Active (\(deviceName ?? "Active"))"
        case .manualActive(let deviceName):
            symbolName = "waveform.circle.fill"
            tooltip = "KeepMacAudioAlive: Active (\(deviceName ?? "Active"))"
        case .autoRunStandby(let outputName):
            symbolName = "waveform"
            tooltip = "KeepMacAudioAlive: Auto Run Standby (\(outputName ?? "Standby"))"
        case .standby:
            symbolName = "waveform"
            tooltip = "KeepMacAudioAlive: Standby"
        }

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Keep Mac Audio Alive") {
            image.isTemplate = true
            button.image = image
        }
        button.toolTip = tooltip
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // 1. Status Info Header
        let (statusTitle, autoRunStatusText) = statusMenuTexts()
        addDisabledItem(title: statusTitle, to: menu)
        addDisabledItem(title: "System Output: \(engine.currentSystemOutputName ?? "None detected")", to: menu)
        addDisabledItem(title: autoRunStatusText, to: menu)
        menu.addItem(.separator())

        // 2. Nested Dropdown: Outputs to Keep Alive
        let outputsMenuItem = NSMenuItem(title: "Outputs to Keep Alive", action: nil, keyEquivalent: "")
        outputsMenuItem.submenu = buildOutputsSubmenu()
        menu.addItem(outputsMenuItem)
        menu.addItem(.separator())

        // 3. Controls
        addActionItem(
            title: "Auto Run (Output Matching)",
            action: #selector(toggleAutoRunAction),
            checked: engine.isAutoRunEnabled,
            to: menu
        )
        addActionItem(
            title: "Universal Keep Alive: \(engine.isUniversalEnabled ? "On" : "Off")",
            action: #selector(toggleUniversalAction),
            checked: engine.isUniversalEnabled,
            to: menu
        )
        menu.addItem(.separator())

        addActionItem(
            title: "Run in Menu Bar Only (Hide Dock Icon)",
            action: #selector(toggleMenuBarOnlyAction),
            checked: engine.runInMenuBarOnly,
            to: menu
        )
        addActionItem(title: "Open Window...", action: #selector(openWindowAction), to: menu)
        menu.addItem(.separator())

        addActionItem(title: "Quit KeepMacAudioAlive", action: #selector(quitAppAction), keyEquivalent: "q", to: menu)
    }

    private func statusMenuTexts() -> (status: String, autoRun: String) {
        switch engine.status {
        case .sleeping:
            return ("Status: Paused (Mac Sleeping)", "Auto Run: Paused (Mac Sleeping)")
        case .universalOff:
            return ("Status: Disabled (Universal Off)", "Auto Run: Paused (Universal Off)")
        case .autoRunActive:
            return ("Status: Active (Auto Run Running)", "Auto Run: Active (Keeping Output Alive)")
        case .manualActive:
            return ("Status: Active (Manual)", "Auto Run: Off")
        case .autoRunStandby:
            return ("Status: Standby", "Auto Run: Standby (Output not selected)")
        case .standby:
            return ("Status: Standby", "Auto Run: Off")
        }
    }

    private func buildOutputsSubmenu() -> NSMenu {
        let subMenu = NSMenu(title: "Outputs to Keep Alive")
        addDisabledItem(title: "Select outputs to keep alive:", to: subMenu)
        subMenu.addItem(.separator())

        for device in engine.devices {
            let suffix = device.uid == engine.currentSystemOutputUID ? " (System Output)" : ""
            let item = NSMenuItem(title: "\(device.name)\(suffix)", action: #selector(toggleDeviceItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uid
            item.state = engine.selectedDeviceUIDs.contains(device.uid) ? .on : .off
            subMenu.addItem(item)
        }

        let disconnected = engine.disconnectedSelectedDevices
        if !disconnected.isEmpty {
            subMenu.addItem(.separator())
            addDisabledItem(title: "Remembered Disconnected Outputs:", to: subMenu)

            for entry in disconnected {
                let item = NSMenuItem(title: "\(entry.name) (Disconnected)", action: #selector(toggleDeviceItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.uid
                item.state = .on
                subMenu.addItem(item)
            }
        }

        subMenu.addItem(.separator())
        addActionItem(title: "Select All Available", action: #selector(selectAllAction), to: subMenu)
        addActionItem(title: "Deselect All", action: #selector(deselectAllAction), to: subMenu)
        return subMenu
    }

    private func addDisabledItem(title: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    private func addActionItem(
        title: String,
        action: Selector,
        keyEquivalent: String = "",
        checked: Bool = false,
        to menu: NSMenu
    ) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        item.state = checked ? .on : .off
        menu.addItem(item)
    }

    // MARK: - Actions

    @objc private func toggleDeviceItem(_ sender: NSMenuItem) {
        if let uid = sender.representedObject as? String {
            engine.toggleDeviceSelection(uid: uid)
        }
    }

    @objc private func selectAllAction() {
        engine.selectAllConnectedDevices()
    }

    @objc private func deselectAllAction() {
        engine.deselectAllDevices()
    }

    @objc private func toggleAutoRunAction() {
        engine.toggleAutoRun()
    }

    @objc private func toggleUniversalAction() {
        engine.toggleUniversalEnabled()
    }

    @objc private func toggleMenuBarOnlyAction() {
        engine.toggleRunInMenuBarOnly()
    }

    @objc private func openWindowAction() {
        WindowManager.shared.showWindow()
    }

    @objc private func quitAppAction() {
        NSApp.terminate(nil)
    }
}

// MARK: - App Delegate

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let engine = AudioEngine.shared
        MenuBarController.shared.setupMenuBar()
        WindowManager.shared.setupWindowIfNeeded()

        if engine.runInMenuBarOnly {
            NSApp.setActivationPolicy(.accessory)
            WindowManager.shared.hideWindow()
        } else {
            NSApp.setActivationPolicy(.regular)
            WindowManager.shared.showWindow()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            WindowManager.shared.showWindow()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        AudioEngine.shared.shutdown()
    }
}

// MARK: - SwiftUI Views

struct ContentView: View {
    @EnvironmentObject var engine: AudioEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header: Status Icon & Universal Toggle
            HStack(spacing: 12) {
                Image(systemName: headerPresentation.icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 36, height: 36)
                    .foregroundColor(headerPresentation.color)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep Mac Audio Alive")
                        .font(.headline)
                    Text(headerPresentation.subtitle)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Toggle("Universal", isOn: Binding(
                    get: { engine.isUniversalEnabled },
                    set: { _ in engine.toggleUniversalEnabled() }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }
            .padding(.bottom, 2)

            Divider()

            // Auto Run Card & Indicators
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto Run Mode")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Keep alive current output if it matches selected interfaces")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Toggle("Auto Run", isOn: Binding(
                        get: { engine.isAutoRunEnabled },
                        set: { _ in engine.toggleAutoRun() }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                }

                HStack(spacing: 8) {
                    Circle()
                        .fill(autoRunIndicator.color)
                        .frame(width: 9, height: 9)
                    Text(autoRunIndicator.title)
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    if let cur = engine.currentSystemOutputName {
                        Text("Current: \(cur)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(8)
            }
            .padding(12)
            .background(Color(NSColor.windowBackgroundColor))
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 1)
            )

            // Collapsible Section for Outputs to Keep Alive
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            engine.toggleOutputsExpanded()
                        }
                    }) {
                        HStack(spacing: 8) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .bold))
                                .rotationEffect(.degrees(engine.isOutputsExpanded ? 90 : 0))
                                .foregroundColor(.secondary)

                            Text("Outputs to Keep Alive")
                                .font(.system(size: 13, weight: .semibold))

                            Text("(\(engine.selectedDeviceUIDs.count) selected)")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if engine.isOutputsExpanded {
                        Button("Select All") {
                            engine.selectAllConnectedDevices()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)

                        Text("•")
                            .foregroundColor(.secondary)
                            .font(.caption)

                        Button("Deselect All") {
                            engine.deselectAllDevices()
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }

                if engine.isOutputsExpanded {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(engine.devices) { device in
                                DeviceRowView(
                                    name: device.name,
                                    isConnected: true,
                                    isSystemOutput: device.uid == engine.currentSystemOutputUID,
                                    isActive: engine.isRunning && device.uid == engine.currentlyActiveDeviceUID,
                                    isSelected: engine.selectedDeviceUIDs.contains(device.uid)
                                ) {
                                    engine.toggleDeviceSelection(uid: device.uid)
                                }
                            }

                            let disconnected = engine.disconnectedSelectedDevices
                            if !disconnected.isEmpty {
                                HStack {
                                    Text("Disconnected (Remembered)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Spacer()
                                }
                                .padding(.top, 6)
                                .padding(.horizontal, 10)

                                ForEach(disconnected, id: \.uid) { entry in
                                    DeviceRowView(
                                        name: entry.name,
                                        isConnected: false,
                                        isSystemOutput: false,
                                        isActive: false,
                                        isSelected: true
                                    ) {
                                        engine.toggleDeviceSelection(uid: entry.uid)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(minHeight: 150, idealHeight: 190, maxHeight: 320)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(8)
                }
            }

            // Manual Controls (when Auto Run is disabled)
            if !engine.isAutoRunEnabled {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Manual Control")
                        .font(.system(size: 13, weight: .semibold))
                    HStack {
                        Button(action: {
                            engine.isRunning ? engine.manualStop() : engine.manualStart()
                        }) {
                            Text(engine.isRunning ? "Stop" : "Start")
                                .frame(width: 50)
                        }

                        Picker("Device", selection: $engine.manualSelectedDeviceUID) {
                            ForEach(engine.devices) { device in
                                Text(device.name).tag(device.uid as String?)
                            }
                        }
                        .labelsHidden()
                        .disabled(engine.isRunning)
                    }
                }
                .padding(10)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(8)
            }

            Divider()

            // App Run Mode: Menu Bar vs Docked
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Run in Menu Bar Only")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Runs in the menu bar dropdown and hides from the macOS Dock. You can reopen this window anytime from the menu bar.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Toggle("Run in Menu Bar Only", isOn: Binding(
                    get: { engine.runInMenuBarOnly },
                    set: { engine.setRunInMenuBarOnly($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }
        }
        .padding(18)
        .frame(minWidth: 420, maxWidth: 620)
    }

    private var headerPresentation: (icon: String, color: Color, subtitle: String) {
        switch engine.status {
        case .sleeping:
            return ("moon.zzz.fill", .purple, "Paused while Mac is sleeping")
        case .universalOff:
            return ("waveform.circle", .secondary, "Universal Keep Alive is Off")
        case .autoRunActive, .manualActive:
            return ("waveform.circle.fill", .green, "Actively keeping audio alive")
        case .autoRunStandby, .standby:
            return ("waveform.circle", .blue, "Standby")
        }
    }

    private var autoRunIndicator: (color: Color, title: String) {
        switch engine.status {
        case .sleeping:
            return (.purple, "Paused (Mac Sleeping)")
        case .universalOff:
            return (.secondary, "Universal Off")
        case .autoRunActive:
            return (.green, "Auto Run Active (Keeping Alive)")
        case .autoRunStandby:
            return (.orange, "Auto Run Standby (Waiting for Selected Output)")
        case .manualActive, .standby:
            return (.secondary, "Auto Run Disabled")
        }
    }
}

struct DeviceRowView: View {
    let name: String
    let isConnected: Bool
    let isSystemOutput: Bool
    let isActive: Bool
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 8) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                    .font(.system(size: 14))

                Text(name)
                    .font(.system(size: 13))
                    .foregroundColor(isConnected ? .primary : .secondary)
                    .lineLimit(1)

                Spacer()

                if isActive {
                    StatusBadge(text: "Active", color: .green, bold: true)
                }

                if isSystemOutput {
                    StatusBadge(text: "System Output", color: .blue)
                }

                if !isConnected {
                    StatusBadge(text: "Disconnected", color: .secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct StatusBadge: View {
    let text: String
    let color: Color
    var bold: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: bold ? .bold : .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15))
            .foregroundColor(color)
            .cornerRadius(4)
    }
}

// MARK: - App Entry Point

@main
struct AudioKeepAliveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
