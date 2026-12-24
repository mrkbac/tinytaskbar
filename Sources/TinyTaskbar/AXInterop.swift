import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog

// Accessibility has no supported public AX-to-CG identity bridge. TinyTaskbar uses this
// single private symbol so already-minimized windows can be joined to their exact public
// Core Graphics records without title/frame guesses. Keep all Space management on public
// APIs; this declaration is intentionally isolated for compatibility review.
@_silgen_name("_AXUIElementGetWindow")
private func axUIElementGetWindowID(
    _ element: AXUIElement,
    _ identifier: UnsafeMutablePointer<CGWindowID>
) -> AXError

func axStringAttribute(_ attribute: String, from element: AXUIElement) -> String? {
    var rawValue: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue) == .success
    else { return nil }
    return rawValue as? String
}

private struct AXPhysicalWindowIdentity: Hashable {
    let pid: Int32
    let cgWindowNumber: UInt32
}

enum ActionableReferenceContinuity {
    static func resolve<Key: Hashable, Reference>(
        current: [Key: Reference],
        previous: [Key: Reference],
        liveKeys: Set<Key>,
        ambiguousKeys: Set<Key>
    ) -> [Key: Reference] {
        var resolved = current
        for (key, reference) in previous
        where liveKeys.contains(key)
            && !ambiguousKeys.contains(key)
            && resolved[key] == nil
        {
            resolved[key] = reference
        }
        return resolved
    }
}

enum WindowSnapshotChange: Equatable, Sendable {
    case ordinary
    case deferred
    case windowDestroyed

    static func fromAXNotification(_ notification: String) -> Self {
        switch notification {
        case kAXWindowMovedNotification,
            kAXWindowResizedNotification,
            kAXTitleChangedNotification,
            kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification:
            // These notifications can arrive continuously while a window moves,
            // resizes, or updates a dynamic title. Wait for the burst to settle
            // before reading that application's AX windows and WindowServer state.
            .deferred
        case kAXUIElementDestroyedNotification:
            .windowDestroyed
        default:
            .ordinary
        }
    }

    static func invalidatesWindowServer(forAXNotification notification: String) -> Bool {
        switch notification {
        case kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            // Closing a window can change focus without a destruction event.
            // A cached on-screen CG record would then preserve a ghost item.
            kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification,
            kAXWindowMovedNotification,
            kAXWindowResizedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
            kAXApplicationHiddenNotification,
            kAXApplicationShownNotification:
            true
        default:
            false
        }
    }
}

struct AXApplicationRefreshPlan: Equatable, Sendable {
    let applicationPIDs: Set<pid_t>

    static func resolve(
        runningApplicationPIDs: Set<pid_t>,
        cachedApplicationPIDs: Set<pid_t>,
        dirtyApplicationPIDs: Set<pid_t>,
        refreshAll: Bool
    ) -> Self {
        let missing = runningApplicationPIDs.subtracting(cachedApplicationPIDs)
        let requested =
            refreshAll
            ? runningApplicationPIDs
            : dirtyApplicationPIDs.union(missing).intersection(runningApplicationPIDs)
        return AXApplicationRefreshPlan(applicationPIDs: requested)
    }

    static func remainingDirtyApplicationPIDs(
        current: Set<pid_t>,
        attempted: Set<pid_t>,
        successfullyRead: Set<pid_t>,
        running: Set<pid_t>
    ) -> Set<pid_t> {
        current.union(attempted)
            .subtracting(successfullyRead)
            .intersection(running)
    }
}

/// Tracks which notifications an AX observer still has to register. A busy or launching
/// process answers `cannotComplete`; treating that as final would leave the application
/// without window events for its whole lifetime.
struct AXNotificationRegistration: Equatable, Sendable {
    private(set) var pending: [String]

    init(_ notifications: [String]) {
        pending = notifications
    }

    /// Stops at the first unresponsive answer so one busy process costs a single AX
    /// timeout per attempt instead of one per notification.
    mutating func register(using add: (String) -> AXError) {
        while let notification = pending.first {
            guard add(notification) != .cannotComplete else { return }
            pending.removeFirst()
        }
    }
}

/// Bounded backoff for applications whose Accessibility state could not be read. Only
/// elapsed retries consume an attempt, so unrelated refreshes cannot exhaust the budget.
struct SnapshotRetrySchedule: Equatable, Sendable {
    static let delays: [Duration] = [
        .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8),
    ]

    private var attemptsByPID: [Int32: Int] = [:]

    /// Returns the delay until the next retry, or nil when nothing is left to retry.
    mutating func nextDelay(for pids: Set<Int32>) -> Duration? {
        attemptsByPID = attemptsByPID.filter { pids.contains($0.key) }
        return pids.map { attemptsByPID[$0, default: 0] }
            .filter { $0 < Self.delays.count }
            .min()
            .map { Self.delays[$0] }
    }

    mutating func recordRetry(for pids: Set<Int32>) {
        for pid in pids {
            attemptsByPID[pid, default: 0] += 1
        }
    }
}

/// Selects the menu-bar (accessory) applications that currently take part in window
/// discovery. Most accessory processes never show a window, so reading all of them on
/// every refresh would be wasted work.
struct AccessoryApplicationAdmission: Equatable, Sendable {
    private(set) var admittedPIDs: Set<Int32> = []
    private var reportedPIDs: Set<Int32> = []

    /// Admits an application for the next snapshot because it announced a new window,
    /// even when WindowServer does not list that window on-screen yet.
    mutating func recordWindowCreation(for pid: Int32) {
        reportedPIDs.insert(pid)
    }

    /// Admission starts with a visible normal window. It lasts while the application owns
    /// any normal window, so minimized windows and windows on other Spaces keep their state.
    mutating func update(
        accessoryPIDs: Set<Int32>,
        cgWindows: [CGWindowMetadata],
        minimumSize: CGSize = WindowEligibility.defaultMinimumSize
    ) {
        let normalWindows = cgWindows.filter {
            $0.layer == 0
                && $0.bounds.width >= minimumSize.width
                && $0.bounds.height >= minimumSize.height
        }
        let owners = Set(normalWindows.map(\.ownerPID))
        let visibleOwners = Set(normalWindows.filter(\.isOnScreen).map(\.ownerPID))
        admittedPIDs = admittedPIDs.intersection(owners)
            .union(visibleOwners)
            .union(reportedPIDs)
            .intersection(accessoryPIDs)
        reportedPIDs.removeAll()
    }
}

@MainActor
protocol WindowSnapshotProvider: AnyObject {
    var onChange: (@MainActor @Sendable (WindowSnapshotChange, pid_t) -> Void)? { get set }
    func snapshot() -> RawWindowSnapshot
    func invalidateApplication(_ pid: pid_t)
    func invalidateAllApplications()
    func invalidateWindowServer()
    func stopObservingAccessoryApplications()
    func activate(_ item: TaskbarItem)
    func selectTab(_ tab: TaskbarTab, in item: TaskbarItem)
    func closeTab(_ tab: TaskbarTab, in item: TaskbarItem)
    func closeTabGroup(_ item: TaskbarItem)
    func minimize(_ item: TaskbarItem)
    func fullscreenCapability(for item: TaskbarItem) -> WindowFullscreenCapability?
    func setFullscreen(_ fullscreen: Bool, for item: TaskbarItem)
    func documentURL(for item: TaskbarItem) -> URL?
    func close(_ item: TaskbarItem)
    func applicationMenuCommands(for item: TaskbarItem) -> [ApplicationMenuCommand]
    func performApplicationMenuCommand(_ command: ApplicationMenuCommand, for item: TaskbarItem)
    @discardableResult
    func setHeight(_ height: CGFloat, for item: TaskbarItem) -> Bool
}

extension WindowSnapshotProvider {
    func invalidateApplication(_: pid_t) {}
    func invalidateAllApplications() {}
    func invalidateWindowServer() {}
    func stopObservingAccessoryApplications() {}
    func fullscreenCapability(for _: TaskbarItem) -> WindowFullscreenCapability? { nil }
    func setFullscreen(_: Bool, for _: TaskbarItem) {}
    func documentURL(for _: TaskbarItem) -> URL? { nil }
    func applicationMenuCommands(for _: TaskbarItem) -> [ApplicationMenuCommand] { [] }
    func performApplicationMenuCommand(_: ApplicationMenuCommand, for _: TaskbarItem) {}
}

@MainActor
protocol AccessibilityPermissionProvider: AnyObject {
    func isTrusted() -> Bool
    func requestAccess() -> Bool
}

@MainActor
final class SystemAccessibilityPermissionProvider: AccessibilityPermissionProvider {
    func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    func requestAccess() -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }
}

struct WindowSnapshotEvidence: Equatable, Sendable {
    var isComplete = false
    var knownApplicationPIDs: Set<Int32> = []
    var axWindowListReadPIDs: Set<Int32> = []
    var observedAXWindowIDs: Set<String> = []
    /// Applications whose window list or notifications were temporarily unavailable.
    /// No later event is guaranteed for them, so the store must read them again.
    var retryApplicationPIDs: Set<Int32> = []

    static let unknown = WindowSnapshotEvidence()
}

