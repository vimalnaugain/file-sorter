import AppKit
import Carbon
import Foundation
import ServiceManagement
import UniformTypeIdentifiers

struct Rule: Codable, Equatable {
    var extensions: [String]
    var destination: URL
    var source: URL? = nil
    var filenameContains: String? = nil

    static func parseExtensions(_ input: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))
        return Set(input.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
            .filter { !$0.isEmpty }).sorted()
    }
}

struct Configuration: Codable {
    var source: URL?
    var rules: [Rule] = []
    var automatic: Bool? = nil
    var additionalSources: [URL]? = nil

    var sortsAutomatically: Bool { automatic ?? true }
    var sources: [URL] { ([source].compactMap { $0 }) + (additionalSources ?? []) }

    func rules(for folder: URL) -> [Rule] {
        rules.filter { ($0.source ?? source) == folder }
    }
}

struct MoveRecord: Codable {
    var id = UUID()
    let original: URL
    let destination: URL
    let date: Date
    let identity: FileIdentity?
    var undone = false
}

struct FileIdentity: Codable, Equatable {
    let device: UInt64
    let inode: UInt64
    let size: UInt64
    let modified: Date

    init(url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else { throw SortError.fileChanged }
        self.device = device.uint64Value
        self.inode = inode.uint64Value
        self.size = size.uint64Value
        self.modified = modified
    }
}

struct FileStamp: Equatable {
    static let keys: Set<URLResourceKey> = [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey
    ]

    let size: Int?
    let modified: Date?
    let identity: NSObject?

    init?(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: Self.keys)
        guard values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        size = values.fileSize
        modified = values.contentModificationDate
        identity = values.fileResourceIdentifier as? NSObject
    }
}

struct DownloadTracker {
    private var lastScan: [URL: FileStamp]?
    private var pending: [URL: TimeInterval] = [:]

    mutating func ignore(_ url: URL, stamp: FileStamp) {
        lastScan?[url] = stamp
        pending.removeValue(forKey: url)
    }

    mutating func observe(_ snapshot: [URL: FileStamp], at now: TimeInterval) -> [URL: FileStamp] {
        defer { lastScan = snapshot }
        guard let lastScan else { return [:] }

        pending = pending.filter { snapshot[$0.key] != nil }
        var ready: [URL: FileStamp] = [:]
        for (url, stamp) in snapshot {
            if lastScan[url] != stamp {
                pending[url] = now
            } else if let since = pending[url], now - since >= 3 {
                ready[url] = stamp
                pending.removeValue(forKey: url)
            }
        }
        return ready
    }
}

struct SortReport {
    var moved = 0
    var unmatched = 0
    var failed = 0
    var changed = 0
    var errors: [String] = []
    var moves: [MoveRecord] = []

    mutating func append(_ other: SortReport) {
        moved += other.moved
        unmatched += other.unmatched
        failed += other.failed
        changed += other.changed
        errors = Array((errors + other.errors).prefix(8))
        moves += other.moves
    }
}

struct SortJob {
    let source: URL
    let rules: [Rule]
    let candidates: [URL: FileStamp]
}

struct RulesBackup: Codable {
    let format: Int
    let home: URL
    let configuration: Configuration

    init(configuration: Configuration) {
        format = 1
        home = FileManager.default.homeDirectoryForCurrentUser
        self.configuration = configuration
    }

    func translated(to newHome: URL) throws -> Configuration {
        guard format == 1, home.isFileURL, configuration.sources.allSatisfy(\.isFileURL),
              configuration.rules.allSatisfy({ rule in
                  rule.destination.isFileURL && (rule.source?.isFileURL ?? true) && !rule.extensions.isEmpty &&
                      rule.extensions.allSatisfy { Rule.parseExtensions($0) == [$0] }
              }),
              configuration.rules.allSatisfy({ rule in
                  guard let source = rule.source ?? configuration.source else { return false }
                  return configuration.sources.contains(source)
              }) else { throw CocoaError(.fileReadCorruptFile) }
        func translate(_ url: URL) -> URL {
            let from = home.standardizedFileURL.path
            let path = url.standardizedFileURL.path
            if path == from { return newHome }
            let prefix = from.hasSuffix("/") ? from : from + "/"
            guard path.hasPrefix(prefix) else { return url }
            return newHome.appendingPathComponent(String(path.dropFirst(prefix.count)), isDirectory: true)
        }
        var next = configuration
        next.source = configuration.source.map(translate)
        next.additionalSources = configuration.additionalSources?.map(translate)
        next.rules = configuration.rules.map { rule in
            var updated = rule
            updated.source = rule.source.map(translate)
            updated.destination = translate(rule.destination)
            return updated
        }
        return next
    }
}

enum SortError: LocalizedError {
    case sameFolder
    case invalidDestination
    case duplicateExtension(String)
    case fileChanged

    var errorDescription: String? {
        switch self {
        case .sameFolder: return "Choose a destination different from the source folder."
        case .invalidDestination: return "The destination must be an existing folder."
        case .duplicateExtension(let ext): return "A rule already exists for .\(ext)."
        case .fileChanged: return "The moved file has changed or is missing."
        }
    }
}

struct Sorter {
    private let files = FileManager.default

