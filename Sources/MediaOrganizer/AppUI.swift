import AppKit

/// "Powered by KuttySoft" hyperlink field (https://kuttysoft.com).
private func kuttySoftLinkField(frame: NSRect, alignment: NSTextAlignment) -> NSTextField {
    let field = NSTextField(labelWithString: "")
    field.alignment = alignment
    field.isEditable = false
    field.isSelectable = true
    field.frame = frame
    if let url = URL(string: "https://kuttysoft.com") {
        field.attributedStringValue = NSAttributedString(string: "Powered by KuttySoft", attributes: [
            .link: url,
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
    }
    return field
}

/// Menu-bar controller: status item + popover panel (recent moves,
/// Scan Now, Settings, Quit).
final class StatusBarController: NSObject {
    private let watcher: WatcherService
    private let settingsWindow: SettingsWindowController
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var statusLabel: NSTextField?
    private var activityLabel: NSTextField?
    private var statusMessage = ""

    init(watcher: WatcherService, settingsWindow: SettingsWindowController) {
        self.watcher = watcher
        self.settingsWindow = settingsWindow
        super.init()
        install()
        refresh()
    }

    private func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "Media Organizer")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Media Organizer"
            button.action = #selector(togglePopover)
            button.target = self
        }
        statusItem = item

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = makePanelController()
        self.popover = popover
    }

    @objc private func togglePopover() {
        guard let popover, let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func makePanelController() -> NSViewController {
        let width: CGFloat = 340
        let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 352))

        func label(_ text: String, size: CGFloat, bold: Bool = false, y: CGFloat) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = bold
                ? NSFont.systemFont(ofSize: size, weight: .bold)
                : NSFont.systemFont(ofSize: size)
            field.frame = NSRect(x: 16, y: y, width: width - 32, height: 20)
            field.autoresizingMask = [.width]
            view.addSubview(field)
            return field
        }

        _ = label("Media Organizer", size: 16, bold: true, y: 316)
        statusLabel = label("", size: 11, y: 240)
        statusLabel?.textColor = .secondaryLabelColor
        // Room for watching/destinations/AI/waiting lines.
        statusLabel?.frame = NSRect(x: 16, y: 220, width: width - 32, height: 88)

        let separator = NSBox(frame: NSRect(x: 16, y: 212, width: width - 32, height: 1))
        separator.boxType = .separator
        view.addSubview(separator)

        activityLabel = label("Move history illa. File vandha inga theriyum.", size: 11, y: 92)
        activityLabel?.frame.size.height = 116

        let footer = kuttySoftLinkField(
            frame: NSRect(x: 16, y: 58, width: width - 32, height: 18), alignment: .center)
        view.addSubview(footer)

        func button(_ title: String, x: CGFloat, action: Selector) -> NSButton {
            let btn = NSButton(title: title, target: self, action: action)
            btn.frame = NSRect(x: x, y: 16, width: 96, height: 28)
            view.addSubview(btn)
            return btn
        }
        _ = button("Scan Now", x: 16, action: #selector(scanNow))
        _ = button("Settings", x: 122, action: #selector(openSettings))
        _ = button("Quit", x: 228, action: #selector(quitApp))

        let controller = NSViewController()
        controller.view = view
        return controller
    }

    @objc private func scanNow() {
        Task { await watcher.scanOnce(force: true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.refresh()
        }
    }

    @objc private func openSettings() {
        popover?.performClose(nil)
        settingsWindow.showWindow()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    func setStatusMessage(_ message: String) {
        statusMessage = message
        refresh()
    }

    func refresh() {
        let folders = Settings.shared.watchedFolders.map(\.lastPathComponent).joined(separator: ", ")
        let ai = settingsProviderLabel()
        var text = "Watching: \(folders.isEmpty ? "onnum illa" : folders)\nMoves to: Pictures, Pictures/Screenshot, Videos, Music, Documents\nAI: \(ai)"
        let pending = watcher.organizer.candidateFiles().count
        if pending > 0 {
            text += "\nWaiting: \(pending) files"
        }
        if !statusMessage.isEmpty {
            text += "\n\(statusMessage)"
        } else if let error = watcher.lastAIError {
            text += "\nAI error: \(error)"
        }
        statusLabel?.stringValue = text

        let recent = Array(watcher.organizer.history.suffix(8)).reversed()
        if recent.isEmpty {
            activityLabel?.stringValue = "Move history illa. File vandha inga theriyum."
        } else {
            activityLabel?.stringValue = recent.map { record in
                var line = "\(record.fileName) → \(record.group.folderName)"
                if !record.tags.isEmpty {
                    line += "  [" + record.tags.joined(separator: ", ") + "]"
                }
                return line
            }.joined(separator: "\n")
        }
    }

    private func settingsProviderLabel() -> String {
        switch Settings.shared.provider {
        case .off: return "Off (rules only)"
        case .ollama: return "Ollama"
        case .custom: return "Custom URL"
        }
    }
}

/// Settings window: watched folders, settle time, AI provider
/// (Ollama / Custom URL), image-send toggle, test connection.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let settings = Settings.shared

    private var watchDownloadsBox: NSButton!
    private var watchDocumentsBox: NSButton!
    private var watchDesktopBox: NSButton!
    private var settleSlider: NSSlider!
    private var settleValue: NSTextField!
    private var providerPopup: NSPopUpButton!
    private var ollamaURLField: NSTextField!
    private var ollamaModelField: NSTextField!
    private var customURLField: NSTextField!
    private var customModelField: NSTextField!
    private var customKeyField: NSSecureTextField!
    private var sendImageBox: NSButton!
    private var testResultLabel: NSTextField!

    func showWindow() {
        if window == nil {
            buildWindow()
        }
        loadValues()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func buildWindow() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 490),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "Media Organizer Settings"
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        window = win

        let content = win.contentView!
        var y: CGFloat = 450

        func sectionLabel(_ text: String) {
            let field = NSTextField(labelWithString: text)
            field.font = NSFont.systemFont(ofSize: 13, weight: .bold)
            field.frame = NSRect(x: 20, y: y, width: 500, height: 18)
            content.addSubview(field)
            y -= 26
        }
        func checkBox(_ title: String, action: Selector) -> NSButton {
            let box = NSButton(checkboxWithTitle: title, target: self, action: action)
            box.frame = NSRect(x: 20, y: y, width: 500, height: 18)
            content.addSubview(box)
            y -= 24
            return box
        }
        func textField(placeholder: String) -> NSTextField {
            let field = NSTextField()
            field.placeholderString = placeholder
            field.font = NSFont.systemFont(ofSize: 12)
            field.frame = NSRect(x: 150, y: y, width: 370, height: 22)
            field.target = self
            field.action = #selector(saveAll)
            content.addSubview(field)
            y -= 30
            return field
        }
        func rowLabel(_ text: String) {
            let field = NSTextField(labelWithString: text)
            field.font = NSFont.systemFont(ofSize: 12)
            field.alignment = .right
            field.frame = NSRect(x: 20, y: y + 4, width: 120, height: 18)
            content.addSubview(field)
        }

        sectionLabel("Watched folders (auto-move)")
        watchDownloadsBox = checkBox("Downloads", action: #selector(saveAll))
        watchDocumentsBox = checkBox("Documents", action: #selector(saveAll))
        watchDesktopBox = checkBox("Desktop (screenshots only)", action: #selector(saveAll))

        rowLabel("Settle time:")
        settleSlider = NSSlider(value: 3, minValue: 3, maxValue: 30, target: self, action: #selector(settleChanged))
        settleSlider.isContinuous = false
        settleSlider.frame = NSRect(x: 150, y: y - 2, width: 260, height: 22)
        content.addSubview(settleSlider)
        settleValue = NSTextField(labelWithString: "3s")
        settleValue.frame = NSRect(x: 420, y: y, width: 60, height: 18)
        content.addSubview(settleValue)
        y -= 32

        sectionLabel("AI provider")
        rowLabel("Provider:")
        providerPopup = NSPopUpButton(frame: NSRect(x: 150, y: y, width: 370, height: 24), pullsDown: false)
        for provider in AIProvider.allCases {
            providerPopup.addItem(withTitle: provider.label)
            providerPopup.lastItem?.representedObject = provider.rawValue
        }
        providerPopup.target = self
        providerPopup.action = #selector(saveAll)
        content.addSubview(providerPopup)
        y -= 34

        rowLabel("Ollama URL:"); ollamaURLField = textField(placeholder: "http://localhost:11434")
        rowLabel("Ollama model:"); ollamaModelField = textField(placeholder: "blank = first Ollama model")
        rowLabel("Custom URL:"); customURLField = textField(placeholder: "http://localhost:3000/v1  (EasyCLIProxyAPI maari)")
        rowLabel("Custom model:"); customModelField = textField(placeholder: "Model name")
        rowLabel("API key:"); customKeyField = NSSecureTextField()
        customKeyField.placeholderString = "Illa na blank"
        customKeyField.font = NSFont.systemFont(ofSize: 12)
        customKeyField.frame = NSRect(x: 150, y: y, width: 370, height: 22)
        customKeyField.target = self
        customKeyField.action = #selector(saveAll)
        content.addSubview(customKeyField)
        y -= 30

        sendImageBox = checkBox("Send image content to AI", action: #selector(saveAll))
        let warning = NSTextField(wrappingLabelWithString: "Default OFF: AI filename mattum paakkum. ON na Custom URL la image veliya pogum.")
        warning.font = NSFont.systemFont(ofSize: 11)
        warning.textColor = NSColor.systemRed
        warning.frame = NSRect(x: 20, y: y - 4, width: 500, height: 28)
        content.addSubview(warning)
        y -= 42

        let testButton = NSButton(title: "Test Connection", target: self, action: #selector(testConnection))
        testButton.frame = NSRect(x: 20, y: y, width: 150, height: 28)
        content.addSubview(testButton)
        testResultLabel = NSTextField(wrappingLabelWithString: "")
        testResultLabel.font = NSFont.systemFont(ofSize: 11)
        testResultLabel.frame = NSRect(x: 180, y: y - 8, width: 340, height: 36)
        content.addSubview(testResultLabel)

        let footer = kuttySoftLinkField(
            frame: NSRect(x: 320, y: 12, width: 200, height: 18), alignment: .right)
        content.addSubview(footer)
    }

    private func loadValues() {
        watchDownloadsBox.state = settings.watchDownloads ? .on : .off
        watchDocumentsBox.state = settings.watchDocuments ? .on : .off
        watchDesktopBox.state = settings.watchDesktop ? .on : .off
        settleSlider.doubleValue = Double(settings.settleSeconds)
        settleValue.stringValue = "\(settings.settleSeconds)s"
        let items = providerPopup.itemArray
        for (index, item) in items.enumerated() {
            if (item.representedObject as? String) == settings.provider.rawValue {
                providerPopup.selectItem(at: index)
                break
            }
        }
        ollamaURLField.stringValue = settings.ollamaURL
        ollamaModelField.stringValue = settings.ollamaModel
        customURLField.stringValue = settings.customURL
        customModelField.stringValue = settings.customModel
        customKeyField.stringValue = settings.customAPIKey
        sendImageBox.state = settings.sendImageToAI ? .on : .off
    }

    @objc private func settleChanged() {
        settleValue.stringValue = "\(Int(settleSlider.doubleValue))s"
        saveAll()
    }

    @objc private func saveAll() {
        settings.watchDownloads = watchDownloadsBox.state == .on
        settings.watchDocuments = watchDocumentsBox.state == .on
        settings.watchDesktop = watchDesktopBox.state == .on
        settings.settleSeconds = Int(settleSlider.doubleValue)
        if let raw = providerPopup.selectedItem?.representedObject as? String,
           let provider = AIProvider(rawValue: raw) {
            settings.provider = provider
        }
        settings.ollamaURL = ollamaURLField.stringValue
        settings.ollamaModel = ollamaModelField.stringValue
        settings.customURL = customURLField.stringValue
        settings.customModel = customModelField.stringValue
        settings.customAPIKey = customKeyField.stringValue
        settings.sendImageToAI = sendImageBox.state == .on
    }

    @objc private func testConnection() {
        saveAll()
        testResultLabel.stringValue = "Testing..."
        guard let client = AIClientFactory.client(for: settings.provider) else {
            testResultLabel.stringValue = "Provider OFF. Rules mode dhaan."
            return
        }
        let settings = Settings.shared
        Task {
            do {
                let message = try await client.testConnection(settings: settings)
                await MainActor.run { self.testResultLabel.stringValue = message }
            } catch {
                await MainActor.run {
                    self.testResultLabel.stringValue = "Fail: \(error.localizedDescription)"
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if window != nil { saveAll() }
    }
}