struct RawWindowSnapshot: Equatable, Sendable {
    let candidates: [WindowCandidate]
    let cgWindows: [CGWindowMetadata]
    var cgAssignments: [Int: Int]? = nil
    let displays: [DisplayDescriptor]
    let frontmostPID: Int32?
    var evidence: WindowSnapshotEvidence = .unknown
}

struct WindowElementIdentityRegistry<Element> {
    private struct Entry {
        let element: Element
        let identifier: String
        var lastSeenGeneration: UInt64
    }

    private var entriesByNamespace: [String: [Entry]] = [:]
    private var generation: UInt64 = 0
    private var nextIdentifier: UInt64 = 0
    private let elementsEqual: (Element, Element) -> Bool

    init(elementsEqual: @escaping (Element, Element) -> Bool) {
        self.elementsEqual = elementsEqual
    }

    mutating func beginSnapshot() {
        generation &+= 1
    }

    mutating func identifier(for element: Element, namespace: String) -> String {
        var entries = entriesByNamespace[namespace] ?? []
        if let index = entries.firstIndex(where: { elementsEqual($0.element, element) }) {
            entries[index].lastSeenGeneration = generation
            let identifier = entries[index].identifier
            entriesByNamespace[namespace] = entries
            return identifier
        }

        nextIdentifier &+= 1
        let identifier = "ax-window:\(namespace):\(nextIdentifier)"
        entries.append(
            Entry(
                element: element,
                identifier: identifier,
                lastSeenGeneration: generation
            )
        )
        entriesByNamespace[namespace] = entries
        return identifier
    }

    mutating func retain(namespace: String) {
        guard var entries = entriesByNamespace[namespace] else { return }
        for index in entries.indices {
            entries[index].lastSeenGeneration = generation
        }
        entriesByNamespace[namespace] = entries
    }

    mutating func endSnapshot() {
        let oldestRetainedGeneration = generation > 1 ? generation - 1 : 0
        entriesByNamespace = entriesByNamespace.compactMapValues { entries in
            let retained = entries.filter {
                $0.lastSeenGeneration >= oldestRetainedGeneration
            }
            return retained.isEmpty ? nil : retained
        }
    }
}

@MainActor
enum NativeTabSelectionSequence {
    @discardableResult
    static func perform(
        activateGroup: () -> Void,
        refreshGroup: () -> Void,
        pressTab: () -> AXError,
        refresh: () -> Void
    ) -> AXError {
        activateGroup()
        refreshGroup()
        let error = pressTab()
        if error == .success {
            refresh()
        }
        return error
    }
}

enum WindowActivationStep: Equatable {
    case unminimize
    case makeMain
    case makeFocusedWindow
    case activateApplication
    case focus
    case raise
}

enum WindowActivationSequence {
    static let preparationSteps: [WindowActivationStep] = [
        .unminimize,
        .makeMain,
        .makeFocusedWindow,
    ]

    static func completionSteps(targetWasPrepared: Bool) -> [WindowActivationStep] {
        targetWasPrepared
            ? [.activateApplication]
            : [.activateApplication, .focus, .raise]
    }
}

enum NativeTabSelectionTarget {
    static func resolve<Element>(
        stableElement: Element?,
        currentElements: [Element],
        index: Int
    ) -> Element? {
        if let stableElement { return stableElement }
        guard currentElements.indices.contains(index) else { return nil }
        return currentElements[index]
    }
}

enum AXFullscreenCapabilityResolver {
    static func resolve(
        readError: AXError,
        value: Bool?,
        settableError: AXError,
        isSettable: Bool
    ) -> WindowFullscreenCapability? {
        guard readError == .success, let value else { return nil }
        return WindowFullscreenCapability(
            isFullscreen: value,
            isSettable: settableError == .success && isSettable)
    }
}

enum AXDocumentURLResolver {
    static func verifiedLocalFileURL(
        from attributeValue: String?,
        fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)
    ) -> URL? {
        guard let attributeValue, !attributeValue.isEmpty,
            attributeValue == attributeValue.trimmingCharacters(in: .whitespacesAndNewlines),
            let url = URL(string: attributeValue),
            url.scheme?.lowercased() == "file",
            url.user == nil,
            url.password == nil,
            url.query == nil,
            url.fragment == nil,
            url.host == nil || url.host?.isEmpty == true || url.host == "localhost",
            url.path.hasPrefix("/"),
            fileExists(url.path)
        else { return nil }
        return url.standardizedFileURL
    }
}

private enum AXWindowAttribute {
    static let fullscreen = NSAccessibility.Attribute(rawValue: "AXFullScreen").rawValue
}

struct ApplicationMenuItemDescriptor: Equatable, Sendable {
    let title: String
    let commandCharacter: String?
    let commandModifiers: UInt32?
    let isEnabled: Bool
    let actions: [String]
}

enum ApplicationMenuCommandMatcher {
    private struct Shortcut {
        let commandCharacter: String
        let commandModifiers: UInt32
    }

    private static let supportedShortcuts = [
        Shortcut(commandCharacter: "n", commandModifiers: 0),
        Shortcut(
            commandCharacter: "n",
            commandModifiers: AXMenuItemModifiers.shift.rawValue),
        Shortcut(commandCharacter: "t", commandModifiers: 0),
    ]

    static func command(for item: ApplicationMenuItemDescriptor) -> ApplicationMenuCommand? {
        guard item.isEnabled,
            item.actions.contains(kAXPressAction),
            let commandCharacter = item.commandCharacter?.lowercased(),
            let commandModifiers = item.commandModifiers,
            supportedShortcuts.contains(where: {
                $0.commandCharacter == commandCharacter
                    && $0.commandModifiers == commandModifiers
            }),
            !item.title.isEmpty
        else { return nil }

        return ApplicationMenuCommand(
            title: item.title,
            commandCharacter: commandCharacter,
            commandModifiers: commandModifiers)
    }

    static func uniqueCommands(
        in items: [ApplicationMenuItemDescriptor]
    ) -> [ApplicationMenuCommand] {
        let commands = items.compactMap(command(for:))
        return supportedShortcuts.compactMap { shortcut in
            let matches = commands.filter {
                $0.commandCharacter == shortcut.commandCharacter
                    && $0.commandModifiers == shortcut.commandModifiers
            }
            return matches.count == 1 ? matches[0] : nil
        }
    }

    static func firstUniqueCommands<Branch>(
        in menuBranches: [Branch],
        descriptors: (Branch) -> [ApplicationMenuItemDescriptor]?
    ) -> [ApplicationMenuCommand] {
        for branch in menuBranches {
            guard let items = descriptors(branch) else { continue }
            let commands = uniqueCommands(in: items)
            if !commands.isEmpty { return commands }
        }
        return []
    }
}

@MainActor
private enum ApplicationMenuCommandResolver {
    private static let traversalLimit = 512

    static func commands(for pid: pid_t) -> [ApplicationMenuCommand] {
        guard let menuBranches = menuBranches(for: pid) else { return [] }
        return ApplicationMenuCommandMatcher.firstUniqueCommands(in: menuBranches) { branch in
            menuItems(in: branch)?.map(\.descriptor)
        }
    }

    static func perform(_ command: ApplicationMenuCommand, for pid: pid_t) -> AXError {
        guard let menuBranches = menuBranches(for: pid) else { return .actionUnsupported }
        for branch in menuBranches {
            guard let menuItems = menuItems(in: branch) else { continue }
            let commands = ApplicationMenuCommandMatcher.uniqueCommands(
                in: menuItems.map(\.descriptor))
            guard !commands.isEmpty else { continue }
            let matches = menuItems.filter {
                ApplicationMenuCommandMatcher.command(for: $0.descriptor) == command
            }
            guard matches.count == 1 else { return .actionUnsupported }
            return AXUIElementPerformAction(matches[0].element, kAXPressAction as CFString)
        }
        return .actionUnsupported
    }

    private static func menuBranches(for pid: pid_t) -> [AXUIElement]? {
        let application = AXUIElementCreateApplication(pid)
        guard let menuBar = elementAttribute(kAXMenuBarAttribute, from: application) else {
            return nil
        }
        let branches = elementArrayAttribute(kAXChildrenAttribute, from: menuBar)
        return branches.isEmpty ? [menuBar] : branches
    }

    private static func menuItems(
        in branch: AXUIElement
    ) -> [(element: AXUIElement, descriptor: ApplicationMenuItemDescriptor)]? {
        var pending = [branch]
        var menuItems: [(AXUIElement, ApplicationMenuItemDescriptor)] = []
        var visitedCount = 0
        while let element = pending.popLast(), visitedCount < traversalLimit {
            visitedCount += 1
            if let descriptor = descriptor(for: element) {
                menuItems.append((element, descriptor))
            }
            pending.append(
                contentsOf: elementArrayAttribute(kAXChildrenAttribute, from: element).reversed())
        }
        guard pending.isEmpty else { return nil }
        return menuItems
    }