    static func canonical(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private func matchingRule(_ entry: URL, rules: [Rule]) -> Rule? {
        let ext = entry.pathExtension.lowercased()
        let name = entry.deletingPathExtension().lastPathComponent
        let matches = rules.filter { $0.extensions.contains(ext) }
        return matches.first { rule in
            guard let keyword = rule.filenameContains, !keyword.isEmpty else { return false }
            return name.range(of: keyword, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        } ?? matches.first { $0.filenameContains?.isEmpty != false }
    }

    func preview(source: URL, rules: [Rule]) throws -> [URL: FileStamp] {
        try snapshot(source: source, matching: rules).filter { matchingRule($0.key, rules: rules) != nil }
    }

    func destinationFolder(for file: URL, rules: [Rule]) -> URL? {
        matchingRule(file, rules: rules)?.destination
    }

    func undo(_ record: MoveRecord) throws {
        guard let identity = record.identity,
              (try? FileIdentity(url: record.destination)) == identity else { throw SortError.fileChanged }
        try files.moveItem(at: record.destination, to: record.original)
    }

    func snapshot(source: URL, matching rules: [Rule]) throws -> [URL: FileStamp] {
        let extensions = Set(rules.flatMap(\.extensions))
        let partialExtensions: Set<String> = ["crdownload", "download", "part", "partial"]
        let keys = FileStamp.keys
        let entries = try files.contentsOfDirectory(at: Self.canonical(source), includingPropertiesForKeys: Array(keys),
                                                     options: [.skipsHiddenFiles])
        var result: [URL: FileStamp] = [:]
        for entry in entries {
            let ext = entry.pathExtension.lowercased()
            if extensions.contains(ext), !partialExtensions.contains(ext), let stamp = try? FileStamp(entry) {
                result[entry] = stamp
            }
        }
        return result
    }

    func run(source: URL, rules: [Rule], candidates: [URL: FileStamp]? = nil) throws -> SortReport {
        let source = Self.canonical(source)

        // Snapshot the top level once so files cannot be moved again during the run.
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let entries: [URL]
        if let candidates {
            entries = Array(candidates.keys)
        } else {
            entries = try files.contentsOfDirectory(at: source, includingPropertiesForKeys: Array(keys),
                                                    options: [.skipsHiddenFiles])
        }
        var report = SortReport()
        for listedEntry in entries {
            let entry = candidates == nil ? listedEntry : URL(fileURLWithPath: listedEntry.path)
            do {
                if let candidates {
                    let expected = candidates[listedEntry]
                    guard let expected, (try? FileStamp(entry)) == expected else {
                        report.changed += 1
                        continue
                    }
                }
                let attributes = try entry.resourceValues(forKeys: keys)
                guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { continue }
                guard let destination = matchingRule(entry, rules: rules)?.destination else {
                    report.unmatched += 1
                    continue
                }
                let target = try move(entry, to: destination, source: source)
                report.moves.append(MoveRecord(original: entry, destination: target, date: Date(),
                                               identity: try? FileIdentity(url: target)))
                report.moved += 1
            } catch {
                report.failed += 1
                if report.errors.count < 8 {
                    report.errors.append("\(entry.lastPathComponent) — \(error.localizedDescription)")
                }
            }
        }
        return report
    }

    private func move(_ entry: URL, to destination: URL, source: URL) throws -> URL {
        let destination = Self.canonical(destination)
        guard destination.path != source.path else { throw SortError.sameFolder }
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: destination.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SortError.invalidDestination
        }

        let stem = entry.deletingPathExtension().lastPathComponent
        var suffix = 0
        while true {
            let target: URL
            if suffix == 0 {
                target = destination.appendingPathComponent(entry.lastPathComponent)
            } else {
                target = destination.appendingPathComponent("\(stem) (\(suffix))").appendingPathExtension(entry.pathExtension)
            }
            do {
                try files.moveItem(at: entry, to: target)
                return target
            } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                                                      error.code == NSFileWriteFileExistsError {
                suffix += 1
            }
        }
    }
}

@MainActor
final class FileSorterApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let settingsKey = "fileSorterConfiguration"
    private var configuration = Configuration()
    private var activeSource: URL?
    private var currentSource: URL? { activeSource ?? configuration.source }
    private var displayedRules: [Rule] { currentSource.map { configuration.rules(for: $0) } ?? [] }
    private var history: [MoveRecord] = []
    private let historyKey = "fileSorterMoveHistory"
    private var window: NSWindow!
    private let sourcePicker = NSPopUpButton()
    private let statusLabel = NSTextField(wrappingLabelWithString: "Only files directly inside the source folder are sorted.")
    private let table = NSTableView()
    private lazy var sourceButton = NSButton(title: "Add Folder…", target: self, action: #selector(chooseSource))
    private lazy var settingsButton = NSButton(title: "Settings", target: self, action: #selector(showSettings))
    private lazy var historyButton = NSButton(title: "Recent Moves", target: self, action: #selector(showHistory))
    private lazy var removeSourceButton = NSButton(title: "Remove Folder…", target: self, action: #selector(removeSource))
    private lazy var addButton = NSButton(title: "Add Rule…", target: self, action: #selector(addRule))
    private lazy var editButton = NSButton(title: "Edit…", target: self, action: #selector(editRule))
    private lazy var removeButton = NSButton(title: "Remove", target: self, action: #selector(removeRule))
    private lazy var runButton = NSButton(title: "Run", target: self, action: #selector(runSorter))
    private lazy var autoButton = NSButton(
        checkboxWithTitle: "Sort new files automatically", target: self, action: #selector(toggleAutomatic)
    )
    private var running = false
    private var smokeTestFolder: URL?
    private var simulateDownloadAfterBaseline = false
    private var timer: Timer?
    private var trackers: [URL: DownloadTracker] = [:]
    private var scanGeneration = 0
    private var scanning = false
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private var startupButton: NSButton?
    private var updateNotice = NSTextField(labelWithString: "")
    private var updateButton: NSButton?
    private var menuUpdateItem: NSMenuItem?
    private var repoField: NSTextField?
    private var updateTimer: Timer?
    private var updateInProgress = false
    private var installingUpdate = false
    private var pendingUpdate: GitHubRelease?
    private var announcedTag: String?
    private var repo: String {
        UserDefaults.standard.string(forKey: "githubRepository") ??
            Bundle.main.object(forInfoDictionaryKey: "FileSorterRepository") as? String ?? ""
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--settings-smoke-test") {
            makeWindow()
            setupMenuBar()
            let home = FileManager.default.homeDirectoryForCurrentUser
            let downloads = home.appendingPathComponent("Downloads")
            configuration = Configuration(source: downloads, rules: [
                Rule(extensions: ["jpg", "png"], destination: home.appendingPathComponent("Pictures")),
                Rule(extensions: ["pdf"], destination: home.appendingPathComponent("Documents")),
            ])
            refresh()
            showSettings()
            precondition(settingsWindow?.isVisible == true && statusItem?.menu != nil)
            precondition(repoField?.isEditable == true && updateButton?.title == "Update App")
            if let folder = ProcessInfo.processInfo.environment["FILE_SORTER_TEST_PREVIEWS"] {
                for (panel, name) in [(window, "rules"), (settingsWindow, "settings")] {
                    guard let view = panel?.contentView else { continue }
                    view.layoutSubtreeIfNeeded()
                    if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: bitmap)
                        let url = URL(fileURLWithPath: folder).appendingPathComponent(name + ".png")
                        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
                    }
                }
            }
            print("Settings and menu bar controls loaded.")
            exit(0)
        }
        let testAutomaticSort = CommandLine.arguments.contains("--auto-smoke-test")
        if CommandLine.arguments.contains("--ui-smoke-test") || testAutomaticSort {
            makeWindow()
            refresh()
            precondition(window.isVisible && !runButton.isEnabled)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let destination = folder.appendingPathComponent("PDFs")
            try! FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            smokeTestFolder = folder
            configuration = Configuration(
                source: folder,
                rules: [Rule(extensions: ["pdf"], destination: destination)]
            )
            refresh()
            precondition(table.numberOfRows == 1 && runButton.isEnabled)
            if testAutomaticSort {
                try! Data("existing".utf8).write(to: folder.appendingPathComponent("Existing.pdf"))
                simulateDownloadAfterBaseline = true
                restartWatching()
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                    preconditionFailure("Automatic sorting did not complete")
                }
            } else {
                try! Data("test".utf8).write(to: folder.appendingPathComponent("Test.PDF"))
                runButton.performClick(nil)
            }
            return
        }
        var settingsError: String?
        if let data = UserDefaults.standard.data(forKey: settingsKey) {
            do {
                configuration = try JSONDecoder().decode(Configuration.self, from: data)
            } catch {
                settingsError = "Saved rules could not be loaded."
            }
        }
        if let data = UserDefaults.standard.data(forKey: historyKey) {
            history = (try? JSONDecoder().decode([MoveRecord].self, from: data)) ?? []
        }
        let loginLaunch = NSAppleEventManager.shared().currentAppleEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
            == keyAELaunchedAsLogInItem
        makeWindow(show: !loginLaunch)
        setupMenuBar()
        refresh()
        restartWatching()
        scheduleUpdateChecks()
        if let settingsError { statusLabel.stringValue = settingsError }
        if loginLaunch {
            NSApp.setActivationPolicy(.accessory)
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMainWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        running || installingUpdate ? .terminateCancel : .terminateNow
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        if !window.isVisible && settingsWindow?.isVisible != true {
            NSApp.setActivationPolicy(.accessory)
        }
        return false
    }

    private func makeWindow(show: Bool = true) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 480),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "File Sorter"
        window.minSize = NSSize(width: 650, height: 415)
        window.delegate = self

        let menu = NSMenu()
        let appMenuItem = NSMenuItem()
        menu.addItem(appMenuItem)
        let appMenu = NSMenu()
        let settingsItem = appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit File Sorter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        let editMenuItem = NSMenuItem()
        menu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        NSApp.mainMenu = menu

        let heading = NSTextField(labelWithString: "Rules")
        heading.font = .systemFont(ofSize: 26, weight: .semibold)
        let header = NSStackView(views: [heading, NSView(), historyButton, settingsButton])
        header.spacing = 8
        let sourceTitle = NSTextField(labelWithString: "Source")
        sourceTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        sourcePicker.target = self
        sourcePicker.action = #selector(selectSource)
        sourcePicker.setAccessibilityLabel("Source folder")
        sourcePicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let sourceRow = NSStackView(views: [sourceTitle, sourcePicker, NSView(), sourceButton, removeSourceButton])
        sourceRow.spacing = 8

        let extensions = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("extensions"))
        extensions.title = "Extensions"
        extensions.width = 165
        extensions.minWidth = 110
        let destination = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("destination"))
        destination.title = "Move to Folder"
        destination.width = 425
        let name = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        name.title = "Filename Contains"
        name.width = 175
        table.addTableColumn(extensions)
        table.addTableColumn(name)
        table.addTableColumn(destination)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 28
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(editRule)
        table.setAccessibilityLabel("File sorting rules")

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let spacer = NSView()
        let buttons = NSStackView(views: [addButton, editButton, removeButton, spacer, runButton])
        buttons.spacing = 8
        runButton.keyEquivalent = "\r"
        runButton.bezelStyle = .rounded

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 3
        let stack = NSStackView(views: [header, sourceRow, autoButton, scroll, buttons, statusLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sourceRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        window.center()
        if show { window.makeKeyAndOrderFront(nil) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { displayedRules.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard displayedRules.indices.contains(row) else { return nil }
        let rule = displayedRules[row]
        let display: String
        switch column?.identifier.rawValue {
        case "extensions": display = rule.extensions.map { "." + $0 }.joined(separator: ", ")
        case "name": display = rule.filenameContains ?? "Any filename"
        default: display = (rule.destination.path as NSString).abbreviatingWithTildeInPath
        }
        let label = NSTextField(labelWithString: display)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = display
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) { refreshButtons() }

    private func refresh() {
        if let activeSource, !configuration.sources.contains(activeSource) { self.activeSource = nil }
        sourcePicker.removeAllItems()
        if configuration.sources.isEmpty { sourcePicker.addItem(withTitle: "No folder selected") }
        sourcePicker.addItems(withTitles: configuration.sources.map { ($0.path as NSString).abbreviatingWithTildeInPath })
        if let currentSource, let index = configuration.sources.firstIndex(of: currentSource) {
            sourcePicker.selectItem(at: index)
        }
        autoButton.state = configuration.sortsAutomatically ? .on : .off
        table.reloadData()
        refreshButtons()
    }

    private func refreshButtons() {
        let selected = displayedRules.indices.contains(table.selectedRow)
        sourceButton.isEnabled = !running
        sourcePicker.isEnabled = !running && !configuration.sources.isEmpty
        removeSourceButton.isEnabled = !running && currentSource != nil
        addButton.isEnabled = !running && currentSource != nil
        editButton.isEnabled = !running && selected
        removeButton.isEnabled = !running && selected
        autoButton.isEnabled = !running
        runButton.isEnabled = !running && !installingUpdate && !displayedRules.isEmpty
        historyButton.isEnabled = !running
    }

    private func save(_ next: Configuration) {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(next), forKey: settingsKey)
            configuration = next
            refresh()
            restartWatching()
        } catch {
            showAlert("Could not save settings", details: error.localizedDescription)
        }
    }

    private func chooseFolder(title: String, initial: URL?) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = initial
        return panel.runModal() == .OK ? panel.url : nil
    }

    @objc private func chooseSource() {
        let initial = currentSource ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard let source = chooseFolder(title: "Choose Source Folder", initial: initial) else { return }
        var next = configuration
        if let existing = next.sources.first(where: { Sorter.canonical($0).path == Sorter.canonical(source).path }) {
            activeSource = existing
            refresh()
            return
        }
        if next.source == nil { next.source = source } else { next.additionalSources = (next.additionalSources ?? []) + [source] }
        activeSource = source
        save(next)
    }

    @objc private func selectSource() {
        let index = sourcePicker.indexOfSelectedItem
        guard configuration.sources.indices.contains(index) else { return }
        activeSource = configuration.sources[index]
        refresh()
    }

    @objc private func removeSource() {
        guard !running, let source = currentSource else { return }
        let alert = NSAlert()
        alert.messageText = "Remove \(source.lastPathComponent) from File Sorter?"
        alert.informativeText = "This removes its rules from File Sorter. Your files stay where they are."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove Folder").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        var next = configuration
        next.rules.removeAll { ($0.source ?? configuration.source) == source }
        let sources = next.sources.filter { $0 != source }
        next.source = sources.first
        next.additionalSources = Array(sources.dropFirst())
        activeSource = nil
        save(next)
    }

    @objc private func addRule() { showRuleEditor(index: nil) }

    @objc private func editRule() {
        guard !running, displayedRules.indices.contains(table.selectedRow) else { return }
        showRuleEditor(index: table.selectedRow)
    }

    @objc private func removeRule() {
        guard !running, let index = storedRuleIndex(row: table.selectedRow) else { return }
        var next = configuration
        next.rules.remove(at: index)
        save(next)
    }

    private func showRuleEditor(index: Int?) {
        guard !running, let source = currentSource else { return }
        let storedIndex = index.flatMap(storedRuleIndex(row:))
        let existing = storedIndex.map { configuration.rules[$0] }
        let field = NSTextField(string: existing?.extensions.joined(separator: ", ") ?? "")
        field.placeholderString = "pdf, docx"
        field.setAccessibilityLabel("Extensions")
        let keyword = NSTextField(string: existing?.filenameContains ?? "")
        keyword.placeholderString = "Filename contains (optional)"
        keyword.setAccessibilityLabel("Filename contains")
        let editor = NSStackView(views: [field, keyword])
        editor.orientation = .vertical
        editor.spacing = 8
        editor.frame = NSRect(x: 0, y: 0, width: 340, height: 56)
        field.widthAnchor.constraint(equalToConstant: 340).isActive = true
        keyword.widthAnchor.constraint(equalToConstant: 340).isActive = true

        let input = NSAlert()
        input.messageText = index == nil ? "Add Rule" : "Edit Rule"
        input.informativeText = "Enter one or more extensions separated by commas."
        input.accessoryView = editor
        input.addButton(withTitle: "Choose Destination…")
        input.addButton(withTitle: "Cancel")
        input.window.initialFirstResponder = field
        guard input.runModal() == .alertFirstButtonReturn else { return }

        let extensions = Rule.parseExtensions(field.stringValue)
        guard !extensions.isEmpty, extensions.allSatisfy({
            $0.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
        }) else {
            showAlert("Enter valid file extensions", details: "For example, enter pdf, docx.")
            return
        }
        let text = keyword.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let condition: String? = text.isEmpty ? nil : text
        let used = Set(configuration.rules.enumerated().filter { item in
            item.offset != storedIndex && (item.element.source ?? configuration.source) == source &&
                item.element.filenameContains?.lowercased() == condition?.lowercased()
        }.flatMap { $0.element.extensions })
        if let duplicate = extensions.first(where: { used.contains($0) }) {
            showAlert("Extension already has a rule", details: SortError.duplicateExtension(duplicate).localizedDescription)
            return
        }

        guard let destination = chooseFolder(title: "Choose Destination Folder",
                                             initial: existing?.destination ?? source) else { return }
        if Sorter.canonical(source).path == Sorter.canonical(destination).path {
            showAlert("Choose a different folder", details: SortError.sameFolder.localizedDescription)
            return
        }
        let rule = Rule(extensions: extensions, destination: destination, source: source, filenameContains: condition)
        var next = configuration
        if let storedIndex { next.rules[storedIndex] = rule } else { next.rules.append(rule) }
        save(next)
    }

    private func storedRuleIndex(row: Int) -> Int? {
        guard let source = currentSource else { return nil }
        let indices = configuration.rules.indices.filter { (configuration.rules[$0].source ?? configuration.source) == source }
        return indices.indices.contains(row) ? indices[row] : nil
    }

    @objc private func runSorter() {
        guard !running, !installingUpdate, let source = currentSource, !displayedRules.isEmpty else { return }
        let rules = displayedRules
        scanGeneration += 1
        if smokeTestFolder != nil {
            startRun(jobs: [SortJob(source: source, rules: rules, candidates: [:])], automatic: false, scanAll: true)
            return
        }
        running = true
        refreshButtons()
        statusLabel.stringValue = "Preparing preview…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Sorter().preview(source: source, rules: rules) }
            DispatchQueue.main.async { self.presentPreview(result, source: source, rules: rules) }
        }
    }

    private func presentPreview(_ result: Result<[URL: FileStamp], Error>, source: URL, rules: [Rule]) {
        defer { refreshButtons() }
        switch result {
        case .failure(let error):
            running = false
            statusLabel.stringValue = "Could not prepare the preview."
            showAlert(statusLabel.stringValue, details: error.localizedDescription)
        case .success(let files) where files.isEmpty:
            running = false
            statusLabel.stringValue = "No existing files match the rules for \(source.lastPathComponent)."
        case .success(let files):
            let sorter = Sorter()
            let paths = files.keys.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            let lines = paths.compactMap { file -> String? in
                guard let folder = sorter.destinationFolder(for: file, rules: rules) else { return nil }
                return "\(file.lastPathComponent) → \((folder.path as NSString).abbreviatingWithTildeInPath)"
            }
            let preview = NSAlert()
            preview.messageText = "Preview Moves"
            preview.informativeText = "\(files.count) matching files. Incoming files are renamed if a name is already taken."
            preview.accessoryView = textPreview(lines.joined(separator: "\n"))
            preview.addButton(withTitle: "Move Files")
            preview.addButton(withTitle: "Cancel")
            if preview.runModal() == .alertFirstButtonReturn {
                startRun(jobs: [SortJob(source: source, rules: rules, candidates: files)], automatic: false)
            } else {
                running = false
                statusLabel.stringValue = "Preview closed."
            }
        }
    }

    @objc private func toggleAutomatic() {
        var next = configuration
        next.automatic = autoButton.state == .on
        save(next)
    }

    private func restartWatching() {
        timer?.invalidate()
        timer = nil
        trackers.removeAll()
        scanGeneration += 1
        guard configuration.sortsAutomatically, configuration.source != nil, !configuration.rules.isEmpty else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkForDownloads() }
        }
        timer?.tolerance = 0.3
        checkForDownloads()
    }

    private func checkForDownloads() {
        guard !running, !installingUpdate, !scanning, configuration.sortsAutomatically, !configuration.rules.isEmpty else { return }
        let sources = configuration.sources.map { ($0, configuration.rules(for: $0)) }.filter { !$0.1.isEmpty }
        let generation = scanGeneration
        scanning = true
        DispatchQueue.global(qos: .utility).async {
            let results = sources.map { source, rules in
                (source, rules, Result { try Sorter().preview(source: source, rules: rules) })
            }
            DispatchQueue.main.async {
                self.scanning = false
                guard generation == self.scanGeneration, !self.running, !self.installingUpdate else { return }
                var jobs: [SortJob] = []
                for (source, rules, result) in results {
                    switch result {
                    case .success(let snapshot):
                        let candidates = self.trackers[source, default: DownloadTracker()]
                            .observe(snapshot, at: ProcessInfo.processInfo.systemUptime)
                        if self.simulateDownloadAfterBaseline, let folder = self.smokeTestFolder, source == folder {
                            self.simulateDownloadAfterBaseline = false
                            try! Data("test".utf8).write(to: folder.appendingPathComponent("Test.PDF"))
                        }
                        if !candidates.isEmpty { jobs.append(SortJob(source: source, rules: rules, candidates: candidates)) }
                    case .failure(let error):
                        self.statusLabel.stringValue = "Could not check \(source.lastPathComponent). \(error.localizedDescription)"
                    }
                }
                if !jobs.isEmpty {
                    self.startRun(jobs: jobs, automatic: true)
                }
            }
        }
    }

    private func startRun(jobs: [SortJob], automatic: Bool, scanAll: Bool = false) {
        running = true
        statusLabel.stringValue = "Sorting files…"
        refreshButtons()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                var combined = SortReport()
                for job in jobs {
                    combined.append(try Sorter().run(source: job.source, rules: job.rules,
                                                     candidates: scanAll ? nil : job.candidates))
                }
                return combined
            }
            DispatchQueue.main.async { self.finish(result, automatic: automatic) }
        }
    }

    private func finish(_ result: Result<SortReport, Error>, automatic: Bool) {
        running = false
        refreshButtons()
        if let folder = smokeTestFolder {
            let report = try! result.get()
            let output = try! Data(contentsOf: folder.appendingPathComponent("PDFs/Test.PDF"))
            precondition(report.moved == 1 && report.failed == 0 && output == Data("test".utf8))
            precondition(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Test.PDF").path))
            if automatic {
                precondition(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Existing.pdf").path))
            }
            try! FileManager.default.removeItem(at: folder)
            print(automatic ? "Automatic sorting moved a new file and left the existing file in place."
                            : "The Run button moved a test file to its configured folder.")
            exit(0)
        }
        switch result {
        case .success(let report):
            if !report.moves.isEmpty {
                history.insert(contentsOf: report.moves.reversed(), at: 0)
                saveHistory()
                for move in report.moves { ignoreAutomaticMove(at: move.destination) }
            }
            var summary = "\(report.moved) moved, \(report.failed) failed."
            if report.changed > 0 { summary += " \(report.changed) changed or disappeared before moving." }
            statusLabel.stringValue = automatic && report.failed > 0
                ? ([summary] + report.errors.prefix(1)).joined(separator: " ")
                : summary
            if report.failed > 0 && !automatic {
                var details = report.errors
                if report.failed > details.count {
                    details.append("And \(report.failed - details.count) more.")
                }
                showAlert(summary, details: details.joined(separator: "\n"))
            }
        case .failure(let error):
            statusLabel.stringValue = "Could not sort files. \(error.localizedDescription)"
            if !automatic { showAlert("Could not sort files", details: error.localizedDescription) }
        }
    }

    private func showAlert(_ title: String, details: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func textPreview(_ value: String) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 500, height: 210)
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.string = value
            text.font = .systemFont(ofSize: NSFont.systemFontSize)
            text.textContainerInset = NSSize(width: 8, height: 8)
        }
        scroll.borderType = .bezelBorder
        return scroll
    }

    @objc private func openMainWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "folder.badge.gearshape", accessibilityDescription: "File Sorter")
            ?? NSImage(systemSymbolName: "folder", accessibilityDescription: "File Sorter")
        item.button?.image?.isTemplate = true
        let menu = NSMenu()
        let open = menu.addItem(withTitle: "Open File Sorter", action: #selector(openMainWindow), keyEquivalent: "")
        open.target = self
        let recent = menu.addItem(withTitle: "Recent Moves…", action: #selector(showHistory), keyEquivalent: "")
        recent.target = self
        let settings = menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: "")
        settings.target = self
        let update = menu.addItem(withTitle: "Check for Updates…", action: #selector(checkUpdatesFromMenu), keyEquivalent: "")
        update.target = self
        menuUpdateItem = update
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit File Sorter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        statusItem = item
    }

    private func ignoreAutomaticMove(at url: URL) {
        let parent = Sorter.canonical(url.deletingLastPathComponent())
        guard let source = configuration.sources.first(where: { Sorter.canonical($0).path == parent.path }),
              let stamp = try? FileStamp(url) else { return }
        trackers[source]?.ignore(url, stamp: stamp)
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }

    @objc private func showHistory() {
        guard !running, !installingUpdate else { return }
        openMainWindow()
        guard !history.isEmpty else {
            showAlert("Recent Moves", details: "Moved files will appear here.")
            return
        }
        let records = Array(history.prefix(50))
        let rows = records.map { record in
            let time = record.date.formatted(date: .abbreviated, time: .shortened)
            let destination = (record.destination.path as NSString).abbreviatingWithTildeInPath
            return "\(time)   \(destination)\(record.undone ? "   (undone)" : "")"
        }
        let choices = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 500, height: 26))
        let available = records.filter { !$0.undone && $0.identity != nil }
        choices.addItems(withTitles: available.enumerated().map { index, record in
            "\(index + 1). \(record.destination.lastPathComponent) from \(record.original.deletingLastPathComponent().lastPathComponent)"
        })
        let scroll = textPreview(rows.joined(separator: "\n"))
        let accessory = NSStackView(views: available.isEmpty ? [scroll] : [scroll, choices])
        accessory.orientation = .vertical
        accessory.frame = NSRect(x: 0, y: 0, width: 500, height: 250)
        scroll.widthAnchor.constraint(equalToConstant: 500).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 210).isActive = true
        choices.widthAnchor.constraint(equalToConstant: 500).isActive = !available.isEmpty

        let alert = NSAlert()
        alert.messageText = "Recent Moves"
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Done")
        if !available.isEmpty { alert.addButton(withTitle: "Undo Selected Move") }
        guard alert.runModal() == .alertSecondButtonReturn,
              available.indices.contains(choices.indexOfSelectedItem) else { return }
        undoMove(available[choices.indexOfSelectedItem])
    }

    private func undoMove(_ record: MoveRecord) {
        running = true
        scanGeneration += 1
        refreshButtons()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Sorter().undo(record) }
            DispatchQueue.main.async {
                self.running = false
                self.refreshButtons()
                switch result {
                case .success:
                    if let index = self.history.firstIndex(where: { $0.id == record.id }) {
                        self.history[index].undone = true
                        self.saveHistory()
                    }
                    self.ignoreAutomaticMove(at: record.original)
                    self.statusLabel.stringValue = "Restored \(record.original.lastPathComponent)."
                case .failure(let error):
                    self.showAlert("Could not undo this move", details: error.localizedDescription)
                }
            }
        }
    }

    @objc private func showSettings() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let settingsWindow {
            refreshSettings()
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 350),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "File Sorter Settings"
        panel.delegate = self
        settingsWindow = panel
        let login = NSButton(checkboxWithTitle: "Open at login", target: self, action: #selector(toggleLogin))
        startupButton = login
        let export = NSButton(title: "Export Rules…", target: self, action: #selector(exportRules))
        let restore = NSButton(title: "Import Rules…", target: self, action: #selector(importRules))
        let repoInput = NSTextField(string: repo)
        repoInput.placeholderString = "owner/repository"
        repoInput.setAccessibilityLabel("GitHub release repository")
        repoField = repoInput
        let saveRepo = NSButton(title: "Save", target: self, action: #selector(saveRepository))
        saveRepo.setAccessibilityLabel("Save GitHub repository")
        let update = NSButton(title: "Update App", target: self, action: #selector(updateApp))
        updateButton = update
        updateNotice.textColor = .secondaryLabelColor
        updateNotice.lineBreakMode = .byTruncatingTail
        let backupRow = NSStackView(views: [restore, export])
        let releaseRow = NSStackView(views: [repoInput, saveRepo])
        let releaseLabel = NSTextField(labelWithString: "GitHub release repository")
        releaseLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        let installed = NSTextField(labelWithString: "Installed version \(GitHubUpdater.currentVersion)")
        installed.textColor = .secondaryLabelColor
        let separator = NSBox()
        separator.boxType = .separator
        let stack = NSStackView(views: [login, backupRow, separator, releaseLabel, releaseRow, installed, updateNotice, update])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = panel.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            releaseRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            separator.widthAnchor.constraint(equalTo: stack.widthAnchor),
            updateNotice.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        refreshSettings()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    private func refreshSettings() {
        let state = SMAppService.mainApp.status
        startupButton?.state = (state == .enabled || state == .requiresApproval) ? .on : .off
        updateButton?.title = pendingUpdate == nil ? "Update App" : "Install Update"
        updateButton?.isEnabled = !updateInProgress
        settingsButton.title = pendingUpdate == nil ? "Settings" : "Settings • Update Available"
        menuUpdateItem?.title = pendingUpdate == nil ? "Check for Updates…" : "Update Available…"
        statusItem?.button?.toolTip = pendingUpdate == nil ? "File Sorter" : "File Sorter update available"
        statusItem?.button?.image = NSImage(
            systemSymbolName: pendingUpdate == nil ? "folder" : "arrow.down.circle",
            accessibilityDescription: statusItem?.button?.toolTip
        )
        if updateNotice.stringValue.isEmpty && repo.isEmpty {
            updateNotice.stringValue = "Add a GitHub repository to enable update checks."
        }
    }

    @objc private func toggleLogin() {
        do {
            let service = SMAppService.mainApp
            if startupButton?.state == .on {
                try service.register()
                if service.status == .requiresApproval {
                    showAlert("Allow File Sorter at login", details: "Approve File Sorter in System Settings under Login Items.")
                    SMAppService.openSystemSettingsLoginItems()
                }
            } else {
                try service.unregister()
            }
        } catch {
            showAlert("Could not change Open at Login", details: error.localizedDescription)
        }
        refreshSettings()
    }

    @objc private func exportRules() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "File Sorter Rules.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(RulesBackup(configuration: configuration)).write(to: url, options: .atomic)
        } catch {
            showAlert("Could not export rules", details: error.localizedDescription)
        }
    }

    @objc private func importRules() {
        guard !running else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let backup = try JSONDecoder().decode(RulesBackup.self, from: Data(contentsOf: url))
            var next = try backup.translated(to: FileManager.default.homeDirectoryForCurrentUser)
            let alert = NSAlert()
            alert.messageText = "Import \(next.rules.count) rules?"
            alert.informativeText = "This replaces your current source folders and rules. File Sorter will ask you to choose a replacement for any folder it can’t find."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Import")
            guard alert.runModal() == .alertSecondButtonReturn else { return }

            var replacements: [URL: URL] = [:]
            let folders = next.sources + next.rules.map(\.destination)
            for folder in folders where replacements[folder] == nil {
                var isFolder: ObjCBool = false
                if !FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) || !isFolder.boolValue {
                    guard let replacement = chooseFolder(title: "Choose a replacement for \(folder.path)", initial: nil) else { return }
                    replacements[folder] = replacement
                }
            }
            next.source = next.source.map { replacements[$0] ?? $0 }
            next.additionalSources = next.additionalSources?.map { replacements[$0] ?? $0 }
            for index in next.rules.indices {
                let rule = next.rules[index]
                next.rules[index].source = rule.source.map { replacements[$0] ?? $0 }
                next.rules[index].destination = replacements[rule.destination] ?? rule.destination
            }
            let sourcePaths = Set(next.sources.map { Sorter.canonical($0).path })
            guard sourcePaths.count == next.sources.count else {
                showAlert("Choose distinct source folders", details: "Two imported sources point to the same folder.")
                return
            }
            for rule in next.rules {
                if let source = rule.source ?? next.source,
                   Sorter.canonical(source).path == Sorter.canonical(rule.destination).path { throw SortError.sameFolder }
            }
            save(next)
        } catch {
            showAlert("Could not import rules", details: error.localizedDescription)
        }
    }

    @objc private func saveRepository() {
        let value = repoField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let repository = GitHubRepository(value)
        guard value.isEmpty || repository != nil else {
            showAlert("Enter a GitHub repository", details: "Use owner/repository or a GitHub repository URL.")
            return
        }
        UserDefaults.standard.set(repository?.name ?? "", forKey: "githubRepository")
        repoField?.stringValue = repository?.name ?? ""
        pendingUpdate = nil
        announcedTag = nil
        updateNotice.stringValue = ""
        scheduleUpdateChecks()
        refreshSettings()
    }

    private func scheduleUpdateChecks() {
        updateTimer?.invalidate()
        updateTimer = nil
        guard GitHubRepository(repo) != nil else { return }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkForUpdate(showStatus: false) }
        }
        checkForUpdate(showStatus: false)
    }

    @objc private func checkUpdatesFromMenu() {
        showSettings()
        if pendingUpdate == nil { checkForUpdate(showStatus: true) }
    }

    @objc private func updateApp() {
        guard let release = pendingUpdate, let repository = GitHubRepository(repo) else {
            checkForUpdate(showStatus: true)
            return
        }
        guard !running, !updateInProgress else {
            if running { updateNotice.stringValue = "Wait for the current batch to finish." }
            return
        }
        let confirm = NSAlert()
        confirm.messageText = "Install File Sorter \(release.tagName)?"
        confirm.informativeText = "File Sorter will download the release from \(repository.name) and restart."
        confirm.addButton(withTitle: "Install and Restart")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        installingUpdate = true
        updateInProgress = true
        scanGeneration += 1
        updateNotice.stringValue = "Downloading and verifying the update…"
        refreshSettings()
        refreshButtons()
        Task { @MainActor in
            do {
                try await GitHubUpdater().install(release, from: repository)
                let options = NSWorkspace.OpenConfiguration()
                options.createsNewApplicationInstance = true
                NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: options) { _, error in
                    DispatchQueue.main.async {
                        self.installingUpdate = false
                        self.updateInProgress = false
                        if let error {
                            self.showAlert("Update installed", details: "Reopen File Sorter from Finder. \(error.localizedDescription)")
                        }
                        NSApp.terminate(nil)
                    }
                }
            } catch {
                installingUpdate = false
                updateInProgress = false
                updateNotice.stringValue = "Update could not be installed."
                refreshSettings()
                refreshButtons()
                showAlert(updateNotice.stringValue, details: error.localizedDescription)
            }
        }
    }

    private func checkForUpdate(showStatus: Bool) {
        guard !updateInProgress else { return }
        guard let repository = GitHubRepository(repo) else {
            updateNotice.stringValue = "Add a GitHub repository to enable update checks."
            return
        }
        updateInProgress = true
        updateNotice.stringValue = "Checking GitHub…"
        refreshSettings()
        Task { @MainActor in
            let outcome: Result<GitHubRelease, Error>
            do { outcome = .success(try await GitHubUpdater().latest(in: repository)) }
            catch { outcome = .failure(error) }
            updateInProgress = false
            guard repository == GitHubRepository(repo) else {
                refreshSettings()
                checkForUpdate(showStatus: false)
                return
            }
            pendingUpdate = nil
            switch outcome {
            case .success(let release) where release.isNewer(than: GitHubUpdater.currentVersion):
                if (try? GitHubUpdater().asset(for: release, in: repository)) != nil {
                    pendingUpdate = release
                    updateNotice.stringValue = "File Sorter \(release.tagName) is available."
                    if announcedTag != release.tagName {
                        announcedTag = release.tagName
                        statusLabel.stringValue = updateNotice.stringValue
                    }
                } else {
                    updateNotice.stringValue = "Release \(release.tagName) has no installable File Sorter package."
                }
            case .success:
                updateNotice.stringValue = "File Sorter is up to date."
            case .failure(let error):
                updateNotice.stringValue = "Could not check for updates."
                if showStatus { showAlert(updateNotice.stringValue, details: error.localizedDescription) }
            }
            refreshSettings()
        }
    }
}