    private static func descriptor(for element: AXUIElement) -> ApplicationMenuItemDescriptor? {
        guard axStringAttribute(kAXRoleAttribute, from: element) == kAXMenuItemRole,
            let title = axStringAttribute(kAXTitleAttribute, from: element),
            let isEnabled = boolAttribute(kAXEnabledAttribute, from: element)
        else { return nil }

        var rawActions: CFArray?
        guard AXUIElementCopyActionNames(element, &rawActions) == .success,
            let actions = rawActions as? [String]
        else { return nil }
        return ApplicationMenuItemDescriptor(
            title: title,
            commandCharacter: axStringAttribute(kAXMenuItemCmdCharAttribute, from: element),
            commandModifiers: uint32Attribute(
                kAXMenuItemCmdModifiersAttribute, from: element),
            isEnabled: isEnabled,
            actions: actions
        )
    }

    private static func elementAttribute(
        _ attribute: String,
        from element: AXUIElement
    ) -> AXUIElement? {
        var rawValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue) == .success,
            let rawValue,
            CFGetTypeID(rawValue) == AXUIElementGetTypeID()
        else { return nil }
        return (rawValue as! AXUIElement)
    }

    private static func elementArrayAttribute(
        _ attribute: String,
        from element: AXUIElement
    ) -> [AXUIElement] {
        var rawValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue) == .success,
            let values = rawValue as? NSArray
        else { return [] }
        return values.compactMap { value in
            let rawElement = value as CFTypeRef
            guard CFGetTypeID(rawElement) == AXUIElementGetTypeID() else { return nil }
            return (rawElement as! AXUIElement)
        }
    }

    private static func boolAttribute(
        _ attribute: String,
        from element: AXUIElement
    ) -> Bool? {
        var rawValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue) == .success,
            let number = rawValue as? NSNumber
        else { return nil }
        return number.boolValue
    }

    private static func uint32Attribute(
        _ attribute: String,
        from element: AXUIElement
    ) -> UInt32? {
        var rawValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue) == .success,
            let number = rawValue as? NSNumber
        else { return nil }
        return number.uint32Value
    }
}

@MainActor
final class SystemWindowSnapshotProvider: WindowSnapshotProvider {
    /// Bounds a single synchronous AX request so one unresponsive process cannot
    /// indefinitely block TinyTaskbar's main-actor refresh path.
    private static let messagingTimeoutSeconds: Float = 0.25
    private let logger = Logger(subsystem: "com.tinytaskbar", category: "accessibility")
    private let selfPID = ProcessInfo.processInfo.processIdentifier
    private lazy var inspector = AXWindowInspector(logger: logger)
    private lazy var observerRegistry = AXObserverRegistry(logger: logger) {
        [weak self] pid, notification in
        self?.invalidateApplication(pid)
        if WindowSnapshotChange.invalidatesWindowServer(forAXNotification: notification) {
            self?.invalidateWindowServer()
        }
        self?.onChange?(.fromAXNotification(notification), pid)
    }
    private lazy var accessoryWindowWatcher = AccessoryWindowWatcher(
        logger: logger,
        onWindowCreated: { [weak self] pid in
            self?.accessoryAdmission.recordWindowCreation(for: pid)
            self?.publishChange(.ordinary, for: pid)
        },
        onRegistered: { [weak self] pid in
            // A window can open before its application is being watched.
            self?.publishChange(.ordinary, for: pid)
        }
    )
    private var accessoryAdmission = AccessoryApplicationAdmission()
    private var identityRegistry = WindowElementIdentityRegistry<AXUIElement> {
        CFEqual($0, $1)
    }
    private var tabGroupIdentityRegistry = WindowElementIdentityRegistry<AXUIElement> {
        CFEqual($0, $1)
    }
    private var tabIdentityRegistry = WindowElementIdentityRegistry<AXUIElement> {
        CFEqual($0, $1)
    }
    private var axElementsByStableKey: [String: AXUIElement] = [:]
    private var axElementsByPhysicalIdentity: [AXPhysicalWindowIdentity: AXUIElement] = [:]
    private var axTabElementsByID: [String: AXUIElement] = [:]
    private var axTabElementsByGroupID: [String: [AXUIElement]] = [:]
    private var axTabGroupsByPID: [Int32: [[AXUIElement]]] = [:]
    private var axWindowElementsByGroupID: [String: [AXUIElement]] = [:]
    private var axWindowGroupsByPID: [Int32: [[AXUIElement]]] = [:]
    private var activationPoliciesByPID: [pid_t: NSApplication.ActivationPolicy] = [:]
    private var cachedEnumerationsByPID: [pid_t: AXWindowEnumerationResult] = [:]
    private var applicationMenuCommandsByPID: [pid_t: [ApplicationMenuCommand]] = [:]
    private var dirtyApplicationPIDs: Set<pid_t> = []
    private var refreshAllApplications = true
    private var lastFrontmostPID: pid_t?
    private var cachedCGWindows: [CGWindowMetadata]?
    private var refreshWindowServer = true

    var onChange: (@MainActor @Sendable (WindowSnapshotChange, pid_t) -> Void)?

    init() {
        let error = AXUIElementSetMessagingTimeout(
            AXUIElementCreateSystemWide(),
            Self.messagingTimeoutSeconds
        )
        if error != .success {
            logger.error(
                "could not set AX messaging timeout error=\(error.rawValue, privacy: .public)"
            )
        }
    }

    func invalidateApplication(_ pid: pid_t) {
        guard pid != selfPID else { return }
        applicationMenuCommandsByPID[pid] = nil
        activationPoliciesByPID[pid] = nil
        dirtyApplicationPIDs.insert(pid)
    }

    func invalidateAllApplications() {
        applicationMenuCommandsByPID.removeAll()
        refreshAllApplications = true
        invalidateWindowServer()
    }

    func invalidateWindowServer() {
        refreshWindowServer = true
    }

    func stopObservingAccessoryApplications() {
        accessoryWindowWatcher.stop()
    }

    func applicationMenuCommands(for item: TaskbarItem) -> [ApplicationMenuCommand] {
        if let cachedCommands = applicationMenuCommandsByPID[item.pid] {
            return cachedCommands
        }
        let commands = ApplicationMenuCommandResolver.commands(for: item.pid)
        if !commands.isEmpty {
            applicationMenuCommandsByPID[item.pid] = commands
        }
        return commands
    }

    func performApplicationMenuCommand(
        _ command: ApplicationMenuCommand,
        for item: TaskbarItem
    ) {
        guard let application = NSRunningApplication(processIdentifier: item.pid),
            !application.isTerminated
        else { return }
        if application.isHidden, !application.unhide() {
            logger.debug("menu command could not unhide pid=\(item.pid, privacy: .public)")
        }
        if !application.activate(options: []) {
            logger.debug("menu command could not activate pid=\(item.pid, privacy: .public)")
        }
        let error = ApplicationMenuCommandResolver.perform(command, for: item.pid)
        guard error == .success else {
            logger.debug(
                "menu command unavailable at execution pid=\(item.pid, privacy: .public) error=\(error.rawValue, privacy: .public)"
            )
            return
        }
        publishChange(.ordinary, for: item.pid)
    }

    func snapshot() -> RawWindowSnapshot {
        identityRegistry.beginSnapshot()
        tabGroupIdentityRegistry.beginSnapshot()
        tabIdentityRegistry.beginSnapshot()
        defer {
            identityRegistry.endSnapshot()
            tabGroupIdentityRegistry.endSnapshot()
            tabIdentityRegistry.endSnapshot()
        }
        let cgWindows: [CGWindowMetadata]
        if refreshWindowServer || cachedCGWindows == nil {
            let freshCGWindows = CGWindowReader.allWindows()
            cachedCGWindows = freshCGWindows
            refreshWindowServer = false
            cgWindows = freshCGWindows
        } else {
            cgWindows = cachedCGWindows ?? []
        }
        let displays = DisplayReader.current()
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let runningApplications = NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.processIdentifier != selfPID
        }
        let runningPIDs = Set(runningApplications.map(\.processIdentifier))
        applicationMenuCommandsByPID = applicationMenuCommandsByPID.filter {
            runningPIDs.contains($0.key)
        }
        activationPoliciesByPID = activationPoliciesByPID.filter {
            runningPIDs.contains($0.key)
        }
        var accessoryPIDs: Set<pid_t> = []
        let regularPIDs = Set(
            runningApplications.compactMap { application -> pid_t? in
                let pid = application.processIdentifier
                let policy: NSApplication.ActivationPolicy
                if pid == frontmostPID || activationPoliciesByPID[pid] == nil {
                    policy = application.activationPolicy
                    activationPoliciesByPID[pid] = policy
                } else {
                    policy = activationPoliciesByPID[pid] ?? .prohibited
                }
                if policy == .accessory { accessoryPIDs.insert(pid) }
                return policy == .regular ? pid : nil
            })
        accessoryWindowWatcher.update(applicationPIDs: accessoryPIDs)
        accessoryAdmission.update(accessoryPIDs: accessoryPIDs, cgWindows: cgWindows)
        let discoverablePIDs = regularPIDs.union(accessoryAdmission.admittedPIDs)
        let applications = runningApplications.filter {
            discoverablePIDs.contains($0.processIdentifier)
        }
        let knownApplicationPIDs = Set(applications.map(\.processIdentifier))
        if frontmostPID != lastFrontmostPID {
            if let lastFrontmostPID {
                dirtyApplicationPIDs.insert(lastFrontmostPID)
            }
            if let frontmostPID {
                dirtyApplicationPIDs.insert(frontmostPID)
            }
            lastFrontmostPID = frontmostPID
        }
        cachedEnumerationsByPID = cachedEnumerationsByPID.filter {
            knownApplicationPIDs.contains($0.key)
        }
        dirtyApplicationPIDs.formIntersection(knownApplicationPIDs)
        let refreshPlan = AXApplicationRefreshPlan.resolve(
            runningApplicationPIDs: knownApplicationPIDs,
            cachedApplicationPIDs: Set(cachedEnumerationsByPID.keys),
            dirtyApplicationPIDs: dirtyApplicationPIDs,
            refreshAll: refreshAllApplications
        )

        var candidates: [WindowCandidate] = []
        var applicationInputs: [AXApplicationInput] = []
        var allRecords: [AXWindowRecord] = []
        var nextElements: [String: AXUIElement] = [:]
        var nextTabElements: [String: AXUIElement] = [:]
        var nextTabElementsByGroupID: [String: [AXUIElement]] = [:]
        var nextTabGroupsByPID: [Int32: [[AXUIElement]]] = [:]
        var nextWindowElementsByGroupID: [String: [AXUIElement]] = [:]
        var nextWindowGroupsByPID: [Int32: [String: [AXUIElement]]] = [:]
        var nextPhysicalElements: [AXPhysicalWindowIdentity: AXUIElement] = [:]
        var ambiguousPhysicalIdentities: Set<AXPhysicalWindowIdentity> = []
        var axWindowListReadPIDs: Set<Int32> = []
        var observedAXWindowIDs: Set<String> = []

        for application in applications {
            let pid = application.processIdentifier
            let namespace = String(pid)
            let enumeration: AXWindowEnumerationResult
            if refreshPlan.applicationPIDs.contains(pid) {
                let freshEnumeration = inspector.enumerate(
                    application,
                    applicationIsDiscoverable: true,
                    stableKeyForElement: { [unowned self] element in
                        identityRegistry.identifier(for: element, namespace: namespace)
                    },
                    stableKeyForTabGroup: { [unowned self] element in
                        tabGroupIdentityRegistry.identifier(
                            for: element,
                            namespace: "tab-group:\(namespace)"
                        )
                    },
                    stableKeyForTab: { [unowned self] element in
                        tabIdentityRegistry.identifier(
                            for: element,
                            namespace: "tab:\(namespace)"
                        )
                    }
                )
                if freshEnumeration.didReadWindowList {
                    cachedEnumerationsByPID[pid] = freshEnumeration
                    axWindowListReadPIDs.insert(pid)
                    observedAXWindowIDs.formUnion(freshEnumeration.observedWindowIDs)
                    enumeration = freshEnumeration
                } else if let cachedEnumeration = cachedEnumerationsByPID[pid] {
                    retainIdentityNamespaces(for: namespace)
                    enumeration = cachedEnumeration
                } else {
                    enumeration = freshEnumeration
                }
            } else if let cachedEnumeration = cachedEnumerationsByPID[pid] {
                retainIdentityNamespaces(for: namespace)
                enumeration = cachedEnumeration
            } else {
                // Every uncached application is included by AXApplicationRefreshPlan.
                // Keep this defensive fallback inconclusive if runtime state changes
                // unexpectedly while a snapshot is being assembled.
                dirtyApplicationPIDs.insert(pid)
                enumeration = AXWindowEnumerationResult(
                    records: [], observedWindowIDs: [], didReadWindowList: false)
            }
            let records = enumeration.records
            for record in records {
                nextTabElements.merge(record.tabElementsByID) { current, _ in current }
                if let groupID = record.candidate.nativeTabGroupID,
                    !record.tabElements.isEmpty
                {
                    nextTabElementsByGroupID[groupID] = record.tabElements
                    nextTabGroupsByPID[record.candidate.pid, default: []].append(
                        record.tabElements)
                }
                if let groupID = record.candidate.nativeTabGroupID {
                    nextWindowElementsByGroupID[groupID, default: []].append(record.element)
                    nextWindowGroupsByPID[record.candidate.pid, default: [:]][
                        groupID, default: []
                    ].append(record.element)
                }
            }
            let startIndex = allRecords.count
            allRecords.append(contentsOf: records)
            candidates.append(contentsOf: records.map(\.candidate))
            applicationInputs.append(
                AXApplicationInput(
                    pid: pid,
                    applicationElement: AXUIElementCreateApplication(pid),
                    records: records,
                    startIndex: startIndex
                )
            )
        }
        dirtyApplicationPIDs = AXApplicationRefreshPlan.remainingDirtyApplicationPIDs(
            current: dirtyApplicationPIDs,
            attempted: refreshPlan.applicationPIDs,
            successfullyRead: axWindowListReadPIDs,
            running: knownApplicationPIDs
        )
        refreshAllApplications = false

        let assignments = WindowCGAssignment.assign(
            candidates: candidates,
            cgWindows: cgWindows,
            selfPID: ProcessInfo.processInfo.processIdentifier
        )
        let eligibility = WindowEligibility()
        for (candidateIndex, record) in allRecords.enumerated() {
            let cgWindow = assignments[candidateIndex].map { cgWindows[$0] }
            guard
                record.candidate.isNativeTabGroupRepresentative,
                eligibility.isEligible(
                    record.candidate,
                    selfPID: ProcessInfo.processInfo.processIdentifier
                )
            else {
                continue
            }
            let key = WindowObservationKey.itemKey(
                candidate: record.candidate,
                cgWindow: cgWindow
            )
            nextElements[key] = record.element
            if let cgWindowNumber = record.candidate.cgWindowNumber {
                let identity = AXPhysicalWindowIdentity(
                    pid: record.candidate.pid,
                    cgWindowNumber: cgWindowNumber)
                if nextPhysicalElements.removeValue(forKey: identity) != nil {
                    ambiguousPhysicalIdentities.insert(identity)
                } else if !ambiguousPhysicalIdentities.contains(identity) {
                    nextPhysicalElements[identity] = record.element
                }
            }
        }

        let livePhysicalIdentities = Set(
            cgWindows.compactMap { window -> AXPhysicalWindowIdentity? in
                guard window.layer == 0,
                    knownApplicationPIDs.contains(window.ownerPID),
                    let windowNumber = window.windowNumber
                else { return nil }
                return AXPhysicalWindowIdentity(
                    pid: window.ownerPID,
                    cgWindowNumber: windowNumber)
            })
        // A transient AX timeout can yield no record for a still-live window. State
        // continuity intentionally keeps its button; keep the matching actionable
        // reference too, but only while the exact public physical identity remains
        // unique and live. A successful later enumeration replaces this reference.
        nextPhysicalElements = ActionableReferenceContinuity.resolve(
            current: nextPhysicalElements,
            previous: axElementsByPhysicalIdentity,
            liveKeys: livePhysicalIdentities,
            ambiguousKeys: ambiguousPhysicalIdentities)

        let observerRecords = applicationInputs.map { input in
            var elements: [String: AXUIElement] = [:]
            for (ordinal, record) in input.records.enumerated() {
                let candidateIndex = input.startIndex + ordinal
                let cgWindow = assignments[candidateIndex].map { cgWindows[$0] }
                let key = WindowObservationKey.observerKey(
                    candidate: record.candidate,
                    cgWindow: cgWindow,
                    ordinal: ordinal
                )
                elements[key] = record.element
            }
            return AXApplicationRecord(
                pid: input.pid,
                applicationElement: input.applicationElement,
                windowElements: elements
            )
        }

        // Windows can appear between this read and a late registration. Read those
        // applications once more even when the registration has now succeeded.
        let lateObserverPIDs = observerRegistry.update(with: observerRecords)
        dirtyApplicationPIDs.formUnion(lateObserverPIDs)
        let unreadPIDs = refreshPlan.applicationPIDs.subtracting(axWindowListReadPIDs)
        axElementsByStableKey = nextElements
        axElementsByPhysicalIdentity = nextPhysicalElements
        axTabElementsByID = nextTabElements
        axTabElementsByGroupID = nextTabElementsByGroupID
        axTabGroupsByPID = nextTabGroupsByPID
        axWindowElementsByGroupID = nextWindowElementsByGroupID
        axWindowGroupsByPID = nextWindowGroupsByPID.mapValues { Array($0.values) }