@main
struct FileSorterMain {
    @MainActor static func main() throws {
        if CommandLine.arguments.contains("--self-test") {
            try selfTest()
        } else if CommandLine.arguments.count == 6 && CommandLine.arguments[1] == "--test-update-archive" {
            let args = CommandLine.arguments
            let archive = URL(fileURLWithPath: args[2])
            let size = try Data(contentsOf: archive, options: .mappedIfSafe).count
            try GitHubUpdater().installArchive(archive, size: size, digest: args[3], tag: args[4],
                                               replacing: URL(fileURLWithPath: args[5]))
            print("Verified and installed the update archive.")
        } else {
            let app = NSApplication.shared
            let delegate = FileSorterApp()
            app.setActivationPolicy(.regular)
            app.delegate = delegate
            app.run()
        }
    }
}

func selfTest() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("file-sorter-test-" + UUID().uuidString)
    let source = root.appendingPathComponent("Source")
    let images = source.appendingPathComponent("Images")
    let docs = root.appendingPathComponent("Documents")
    let nested = source.appendingPathComponent("Nested")
    defer { try? files.removeItem(at: root) }
    for folder in [images, docs, nested] {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    func put(_ name: String, in directory: URL, text: String = "new") throws {
        try Data(text.utf8).write(to: directory.appendingPathComponent(name))
    }
    try put("Photo.JPG", in: source)
    try put("Other.png", in: source)
    try put("Notes.pdf", in: source)
    try put("No rule.txt", in: source)
    try put("Keep.pdf", in: nested)
    try put(".Hidden.pdf", in: source)
    try put("Photo.JPG", in: images, text: "original")
    try files.createSymbolicLink(at: source.appendingPathComponent("Link.pdf"),
                                withDestinationURL: source.appendingPathComponent("Notes.pdf"))
    let extensions = Rule.parseExtensions(".JPG, png jpg")
    precondition(extensions == ["jpg", "png"])
    let rules = [Rule(extensions: extensions, destination: images), Rule(extensions: ["pdf"], destination: docs)]
    let report = try Sorter().run(source: source, rules: rules)
    precondition(report.moved == 3 && report.unmatched == 1 && report.failed == 0)
    let original = try String(contentsOf: images.appendingPathComponent("Photo.JPG"), encoding: .utf8)
    precondition(original == "original")
    precondition(files.fileExists(atPath: images.appendingPathComponent("Photo (1).JPG").path))
    precondition(files.fileExists(atPath: images.appendingPathComponent("Other.png").path))
    precondition(files.fileExists(atPath: docs.appendingPathComponent("Notes.pdf").path))
    precondition(files.fileExists(atPath: nested.appendingPathComponent("Keep.pdf").path))
    precondition(files.fileExists(atPath: source.appendingPathComponent(".Hidden.pdf").path))
    _ = try files.destinationOfSymbolicLink(atPath: source.appendingPathComponent("Link.pdf").path)
    let secondRun = try Sorter().run(source: source, rules: rules)
    precondition(secondRun.moved == 0 && secondRun.failed == 0)
    try put("Stay.pdf", in: source)
    let missing = try Sorter().run(source: source, rules: [Rule(extensions: ["pdf"], destination: root.appendingPathComponent("Missing"))])
    precondition(missing.failed == 1 && files.fileExists(atPath: source.appendingPathComponent("Stay.pdf").path))
    let sameFolder = try Sorter().run(source: source, rules: [Rule(extensions: ["pdf"], destination: source)])
    precondition(sameFolder.failed == 1 && files.fileExists(atPath: source.appendingPathComponent("Stay.pdf").path))
    let config = Configuration(source: source, rules: rules)
    let restored = try JSONDecoder().decode(Configuration.self, from: JSONEncoder().encode(config))
    precondition(restored.source == source && restored.rules == rules)

    let note = report.moves.first { $0.original.lastPathComponent == "Notes.pdf" }!
    try put("Notes.pdf", in: source, text: "keep this")
    do {
        try Sorter().undo(note)
        preconditionFailure("Undo must never overwrite an existing file")
    } catch let error as CocoaError where error.code == .fileWriteFileExists {}
    try files.removeItem(at: note.original)
    try Sorter().undo(note)
    precondition(files.fileExists(atPath: note.original.path))
    precondition(!files.fileExists(atPath: note.destination.path))
    let image = report.moves.first { $0.original.lastPathComponent == "Other.png" }!
    try put("Other.png", in: images, text: "edited after move")
    do {
        try Sorter().undo(image)
        preconditionFailure("Undo must leave changed files in place")
    } catch SortError.fileChanged {}

    try put("INVOICE 123.PDF", in: source)
    let conditional = Rule(extensions: ["pdf"], destination: docs, source: source, filenameContains: "invoice")
    let fallback = Rule(extensions: ["pdf"], destination: images, source: source)
    let sorter = Sorter()
    let preview = try sorter.preview(source: source, rules: [fallback, conditional])
    let invoice = preview.keys.first { $0.lastPathComponent == "INVOICE 123.PDF" }!
    precondition(sorter.destinationFolder(for: invoice, rules: [fallback, conditional]) == docs)
    precondition(files.fileExists(atPath: invoice.path))
    try put("AfterPreview.pdf", in: source)
    let batch = try sorter.run(source: source, rules: [fallback, conditional], candidates: preview)
    precondition(batch.moves.contains { $0.destination.path == docs.appendingPathComponent("INVOICE 123.PDF").path })
    precondition(files.fileExists(atPath: source.appendingPathComponent("AfterPreview.pdf").path))

    let twoSources = Configuration(source: source, rules: [fallback, Rule(extensions: ["pdf"], destination: docs,
                                                                          source: nested)],
                                   additionalSources: [nested])
    precondition(twoSources.rules(for: source) == [fallback] && twoSources.rules(for: nested).count == 1)
    let portable = RulesBackup(configuration: Configuration(
        source: files.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"),
        rules: [Rule(extensions: ["pdf"], destination: files.homeDirectoryForCurrentUser.appendingPathComponent("Documents"))]
    ))
    let backup = try JSONDecoder().decode(RulesBackup.self, from: JSONEncoder().encode(portable))
    let movedBackup = try backup.translated(to: root)
    precondition(movedBackup.source?.path == root.appendingPathComponent("Downloads").path)
    precondition(movedBackup.rules.first?.destination.path == docs.path)

    precondition(GitHubRepository("https://github.com/example/file-sorter.git")?.name == "example/file-sorter")
    precondition(GitHubRepository("https://github.com.evil.test/example/file-sorter") == nil)
    precondition(GitHubUpdater.isNewer("v1.10.0", than: "1.2"))
    precondition(!GitHubUpdater.isNewer("v1.2.0", than: "1.2"))
    precondition(!GitHubUpdater.isNewer("v2.0.0-beta", than: "1.2"))
    let installed = root.appendingPathComponent("installed")
    let replacement = root.appendingPathComponent("replacement")
    try Data("current".utf8).write(to: installed)
    try Data("update".utf8).write(to: replacement)
    try GitHubUpdater.swap(installed: installed, replacement: replacement)
    let swapped = try Data(contentsOf: installed)
    precondition(swapped == Data("update".utf8))
    print("Sorting, preview, Undo, multiple sources, rule backup, and update checks passed.")
}