        return RawWindowSnapshot(
            candidates: candidates,
            cgWindows: cgWindows,
            cgAssignments: assignments,
            displays: displays,
            frontmostPID: frontmostPID,
            evidence: WindowSnapshotEvidence(
                isComplete: true,
                knownApplicationPIDs: knownApplicationPIDs,
                axWindowListReadPIDs: axWindowListReadPIDs,
                observedAXWindowIDs: observedAXWindowIDs,
                retryApplicationPIDs: unreadPIDs.union(lateObserverPIDs)
            )
        )
    }

    private func retainIdentityNamespaces(for namespace: String) {
        identityRegistry.retain(namespace: namespace)
        tabGroupIdentityRegistry.retain(namespace: "tab-group:\(namespace)")
        tabIdentityRegistry.retain(namespace: "tab:\(namespace)")
    }

    func activate(_ item: TaskbarItem) {
        let application = NSRunningApplication(processIdentifier: item.pid)
        if application?.isHidden == true, application?.unhide() != true {
            logger.debug(
                "Unhide failed pid=\(item.pid, privacy: .public)"
            )
        }
        guard let element = actionableElement(for: item) else {
            logger.debug(
                "Activation skipped because AX reference is stale for \(item.id, privacy: .public)")
            return
        }

        // Prepare the selected window before activating its application. AppKit activation
        // then brings forward only that main/key window; an app-wide AXFrontmost write here
        // can promote sibling windows too (notably separate Chrome windows). Do not focus or
        // raise the window again after successful preparation: activation is asynchronous,
        // and a second ordering request can visibly bounce through the previous application.
        //
        // The snapshot can race a minimize or focus change. Each operation is best effort;
        // AX documents invalid references and unsupported attributes as ordinary failures.
        var failures: [String] = []
        var targetWasPrepared = false
        let applicationElement = AXUIElementCreateApplication(item.pid)
        let recordFailure: (String) -> Void = { failures.append($0) }
        let performStep: (WindowActivationStep) -> Void = { step in
            switch step {
            case .unminimize:
                let error = AXUIElementSetAttributeValue(
                    element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                if error != .success {
                    recordFailure("unminimize=\(error.rawValue)")
                }
            case .makeMain:
                let error = AXUIElementSetAttributeValue(
                    element, kAXMainAttribute as CFString, kCFBooleanTrue)
                if error == .success {
                    targetWasPrepared = true
                } else {
                    recordFailure("main=\(error.rawValue)")
                }
            case .makeFocusedWindow:
                var isSettable = DarwinBoolean(false)
                let settableError = AXUIElementIsAttributeSettable(
                    applicationElement,
                    kAXFocusedWindowAttribute as CFString,
                    &isSettable
                )
                if settableError == .success, isSettable.boolValue {
                    let error = AXUIElementSetAttributeValue(
                        applicationElement,
                        kAXFocusedWindowAttribute as CFString,
                        element
                    )
                    if error == .success {
                        targetWasPrepared = true
                    } else {
                        recordFailure("focused_window=\(error.rawValue)")
                    }
                } else if settableError != .success {
                    recordFailure("focused_window_settable=\(settableError.rawValue)")
                } else {
                    recordFailure("focused_window=not_settable")
                }
            case .activateApplication:
                if let application {
                    if !application.activate(options: []) {
                        recordFailure("activate=false")
                    }
                } else {
                    recordFailure("application=missing")
                }
            case .focus:
                let error = AXUIElementSetAttributeValue(
                    element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                if error != .success {
                    recordFailure("focus=\(error.rawValue)")
                }
            case .raise:
                let error = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
                if error != .success {
                    recordFailure("raise=\(error.rawValue)")
                }
            }
        }
        for step in WindowActivationSequence.preparationSteps {
            performStep(step)
        }
        for step in WindowActivationSequence.completionSteps(
            targetWasPrepared: targetWasPrepared)
        {
            performStep(step)
        }
        if !failures.isEmpty {
            let summary = failures.joined(separator: ",")
            logger.debug(
                "activation completed with failures pid=\(item.pid, privacy: .public) operations=\(summary, privacy: .public)"
            )
        }

        publishChange(.ordinary, for: item.pid)
    }

    func selectTab(_ tab: TaskbarTab, in item: TaskbarItem) {
        var foundCurrentElement = false
        let pressError = NativeTabSelectionSequence.perform(
            activateGroup: { activate(item) },
            refreshGroup: {
                invalidateApplication(item.pid)
                _ = snapshot()
            },
            pressTab: {
                let elementsForGroup = item.nativeTabGroupID.flatMap {
                    axTabElementsByGroupID[$0]
                }
                let groupsForPID = axTabGroupsByPID[item.pid] ?? []
                let currentElements =
                    elementsForGroup ?? (groupsForPID.count == 1 ? groupsForPID[0] : [])
                guard
                    let tabElement = NativeTabSelectionTarget.resolve(
                        stableElement: axTabElementsByID[tab.id],
                        currentElements: currentElements,
                        index: tab.index)
                else { return .invalidUIElement }
                foundCurrentElement = true
                return AXUIElementPerformAction(tabElement, kAXPressAction as CFString)
            },
            refresh: { publishChange(.ordinary, for: item.pid) }
        )
        if !foundCurrentElement {
            logger.debug(
                "Tab selection stopped because no current AX element exists for \(tab.id, privacy: .public)"
            )
        } else if pressError != .success {
            logger.debug(
                "Tab selection failed pid=\(item.pid, privacy: .public) error=\(pressError.rawValue, privacy: .public)"
            )
        }
    }

    func closeTab(_ tab: TaskbarTab, in item: TaskbarItem) {
        invalidateApplication(item.pid)
        _ = snapshot()
        let currentElements = currentTabElements(for: item)
        guard
            let tabElement = NativeTabSelectionTarget.resolve(
                stableElement: axTabElementsByID[tab.id],
                currentElements: currentElements,
                index: tab.index)
        else {
            logger.debug(
                "Tab close stopped because no current AX element exists for \(tab.id, privacy: .public)"
            )
            return
        }

        let exposesAlternateUI = supportsAction(
            kAXShowAlternateUIAction as String,
            on: tabElement)
        if exposesAlternateUI {
            _ = AXUIElementPerformAction(
                tabElement,
                kAXShowAlternateUIAction as CFString)
        }
        defer {
            if exposesAlternateUI,
                supportsAction(kAXShowDefaultUIAction as String, on: tabElement)
            {
                _ = AXUIElementPerformAction(
                    tabElement,
                    kAXShowDefaultUIAction as CFString)
            }
        }
        guard let closeButton = tabCloseButton(for: tabElement) else {
            logger.debug(
                "Tab close stopped because the tab exposes no close control pid=\(item.pid, privacy: .public)"
            )
            return
        }
        guard supportsAction(kAXPressAction as String, on: closeButton) else {
            logger.debug(
                "Tab close stopped because the close control does not advertise AXPress pid=\(item.pid, privacy: .public)"
            )
            return
        }
        let closeError = AXUIElementPerformAction(closeButton, kAXPressAction as CFString)
        if closeError != .success {
            logger.debug(
                "Tab close failed pid=\(item.pid, privacy: .public) error=\(closeError.rawValue, privacy: .public)"
            )
        }
        publishChange(
            closeError == .success ? .windowDestroyed : .ordinary,
            for: item.pid
        )
    }

    func closeTabGroup(_ item: TaskbarItem) {
        invalidateApplication(item.pid)
        _ = snapshot()
        let elementsForGroup = item.nativeTabGroupID.flatMap {
            axWindowElementsByGroupID[$0]
        }
        let groupsForPID = axWindowGroupsByPID[item.pid] ?? []
        let windowElements =
            elementsForGroup ?? (groupsForPID.count == 1 ? groupsForPID[0] : [])
        guard !windowElements.isEmpty else {
            close(item)
            return
        }
        var didCloseWindow = false
        for element in windowElements {
            didCloseWindow = pressCloseButton(for: element) == .success || didCloseWindow
        }
        publishChange(
            didCloseWindow ? .windowDestroyed : .ordinary,
            for: item.pid
        )
    }

    func minimize(_ item: TaskbarItem) {
        guard let element = actionableElement(for: item) else {
            logger.debug(
                "Minimize skipped because AX reference is stale for \(item.id, privacy: .public)"
            )
            return
        }

        let error = AXUIElementSetAttributeValue(
            element,
            kAXMinimizedAttribute as CFString,
            kCFBooleanTrue
        )
        if error != .success {
            logger.debug(
                "Minimize failed pid=\(item.pid, privacy: .public) error=\(error.rawValue, privacy: .public)"
            )
        }
        publishChange(.ordinary, for: item.pid)
    }

    func fullscreenCapability(for item: TaskbarItem) -> WindowFullscreenCapability? {
        guard let element = actionableElement(for: item) else { return nil }
        var rawValue: CFTypeRef?
        let readError = AXUIElementCopyAttributeValue(
            element, AXWindowAttribute.fullscreen as CFString, &rawValue)
        let value = (rawValue as? NSNumber)?.boolValue
        guard readError == .success, value != nil else {
            return AXFullscreenCapabilityResolver.resolve(
                readError: readError,
                value: value,
                settableError: .failure,
                isSettable: false)
        }
        var isSettable = DarwinBoolean(false)
        let settableError = AXUIElementIsAttributeSettable(
            element, AXWindowAttribute.fullscreen as CFString, &isSettable)
        return AXFullscreenCapabilityResolver.resolve(
            readError: readError,
            value: value,
            settableError: settableError,
            isSettable: isSettable.boolValue)
    }

    func setFullscreen(_ fullscreen: Bool, for item: TaskbarItem) {
        guard let element = actionableElement(for: item) else {
            logger.debug(
                "Fullscreen update skipped because AX reference is stale for \(item.id, privacy: .public)"
            )
            return
        }
        let error = AXUIElementSetAttributeValue(
            element,
            AXWindowAttribute.fullscreen as CFString,
            fullscreen ? kCFBooleanTrue : kCFBooleanFalse
        )
        if error != .success {
            logger.debug(
                "Fullscreen update failed pid=\(item.pid, privacy: .public) error=\(error.rawValue, privacy: .public)"
            )
        }
        publishChange(.ordinary, for: item.pid)
    }

    func documentURL(for item: TaskbarItem) -> URL? {
        guard let element = actionableElement(for: item) else { return nil }
        var rawValue: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                element, kAXDocumentAttribute as CFString, &rawValue) == .success,
            let attributeValue = rawValue as? String
        else { return nil }
        return AXDocumentURLResolver.verifiedLocalFileURL(from: attributeValue)
    }

    func close(_ item: TaskbarItem) {
        guard let element = actionableElement(for: item) else {
            logger.debug(
                "Close skipped because AX reference is stale for \(item.id, privacy: .public)")
            return
        }

        let pressError = pressCloseButton(for: element)
        if pressError == .success {
            axElementsByStableKey.removeValue(forKey: item.id)
            if let cgWindowNumber = item.cgWindowNumber {
                axElementsByPhysicalIdentity.removeValue(
                    forKey: AXPhysicalWindowIdentity(
                        pid: item.pid,
                        cgWindowNumber: cgWindowNumber))
            }
        } else {
            logger.debug(
                "Close action failed pid=\(item.pid, privacy: .public) error=\(pressError.rawValue, privacy: .public)"
            )
        }
        // A modal save prompt can make AX report cannotComplete even though the
        // press was delivered. Refresh once and let the target application's
        // resulting window state remain authoritative.
        publishChange(
            pressError == .success ? .windowDestroyed : .ordinary,
            for: item.pid
        )
    }

    private func currentTabElements(for item: TaskbarItem) -> [AXUIElement] {
        if let groupID = item.nativeTabGroupID,
            let elements = axTabElementsByGroupID[groupID]
        {
            return elements
        }
        let groupsForPID = axTabGroupsByPID[item.pid] ?? []
        return groupsForPID.count == 1 ? groupsForPID[0] : []
    }

    private func tabCloseButton(for tabElement: AXUIElement) -> AXUIElement? {
        axElementArray(kAXChildrenAttribute, from: tabElement).first { element in
            axStringAttribute(kAXSubroleAttribute, from: element)
                == kAXCloseButtonSubrole as String
        }
    }

    private func pressCloseButton(for element: AXUIElement) -> AXError {
        var rawCloseButton: CFTypeRef?
        let copyError = AXUIElementCopyAttributeValue(
            element,
            kAXCloseButtonAttribute as CFString,
            &rawCloseButton
        )
        guard copyError == .success,
            let rawCloseButton,
            CFGetTypeID(rawCloseButton) == AXUIElementGetTypeID()
        else { return copyError }
        return AXUIElementPerformAction(
            rawCloseButton as! AXUIElement,
            kAXPressAction as CFString)
    }

    private func axElementArray(_ attribute: String, from element: AXUIElement) -> [AXUIElement] {
        var rawValue: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue) == .success,
            let rawValue
        else { return [] }
        if let elements = rawValue as? [AXUIElement] { return elements }
        guard let array = rawValue as? NSArray else { return [] }
        return array.compactMap { value in
            let cfValue = value as CFTypeRef
            guard CFGetTypeID(cfValue) == AXUIElementGetTypeID() else { return nil }
            return (cfValue as! AXUIElement)
        }
    }

    private func supportsAction(_ action: String, on element: AXUIElement) -> Bool {
        var rawActions: CFArray?
        guard AXUIElementCopyActionNames(element, &rawActions) == .success,
            let actions = rawActions as? [String]
        else { return false }
        return actions.contains(action)
    }

    @discardableResult
    func setHeight(_ height: CGFloat, for item: TaskbarItem) -> Bool {
        guard height.isFinite, height > 0,
            let element = actionableElement(for: item)
        else {
            logger.debug(
                "Height update skipped because the AX reference or geometry is invalid for \(item.id, privacy: .public)"
            )
            return false
        }

        // Window managers commonly write position and size separately. Preserve the live
        // width so a late taskbar correction cannot undo their horizontal layout.
        var rawSize: CFTypeRef?
        let readError = AXUIElementCopyAttributeValue(
            element, kAXSizeAttribute as CFString, &rawSize)
        guard readError == .success, let rawSize,
            CFGetTypeID(rawSize) == AXValueGetTypeID(),
            let currentSizeValue = rawSize as! AXValue?,
            AXValueGetType(currentSizeValue) == .cgSize
        else {
            logger.debug(
                "Height update skipped because the live width is unavailable pid=\(item.pid, privacy: .public) error=\(readError.rawValue, privacy: .public)"
            )
            return false
        }
        var mutableSize = CGSize.zero
        guard AXValueGetValue(currentSizeValue, .cgSize, &mutableSize),
            mutableSize.width.isFinite, mutableSize.width > 0
        else {
            return false
        }
        mutableSize.height = height
        guard let sizeValue = AXValueCreate(.cgSize, &mutableSize) else { return false }
        let sizeError = AXUIElementSetAttributeValue(
            element, kAXSizeAttribute as CFString, sizeValue)
        let succeeded = sizeError == .success
        if !succeeded {
            logger.debug(
                "Height update failed pid=\(item.pid, privacy: .public) error=\(sizeError.rawValue, privacy: .public)"
            )
        } else {
            updateCachedHeight(height, for: item)
        }
        return succeeded
    }

    private func updateCachedHeight(_ height: CGFloat, for item: TaskbarItem) {
        if let enumeration = cachedEnumerationsByPID[item.pid] {
            let records = enumeration.records.map { record in
                guard record.candidate.represents(item), var frame = record.candidate.frame else {
                    return record
                }
                frame.size.height = height
                return AXWindowRecord(
                    candidate: record.candidate.replacingFrame(frame),
                    element: record.element,
                    tabElementsByID: record.tabElementsByID,
                    tabElements: record.tabElements
                )
            }
            cachedEnumerationsByPID[item.pid] = AXWindowEnumerationResult(
                records: records,
                observedWindowIDs: enumeration.observedWindowIDs,
                didReadWindowList: enumeration.didReadWindowList
            )
        }
        guard let cgWindowNumber = item.cgWindowNumber else { return }
        cachedCGWindows = cachedCGWindows?.map { window in
            guard window.ownerPID == item.pid, window.windowNumber == cgWindowNumber else {
                return window
            }
            var bounds = window.bounds
            bounds.size.height = height
            return CGWindowMetadata(
                windowNumber: window.windowNumber,
                ownerPID: window.ownerPID,
                layer: window.layer,
                bounds: bounds,
                title: window.title,
                isOnScreen: window.isOnScreen
            )
        }
    }

    private func publishChange(_ change: WindowSnapshotChange, for pid: pid_t) {
        invalidateApplication(pid)
        invalidateWindowServer()
        onChange?(change, pid)
    }

    private func actionableElement(for item: TaskbarItem) -> AXUIElement? {
        if let exact = axElementsByStableKey[item.id] { return exact }
        guard let cgWindowNumber = item.cgWindowNumber else { return nil }
        return axElementsByPhysicalIdentity[
            AXPhysicalWindowIdentity(pid: item.pid, cgWindowNumber: cgWindowNumber)
        ]
    }
}

@MainActor
private final class AXWindowInspector {
    private static let windowAttributes: [String] = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXTitleAttribute,
        kAXHiddenAttribute,
        kAXMinimizedAttribute,
        kAXFocusedAttribute,
        kAXMainAttribute,
    ]

    private let logger: Logger

    init(logger: Logger) {
        self.logger = logger
    }

    func enumerate(
        _ application: NSRunningApplication,
        applicationIsDiscoverable: Bool,
        stableKeyForElement: (AXUIElement) -> String,
        stableKeyForTabGroup: (AXUIElement) -> String,
        stableKeyForTab: (AXUIElement) -> String
    ) -> AXWindowEnumerationResult {
        let applicationElement = AXUIElementCreateApplication(application.processIdentifier)
        var rawWindows: CFTypeRef?
        let windowListError = AXUIElementCopyAttributeValue(
            applicationElement,
            kAXWindowsAttribute as CFString,
            &rawWindows
        )
        guard windowListError == .success, let rawWindows else {
            logger.debug(
                "AX window list unavailable pid=\(application.processIdentifier, privacy: .public) error=\(windowListError.rawValue, privacy: .public)"
            )
            return AXWindowEnumerationResult(
                records: [], observedWindowIDs: [], didReadWindowList: false)
        }

        let windows: [AXUIElement]
        if let typed = rawWindows as? [AXUIElement] {
            windows = typed
        } else if let array = rawWindows as? NSArray {
            windows = array.compactMap { value in
                let cfValue = value as CFTypeRef
                guard CFGetTypeID(cfValue) == AXUIElementGetTypeID()
                else {
                    return nil
                }
                return (cfValue as! AXUIElement)
            }
        } else {
            return AXWindowEnumerationResult(
                records: [], observedWindowIDs: [], didReadWindowList: false)
        }

        let applicationName =
            application.localizedName ?? application.bundleIdentifier ?? "Application"
        let applicationIdentity =
            application.bundleIdentifier
            ?? application.bundleURL?.standardizedFileURL.path
            ?? application.executableURL?.standardizedFileURL.path
        var records: [AXWindowRecord] = []
        var observedWindowIDs: Set<String> = []
        var batchFailures: [Int32: Int] = [:]
        var malformedCount = 0

        for element in windows {
            let stableKey = stableKeyForElement(element)
            observedWindowIDs.insert(stableKey)
            var rawWindowNumber = CGWindowID.zero
            let windowIDError = axUIElementGetWindowID(element, &rawWindowNumber)
            let cgWindowNumber =
                windowIDError == .success && rawWindowNumber != 0 ? rawWindowNumber : nil
            var rawValues: CFArray?
            let error = AXUIElementCopyMultipleAttributeValues(
                element,
                Self.windowAttributes as CFArray,
                [],
                &rawValues
            )
            guard error == .success,
                let values = rawValues as? [Any],
                values.count == Self.windowAttributes.count
            else {
                batchFailures[error.rawValue, default: 0] += 1
                continue
            }

            guard let role = stringValue(values[0]),
                let subrole = stringValue(values[1]),
                let position = pointValue(values[2]),
                let size = sizeValue(values[3])
            else {
                malformedCount += 1
                continue
            }

            let axFrame = CGRect(origin: position, size: size)
            var candidate = WindowCandidate(
                stableKey: stableKey,
                cgWindowNumber: cgWindowNumber,
                pid: application.processIdentifier,
                applicationName: applicationName,
                applicationIdentity: applicationIdentity,
                applicationBundlePath: application.bundleURL?.standardizedFileURL.path
                    ?? application.executableURL?.standardizedFileURL.path,
                localizedApplicationName: applicationName,
                applicationIsRunning: !application.isTerminated,
                applicationIsDiscoverable: applicationIsDiscoverable,
                applicationIsHidden: application.isHidden,
                role: role,
                subrole: subrole,
                title: stringValue(values[4]) ?? "",
                frame: axFrame,
                isHidden: boolValue(values[5]) ?? false,
                isMinimized: boolValue(values[6]) ?? false,
                isFullscreen: boolAttribute(AXWindowAttribute.fullscreen, from: element) ?? false,
                isFocused: boolValue(values[7]) ?? false,
                isMain: boolValue(values[8]) ?? false
            )
            let nativeTabGroup = inspectNativeTabGroup(
                in: element,
                stableKeyForTabGroup: stableKeyForTabGroup,
                stableKeyForTab: stableKeyForTab
            )
            if let nativeTabGroup {
                candidate = candidate.assigningNativeTabGroup(
                    id: nativeTabGroup.id,
                    tabs: nativeTabGroup.tabs
                )
            }
            records.append(
                AXWindowRecord(
                    candidate: candidate,
                    element: element,
                    tabElementsByID: nativeTabGroup?.elementsByID ?? [:],
                    tabElements: nativeTabGroup?.elements ?? []
                )
            )
        }

        if !batchFailures.isEmpty || malformedCount > 0 {
            let errors = batchFailures.keys.sorted().map { code in
                "\(code):\(batchFailures[code] ?? 0)"
            }.joined(separator: ",")
            logger.debug(
                "AX window attributes skipped pid=\(application.processIdentifier, privacy: .public) batch_errors=\(errors, privacy: .public) malformed=\(malformedCount, privacy: .public)"
            )
        }
        return AXWindowEnumerationResult(
            records: assignNativeTabGroupMembership(records),
            observedWindowIDs: observedWindowIDs,
            didReadWindowList: true
        )
    }

    private func inspectNativeTabGroup(
        in window: AXUIElement,
        stableKeyForTabGroup: (AXUIElement) -> String,
        stableKeyForTab: (AXUIElement) -> String
    ) -> AXNativeTabGroupInspection? {
        guard let children = elementArrayAttribute(kAXChildrenAttribute, from: window) else {
            return nil
        }
        let tabGroups = children.filter {
            axStringAttribute(kAXRoleAttribute, from: $0) == kAXTabGroupRole as String
        }
        guard tabGroups.count == 1,
            let tabElements = elementArrayAttribute(kAXTabsAttribute, from: tabGroups[0]),
            tabElements.count > 1
        else {
            return nil
        }

        var tabs: [TaskbarTab] = []
        var elementsByID: [String: AXUIElement] = [:]
        for (index, element) in tabElements.enumerated() {
            let attributes = [
                kAXRoleAttribute,
                kAXSubroleAttribute,
                kAXTitleAttribute,
                kAXValueAttribute,
            ]
            var rawValues: CFArray?
            guard
                AXUIElementCopyMultipleAttributeValues(
                    element,
                    attributes as CFArray,
                    [],
                    &rawValues
                ) == .success,
                let values = rawValues as? [Any],
                values.count == attributes.count,
                stringValue(values[0]) == kAXRadioButtonRole as String,
                stringValue(values[1]) == NSAccessibility.Subrole.tabButtonSubrole.rawValue
            else {
                return nil
            }
            let id = stableKeyForTab(element)
            let title = stringValue(values[2]) ?? "Tab \(index + 1)"
            tabs.append(
                TaskbarTab(
                    id: id,
                    title: title,
                    isSelected: boolValue(values[3]) ?? false,
                    index: index
                )
            )
            elementsByID[id] = element
        }

        return AXNativeTabGroupInspection(
            id: stableKeyForTabGroup(tabGroups[0]),
            tabs: tabs,
            elementsByID: elementsByID,
            elements: tabElements
        )
    }

    private func assignNativeTabGroupMembership(
        _ records: [AXWindowRecord]
    ) -> [AXWindowRecord] {
        let candidates = NativeTabGroupMembershipResolver.assign(records.map(\.candidate))
        return zip(records, candidates).map { record, candidate in
            AXWindowRecord(
                candidate: candidate,
                element: record.element,
                tabElementsByID: record.tabElementsByID,
                tabElements: record.tabElements
            )
        }
    }

    private func elementArrayAttribute(
        _ attribute: String,
        from element: AXUIElement
    ) -> [AXUIElement]? {
        var rawValue: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                element,
                attribute as CFString,
                &rawValue
            ) == .success,
            let rawValue
        else {
            return nil
        }
        if let elements = rawValue as? [AXUIElement] { return elements }
        guard let array = rawValue as? NSArray else { return nil }
        return array.compactMap { value in
            let cfValue = value as CFTypeRef
            guard CFGetTypeID(cfValue) == AXUIElementGetTypeID() else { return nil }
            return (cfValue as! AXUIElement)
        }
    }

    private func stringValue(_ value: Any) -> String? {
        if let string = value as? String { return string }
        if let string = value as? NSString { return string as String }
        return nil
    }

    private func boolValue(_ value: Any) -> Bool? {
        (value as? NSNumber)?.boolValue
    }

    private func boolAttribute(_ attribute: String, from element: AXUIElement) -> Bool? {
        var rawValue: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, attribute as CFString, &rawValue) == .success,
            let rawValue
        else { return nil }
        return boolValue(rawValue)
    }

    private func pointValue(_ value: Any) -> CGPoint? {
        let cfValue = value as CFTypeRef
        guard CFGetTypeID(cfValue) == AXValueGetTypeID(),
            let axValue = cfValue as! AXValue?,
            AXValueGetType(axValue) == .cgPoint
        else {
            return nil
        }
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
        return point
    }

    private func sizeValue(_ value: Any) -> CGSize? {
        let cfValue = value as CFTypeRef
        guard CFGetTypeID(cfValue) == AXValueGetTypeID(),
            let axValue = cfValue as! AXValue?,
            AXValueGetType(axValue) == .cgSize
        else {
            return nil
        }
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
        return size
    }
}

@MainActor
private struct AXWindowEnumerationResult {
    let records: [AXWindowRecord]
    let observedWindowIDs: Set<String>
    let didReadWindowList: Bool
}

@MainActor
private struct AXWindowRecord {
    let candidate: WindowCandidate
    let element: AXUIElement
    let tabElementsByID: [String: AXUIElement]
    let tabElements: [AXUIElement]
}

@MainActor
private struct AXNativeTabGroupInspection {
    let id: String
    let tabs: [TaskbarTab]
    let elementsByID: [String: AXUIElement]
    let elements: [AXUIElement]
}

@MainActor
private struct AXApplicationInput {
    let pid: pid_t
    let applicationElement: AXUIElement
    let records: [AXWindowRecord]
    let startIndex: Int
}

@MainActor
private struct AXApplicationRecord {
    let pid: pid_t
    let applicationElement: AXUIElement
    let windowElements: [String: AXUIElement]
}

@MainActor
private final class AXObserverRegistry {
    private let logger: Logger
    private let onNotification: @MainActor @Sendable (pid_t, String) -> Void
    private var observers: [pid_t: AXApplicationObserver] = [:]

    init(
        logger: Logger,
        onNotification: @escaping @MainActor @Sendable (pid_t, String) -> Void
    ) {
        self.logger = logger
        self.onNotification = onNotification
    }

    /// Returns applications that had, or still have, unregistered notifications.
    func update(with records: [AXApplicationRecord]) -> Set<pid_t> {
        var latePIDs: Set<pid_t> = []
        let activePIDs = Set(records.map(\.pid))
        let stalePIDs = observers.keys.filter { !activePIDs.contains($0) }
        for pid in stalePIDs {
            observers[pid]?.stop()
            observers.removeValue(forKey: pid)
        }

        for record in records {
            let observer: AXApplicationObserver
            if let existing = observers[record.pid] {
                observer = existing
            } else {
                guard
                    let created = AXApplicationObserver(
                        pid: record.pid,
                        applicationElement: record.applicationElement,
                        logger: logger,
                        onNotification: onNotification
                    )
                else {
                    latePIDs.insert(record.pid)
                    continue
                }
                observers[record.pid] = created
                observer = created
            }
            let wasPending = observer.hasPendingNotifications
            observer.updateWindowElements(record.windowElements)
            if wasPending || observer.hasPendingNotifications {
                latePIDs.insert(record.pid)
            }
        }
        return latePIDs
    }
}

/// Listens for new windows of accessory applications without reading their window lists.
/// First contact with a process is comparatively slow, so applications are registered one
/// at a time and the main actor is released in between.
@MainActor
private final class AccessoryWindowWatcher {
    private let logger: Logger
    private let onWindowCreated: @MainActor @Sendable (pid_t) -> Void
    private let onRegistered: @MainActor @Sendable (pid_t) -> Void
    private var observers: [pid_t: AXApplicationObserver] = [:]
    private var applicationPIDs: Set<pid_t> = []
    private var unregisteredPIDs: Set<pid_t> = []
    private var retrySchedule = SnapshotRetrySchedule()
    private var registration: Task<Void, Never>?

    init(
        logger: Logger,
        onWindowCreated: @escaping @MainActor @Sendable (pid_t) -> Void,
        onRegistered: @escaping @MainActor @Sendable (pid_t) -> Void
    ) {
        self.logger = logger
        self.onWindowCreated = onWindowCreated
        self.onRegistered = onRegistered
    }

    func update(applicationPIDs current: Set<pid_t>) {
        guard current != applicationPIDs else { return }
        for pid in applicationPIDs.subtracting(current) {
            observers.removeValue(forKey: pid)?.stop()
        }
        let added = current.subtracting(applicationPIDs)
        applicationPIDs = current
        unregisteredPIDs = unregisteredPIDs.intersection(current).union(added)
        guard !added.isEmpty else { return }
        registration?.cancel()
        registration = Task { @MainActor [weak self] in
            await self?.registerPendingApplications()
        }
    }

    func stop() {
        registration?.cancel()
        registration = nil
        for observer in observers.values {
            observer.stop()
        }
        observers.removeAll()
        applicationPIDs.removeAll()
        unregisteredPIDs.removeAll()
    }

    private func registerPendingApplications() async {
        while !Task.isCancelled {
            var registeredPID: pid_t?
            for pid in unregisteredPIDs {
                await Task.yield()
                guard !Task.isCancelled else { return }
                guard unregisteredPIDs.contains(pid), register(pid) else { continue }
                unregisteredPIDs.remove(pid)
                registeredPID = pid
            }
            if let registeredPID { onRegistered(registeredPID) }
            guard let delay = retrySchedule.nextDelay(for: unregisteredPIDs) else { return }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            retrySchedule.recordRetry(for: unregisteredPIDs)
        }
    }

    private func register(_ pid: pid_t) -> Bool {
        let observer: AXApplicationObserver
        if let existing = observers[pid] {
            observer = existing
        } else {
            guard
                let created = AXApplicationObserver(
                    pid: pid,
                    applicationElement: AXUIElementCreateApplication(pid),
                    applicationNotifications: [kAXWindowCreatedNotification],
                    logger: logger,
                    onNotification: { [onWindowCreated] pid, _ in onWindowCreated(pid) }
                )
            else { return false }
            observers[pid] = created
            observer = created
        }
        observer.updateWindowElements([:])
        return !observer.hasPendingNotifications
    }
}

@MainActor
private final class AXApplicationObserver: @unchecked Sendable {
    static let allApplicationNotifications: [String] = [
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXApplicationHiddenNotification,
        kAXApplicationShownNotification,
    ]

    private let pid: pid_t
    private let logger: Logger
    private let onNotification: @MainActor @Sendable (pid_t, String) -> Void
    private var observer: AXObserver?
    private var applicationElement: AXUIElement
    private var windowElements: [String: AXUIElement] = [:]
    private var applicationRegistration: AXNotificationRegistration
    private var windowRegistrations: [String: AXNotificationRegistration] = [:]

    var hasPendingNotifications: Bool {
        !applicationRegistration.pending.isEmpty || !windowRegistrations.isEmpty
    }

    init?(
        pid: pid_t,
        applicationElement: AXUIElement,
        applicationNotifications: [String] = AXApplicationObserver.allApplicationNotifications,
        logger: Logger,
        onNotification: @escaping @MainActor @Sendable (pid_t, String) -> Void
    ) {
        self.pid = pid
        applicationRegistration = AXNotificationRegistration(applicationNotifications)
        self.applicationElement = applicationElement
        self.logger = logger
        self.onNotification = onNotification

        var createdObserver: AXObserver?
        let error = AXObserverCreate(
            pid,
            axObserverCallback,
            &createdObserver
        )
        guard error == .success, let createdObserver else { return nil }
        observer = createdObserver

        let source = AXObserverGetRunLoopSource(createdObserver)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
    }

    private func registerApplicationNotifications() {
        applicationRegistration.register { addNotification($0, to: applicationElement) }
    }

    func updateWindowElements(_ elements: [String: AXUIElement]) {
        guard let observer else { return }
        let notifications: [String] = [
            kAXWindowMovedNotification,
            kAXWindowResizedNotification,
            kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification,
            kAXTitleChangedNotification,
            kAXUIElementDestroyedNotification,
        ]

        for (key, element) in windowElements where elements[key] == nil {
            for notification in notifications {
                _ = AXObserverRemoveNotification(observer, element, notification as CFString)
            }
        }

        windowRegistrations = windowRegistrations.filter { elements[$0.key] != nil }
        for key in elements.keys where windowElements[key] == nil {
            windowRegistrations[key] = AXNotificationRegistration(notifications)
        }
        windowElements = elements

        registerApplicationNotifications()
        guard applicationRegistration.pending.isEmpty else { return }
        for (key, element) in elements {
            guard var registration = windowRegistrations[key] else { continue }
            registration.register { addNotification($0, to: element) }
            windowRegistrations[key] = registration.pending.isEmpty ? nil : registration
            guard registration.pending.isEmpty else { return }
        }
    }

    func stop() {
        guard let observer else { return }
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        self.observer = nil
    }

    private func addNotification(
        _ notification: String,
        to element: AXUIElement
    ) -> AXError {
        guard let observer else { return .invalidUIElementObserver }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let error = AXObserverAddNotification(observer, element, notification as CFString, refcon)
        if error != .success && error != .notificationAlreadyRegistered {
            logger.debug(
                "AX notification unavailable for pid \(self.pid, privacy: .public): \(notification, privacy: .public) (\(error.rawValue, privacy: .public))"
            )
        }
        return error
    }

    nonisolated func notificationReceived(_ notification: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            onNotification(pid, notification)
        }
    }
}

private func axObserverCallback(
    _: AXObserver,
    _: AXUIElement,
    notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let observer = Unmanaged<AXApplicationObserver>.fromOpaque(refcon).takeUnretainedValue()
    observer.notificationReceived(notification as String)
}

enum CGWindowReader {
    static func allWindows() -> [CGWindowMetadata] {
        guard
            let rawWindows = CGWindowListCopyWindowInfo(
                [.optionAll, .excludeDesktopElements],
                kCGNullWindowID
            ) as? [[String: Any]]
        else {
            return []
        }

        return rawWindows.compactMap { dictionary in
            guard let ownerPID = (dictionary[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                let layer = (dictionary[kCGWindowLayer as String] as? NSNumber)?.intValue,
                let rawBounds = dictionary[kCGWindowBounds as String] as? NSDictionary
            else {
                return nil
            }

            var bounds = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(rawBounds as CFDictionary, &bounds) else {
                return nil
            }

            let windowNumber = (dictionary[kCGWindowNumber as String] as? NSNumber)
                .map { UInt32(clamping: $0.int64Value) }
            let title = dictionary[kCGWindowName as String] as? String ?? ""
            let isOnScreen =
                (dictionary[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            return CGWindowMetadata(
                windowNumber: windowNumber,
                ownerPID: ownerPID,
                layer: layer,
                bounds: bounds,
                title: title,
                isOnScreen: isOnScreen
            )
        }
    }
}

enum DisplayReader {
    static func current() -> [DisplayDescriptor] {
        NSScreen.screens.enumerated().map { ordinal, screen in
            let displayNumber =
                screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            let displayID =
                displayNumber.map { CGDirectDisplayID($0.uint32Value) } ?? CGMainDisplayID()
            return DisplayDescriptor(
                identifier: "display:\(displayID):\(ordinal)",
                frame: CGDisplayBounds(displayID),
                appKitFrame: screen.frame,
                appKitVisibleFrame: screen.visibleFrame,
                ordinal: ordinal,
                isMain: displayID == CGMainDisplayID()
            )
        }
    }
}
