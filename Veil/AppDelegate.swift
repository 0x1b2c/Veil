import Cocoa
import VeilCore

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    // Parse CLI args eagerly at init time, before any delegate methods run.
    // application(_:openFiles:) can fire before applicationDidFinishLaunching
    // when macOS detects file arguments matching registered document types.
    private(set) lazy var parsedArgs: VeilCommandLine.ParsedArguments = VeilCommandLine.parse(
        ProcessInfo.processInfo.arguments)
    /// Arguments to forward to nvim, parsed from the CLI invocation.
    /// Veil-specific flags (e.g. --veil-renderer) are already stripped by
    /// VeilCommandLine; what remains are nvim flags (-d, -p) and file paths.
    private var initialNvimArgs: [String] {
        get { parsedArgs.nvimArgs }
        set { parsedArgs.nvimArgs = newValue }
    }
    var preferredRenderer: NvimView.Renderer { NvimView.Renderer(parsedArgs.renderer) }
    /// Whether this launch is the app or the host of a test run.
    private let launchPolicy = AppLaunchPolicy(environment: ProcessInfo.processInfo.environment)

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        if !launchPolicy.showsInDock {
            NSApp.setActivationPolicy(.accessory)
        }
        ligaturesEnabled = VeilConfig.current.ligatures

        // Writing to a closed pipe sends SIGPIPE, which terminates the process
        // by default. This happens when nvim exits but an RPC call is still
        // in flight (e.g. windowDidResignKey sends nvim_ui_set_focus after
        // :qa closes the nvim process). Ignoring the signal lets the write
        // fail with EPIPE instead, which MsgpackRpc.request catches gracefully.
        signal(SIGPIPE, SIG_IGN)

        // Enforce single instance. A second instance can be spawned by running
        // the binary directly from Terminal, `open -n`, or Spotlight. When that
        // happens, forward file arguments and environment to the existing
        // instance via a custom Apple Event (point-to-point, system-guaranteed
        // delivery). We avoid NSWorkspace for file forwarding because it
        // validates file existence and shows a Finder alert for non-existent
        // paths, but nvim handles those gracefully as [New File] buffers.
        let bundleId = Bundle.main.bundleIdentifier!
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .filter { $0 != .current && $0.activationPolicy == .regular }
        if launchPolicy.forwardsToRunningInstance, let existing = others.first {
            forwardToExistingInstance(existing)
        }

        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleVeilOpenEvent(_:withReply:)),
            forEventClass: VeilAppleEventProtocol.eventClass,
            andEventID: VeilAppleEventProtocol.openEventID
        )

        Task.detached { NvimProcess.warmUpEnvironment() }
        if launchPolicy.checksForUpdates, VeilConfig.current.update_check {
            Task.detached { await UpdateChecker.check() }
        }
        addProfilePickerMenuItem()
        addConnectRemoteMenuItem()
        addQuitWorkspaceMenuItem()
        addDebugOverlayMenuItem()
        applyConfiguredKeyEquivalents()
        if launchPolicy.comesToFront {
            NSApp.activate(ignoringOtherApps: true)
        }

        // Defer default window creation: if openFiles: is called (Finder launch),
        // a window will already exist, so we skip the default one.
        guard launchPolicy.opensDefaultWindow else { return }
        DispatchQueue.main.async {
            if let address = self.parsedArgs.remoteAddress {
                // Cold start via `veil --veil-connect`: open the remote window
                // instead of a default local one.
                self.connectOrActivateRemoteWindow(
                    address: address, workspace: self.parsedArgs.workspace)
            } else if NSDocumentController.shared.documents.isEmpty {
                self.createWindow(profile: self.profileFromEnvironment())
            }
        }
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        if !initialNvimArgs.isEmpty {
            // Cold start: macOS detected file arguments matching registered
            // document types. The same files are already in initialNvimArgs
            // (parsed by VeilCommandLine), which also preserves nvim flags like
            // -d that macOS strips. Let the deferred createWindow() handle
            // everything so flags aren't lost.
        } else {
            // App already running (Finder Open With, drag to Dock icon).
            let doc = WindowDocument()
            doc.profile = profileFromEnvironment()
            doc.preferredRenderer = preferredRenderer
            doc.nvimArgs = filenames
            NSDocumentController.shared.addDocument(doc)
            doc.makeWindowControllers()
            doc.showWindows()
        }
        NSApp.reply(toOpenOrPrint: .success)
    }

    func applicationWillTerminate(_ aNotification: Notification) {}

    // Quit strategy: delegate quit confirmation to nvim via `:confirm qa`.
    // We return .terminateLater to keep the termination pending, then
    // sequentially ask each document to quit:
    //
    // - If no buffers are modified, `confirm qa` causes nvim to exit
    //   immediately. The RPC call throws (connection lost) and we move on.
    // - If buffers are modified, nvim prompts the user inside the terminal.
    //   Save/discard → nvim exits → throws, same as above.
    //   Cancel → nvim stays running → command returns normally →
    //   we reply(false) to abort termination.
    // - After all documents have exited, we reply(true) to finish termination.
    //
    // WindowDocument.close() deliberately contains no quit logic; it only
    // handles cleanup (cancel event loop, stop channel). The quit decision
    // is fully driven by the sequential loop here.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let documents = NSDocumentController.shared.documents.compactMap { $0 as? WindowDocument }
        if documents.isEmpty { return .terminateNow }

        let localDocuments = documents.filter { !$0.isRemote }
        let remoteDocuments = documents.filter { $0.isRemote }

        // Remote documents just disconnect; no quit confirmation needed.
        if localDocuments.isEmpty {
            for doc in remoteDocuments { doc.close() }
            return .terminateNow
        }

        Task { @MainActor in
            for doc in localDocuments {
                do {
                    try await doc.channel.command("confirm qa")
                    // Command returned normally, user cancelled the quit prompt
                    NSApp.reply(toApplicationShouldTerminate: false)
                    return
                } catch {
                    // Command threw, nvim exited, continue to next document
                }
            }
            // All local documents closed; disconnect remote ones
            for doc in remoteDocuments { doc.close() }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }

    // MARK: - Window Creation

    /// Cmd+N: create a new window with the last-used profile directly (no picker).
    @IBAction func newDocument(_ sender: Any?) {
        createWindow(profile: Profile.default)
    }

    /// Cmd+Shift+N: show profile picker then create window.
    @IBAction func newDocumentWithProfilePicker(_ sender: Any?) {
        ProfilePicker.pick(in: NSApp.keyWindow) { profile in
            self.createWindow(profile: profile)
        }
    }

    /// Read NVIM_APPNAME from the process environment to select a nvim profile.
    /// This is how CLI invocations (e.g. `NVIM_APPNAME=nvim-nvchad gvim`) choose
    /// which config directory nvim uses on initial launch.
    private func profileFromEnvironment() -> Profile {
        if let appName = ProcessInfo.processInfo.environment["NVIM_APPNAME"] {
            return Profile(name: appName, displayName: appName)
        }
        return Profile.default
    }

    /// Creates and shows a new WindowDocument with the given profile.
    func createWindow(profile: Profile) {
        VeilConfig.current = VeilConfig.load()
        applyConfiguredKeyEquivalents()
        let doc = WindowDocument()
        doc.profile = profile
        doc.preferredRenderer = preferredRenderer
        if !initialNvimArgs.isEmpty {
            doc.nvimArgs = initialNvimArgs
            initialNvimArgs = []
        }
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
    }

    // MARK: - Single Instance Forwarding

    /// Compatibility path for launches that bypass the bundled CLI, such as
    /// running `Veil.app/Contents/MacOS/Veil` directly while another instance
    /// is already active. The supported CLI hot path sends the same request
    /// schema from a separate client process and waits for an explicit reply.
    private func forwardToExistingInstance(_ existing: NSRunningApplication) -> Never {
        // Best-effort only: preserve legacy GUI self-forwarding without
        // promising delivery or waiting for acknowledgement.
        // Forward NVIM_APPNAME so the existing instance opens the window
        // with the correct nvim profile (e.g. NVIM_APPNAME=nvim-nvchad gvim).
        let nvimAppName = ProcessInfo.processInfo.environment["NVIM_APPNAME"]
        if !initialNvimArgs.isEmpty || nvimAppName != nil || parsedArgs.remoteAddress != nil {
            let request = VeilOpenRequest(
                nvimArgs: initialNvimArgs,
                env: ProcessInfo.processInfo.environment,
                renderer: parsedArgs.renderer,
                nvimAppName: nvimAppName,
                remoteAddress: parsedArgs.remoteAddress,
                workspace: parsedArgs.workspace)
            if let data = try? JSONEncoder().encode(request),
                let json = String(data: data, encoding: .utf8)
            {
                let target = NSAppleEventDescriptor(processIdentifier: existing.processIdentifier)
                let event = NSAppleEventDescriptor(
                    eventClass: VeilAppleEventProtocol.eventClass,
                    eventID: VeilAppleEventProtocol.openEventID,
                    targetDescriptor: target,
                    returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID))
                event.setParam(
                    NSAppleEventDescriptor(string: json),
                    forKeyword: VeilAppleEventProtocol.jsonParamKey)
                // `.noReply` never prompts for Automation consent, so ask
                // explicitly; without it the event would be dropped silently.
                // This path runs from a terminal, where stderr is what the
                // user sees; the running Veil is still brought to the front,
                // as it was before the consent check. Other statuses (such as
                // Veil quitting in between) keep the best-effort send.
                let consent = AEDeterminePermissionToAutomateTarget(
                    target.aeDesc, VeilAppleEventProtocol.eventClass,
                    VeilAppleEventProtocol.openEventID, true)
                if Int(consent) == errAEEventNotPermitted {
                    fputs(
                        "veil: \(VeilAppleEventProtocol.failureMessage(forStatus: consent))\n",
                        stderr)
                    existing.activate()
                    exit(1)
                }
                _ = try? event.sendEvent(
                    options: .noReply,
                    timeout: VeilAppleEventProtocol.replyTimeout)
            }
        }
        existing.activate()
        // Terminate immediately; this compatibility path is best-effort.
        exit(0)
    }

    @objc private func handleVeilOpenEvent(
        _ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor
    ) {
        guard
            let json = event.paramDescriptor(
                forKeyword: VeilAppleEventProtocol.jsonParamKey)?.stringValue,
            let data = json.data(using: .utf8),
            let request = try? JSONDecoder().decode(VeilOpenRequest.self, from: data)
        else {
            setOpenEventReply(reply, ok: false, message: "Invalid Veil CLI request")
            return
        }
        let env = request.env
        if let address = request.remoteAddress {
            connectOrActivateRemoteWindow(
                address: address,
                workspace: request.workspace,
                renderer: request.renderer.map { NvimView.Renderer($0) })
            setOpenEventReply(reply, ok: true)
            return
        }
        // Only local launches carry a full user shell environment. Remote
        // display forwarding may originate from a minimal launchd environment
        // and must not overwrite the cached login shell environment.
        if let env {
            NvimProcess.updateCachedEnv(from: env)
        }
        // Use forwarded NVIM_APPNAME to select the correct nvim profile,
        // falling back to default if not specified.
        let profile =
            request.nvimAppName
            .map { Profile(name: $0, displayName: $0) } ?? Profile.default
        let doc = WindowDocument()
        doc.profile = profile
        doc.preferredRenderer =
            request.renderer
            .map { NvimView.Renderer($0) } ?? preferredRenderer
        doc.nvimArgs = request.nvimArgs
        doc.nvimEnv = env
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
        if launchPolicy.comesToFront {
            NSApp.activate(ignoringOtherApps: true)
        }
        setOpenEventReply(reply, ok: true)
    }

    private func setOpenEventReply(
        _ reply: NSAppleEventDescriptor,
        ok: Bool,
        message: String? = nil
    ) {
        guard reply.descriptorType != typeNull else { return }
        let payload = VeilOpenReply(ok: ok, message: message)
        guard let data = try? JSONEncoder().encode(payload),
            let json = String(data: data, encoding: .utf8)
        else { return }
        reply.setParam(
            NSAppleEventDescriptor(string: json),
            forKeyword: VeilAppleEventProtocol.jsonParamKey)
    }

    // MARK: - Settings

    @IBAction func openSettings(_ sender: Any?) {
        let doc = WindowDocument()
        doc.preferredRenderer = preferredRenderer
        doc.nvimArgs = [VeilConfig.userConfigPath.path]
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
    }

    // MARK: - Menu Setup

    /// Recursively search the main menu tree for an item with the given action selector.
    /// Returns the first match, or nil.
    private func findMenuItem(selector: Selector) -> NSMenuItem? {
        guard let mainMenu = NSApp.mainMenu else { return nil }
        return findMenuItem(selector: selector, in: mainMenu)
    }

    private func findMenuItem(selector: Selector, in menu: NSMenu) -> NSMenuItem? {
        for item in menu.items {
            if item.action == selector {
                return item
            }
            if let submenu = item.submenu,
                let found = findMenuItem(selector: selector, in: submenu)
            {
                return found
            }
        }
        return nil
    }

    /// Apply config-driven shortcuts to menu items.
    ///
    /// Must be called after the main menu has been loaded from the xib AND
    /// after AppDelegate's manual menu-item additions (profile picker, connect
    /// remote). Overwrites any key equivalents set in the xib with values from
    /// `VeilConfig.current.keyboardOrDefault`.
    private func applyConfiguredKeyEquivalents() {
        let keyboard = VeilConfig.current.keyboardOrDefault

        // 1. Veil-owned actions: read per-action config and apply.
        for action in KeyAction.allCases {
            guard let item = findMenuItem(selector: action.selector) else {
                NSLog("Veil: could not find menu item for \(action.rawValue)")
                continue
            }
            applyShortcut(to: item, spec: keyboard.shortcut(for: action))
        }

        // 2. Default Vim keymaps: the menu-handled subset.
        //    When bind_default_neovim_keymaps is true, set each menu item
        //    to its built-in Cocoa shortcut. When false, clear it so the
        //    key falls through performKeyEquivalent and is synthesized as
        //    <D-...> for nvim. Both directions must be handled so toggling
        //    the flag at runtime (e.g., after a config reload) correctly
        //    restores or clears the menu bindings.
        let defaultKeymapMenuBindings:
            [(selector: String, key: String, mask: NSEvent.ModifierFlags)] = [
                ("saveDocument:", "s", .command),
                ("undo:", "z", .command),
                ("redo:", "Z", [.command, .shift]),
                ("cut:", "x", .command),
                ("copy:", "c", .command),
                ("paste:", "v", .command),
                ("selectAll:", "a", .command),
            ]
        for binding in defaultKeymapMenuBindings {
            guard let item = findMenuItem(selector: NSSelectorFromString(binding.selector))
            else { continue }
            if keyboard.bind_default_neovim_keymaps {
                item.keyEquivalent = binding.key
                item.keyEquivalentModifierMask = binding.mask
            } else {
                item.keyEquivalent = ""
                item.keyEquivalentModifierMask = []
            }
        }
    }

    /// Apply a Shortcut (or nil for disabled) to a menu item.
    private func applyShortcut(to item: NSMenuItem, spec: Shortcut?) {
        if let spec, let (key, mask) = spec.toMenuKeyEquivalent() {
            item.keyEquivalent = key
            item.keyEquivalentModifierMask = mask
        } else {
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
        }
    }

    private func addDebugOverlayMenuItem() {
        guard let mainMenu = NSApp.mainMenu,
            let viewMenu = mainMenu.items.first(where: { $0.title == "View" })?.submenu
        else { return }
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(
            NSMenuItem(
                title: "Toggle Debug Overlay",
                action: #selector(NvimView.toggleDebugOverlay(_:)),
                keyEquivalent: ""))
    }

    /// Shift+Ctrl+Cmd+N: connect to a remote nvim instance.
    /// Shows a picker if veil.toml has [[remote]] entries,
    /// otherwise falls through to the manual address input alert.
    @IBAction func connectToRemote(_ sender: Any?) {
        RemotePicker.pick(in: NSApp.keyWindow) { [self] address in
            if let address {
                openRemoteConnection(to: address)
            } else {
                promptForRemoteAddress()
            }
        }
    }

    private func promptForRemoteAddress() {
        let alert = NSAlert()
        alert.messageText = "Connect to Remote Neovim"
        alert.informativeText = "Enter the address of a running nvim instance (host:port):"
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        input.placeholderString = "example.com:7777"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let address = input.stringValue.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty else { return }

        openRemoteConnection(to: address)
    }

    /// Every remote entry, scripted or manual, comes through here, so a
    /// window still showing an earlier failure for this address gives way
    /// to the new attempt instead of piling up beside it.
    private func openRemoteConnection(
        to address: String, workspace: String? = nil, renderer: NvimView.Renderer? = nil
    ) {
        remoteDocuments(for: address).filter(\.remoteConnectionFailed).forEach { $0.close() }
        VeilConfig.current = VeilConfig.load()
        applyConfiguredKeyEquivalents()
        let doc = WindowDocument()
        doc.preferredRenderer = renderer ?? preferredRenderer
        doc.isRemote = true
        doc.remoteAddress = address
        doc.workspaceName = workspace
        NSDocumentController.shared.addDocument(doc)
        doc.makeWindowControllers()
        doc.showWindows()
    }

    /// Scriptable remote entry (CLI --veil-connect). Idempotent per address: if a
    /// window is connected or still connecting to this address, activate it;
    /// otherwise open a new remote window, replacing one whose connection
    /// failed. Address matching is exact string comparison: for a given
    /// workspace display forwarding always sends the host its server was started
    /// on, as recorded in the registry (the Tailscale IPv4 address or the
    /// configured `workspace_host`), so no normalization is needed.
    func connectOrActivateRemoteWindow(
        address: String, workspace: String?, renderer: NvimView.Renderer? = nil
    ) {
        let existing = remoteDocuments(for: address).first { !$0.remoteConnectionFailed }
        if let existing {
            existing.showWindows()
        } else {
            openRemoteConnection(to: address, workspace: workspace, renderer: renderer)
        }
        if launchPolicy.comesToFront {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func remoteDocuments(for address: String) -> [WindowDocument] {
        NSDocumentController.shared.documents
            .compactMap { $0 as? WindowDocument }
            .filter { $0.isRemote && $0.remoteAddress == address }
    }

    private func addConnectRemoteMenuItem() {
        guard let mainMenu = NSApp.mainMenu,
            let fileMenu = mainMenu.items.first(where: { $0.title == "File" })?.submenu
        else { return }

        // Find the "New Window with Profile..." item and insert after it.
        let profileItemIndex =
            fileMenu.items.firstIndex(where: {
                $0.action == #selector(newDocumentWithProfilePicker(_:))
            }) ?? 1

        let remoteItem = NSMenuItem(
            title: "Connect to Remote...",
            action: #selector(connectToRemote(_:)),
            keyEquivalent: "n"
        )
        remoteItem.keyEquivalentModifierMask = [.command, .shift, .control]
        remoteItem.target = self
        fileMenu.insertItem(remoteItem, at: profileItemIndex + 1)
    }

    private func addQuitWorkspaceMenuItem() {
        guard let mainMenu = NSApp.mainMenu,
            let fileMenu = mainMenu.items.first(where: { $0.title == "File" })?.submenu
        else { return }

        // Insert after the "Close Window" item.
        let closeWindowIndex =
            fileMenu.items.firstIndex(where: {
                $0.action == NSSelectorFromString("closeWindow:")
            }) ?? fileMenu.items.count - 1

        let quitItem = NSMenuItem(
            title: "Quit Workspace",
            action: NSSelectorFromString("quitWorkspace:"),
            keyEquivalent: "w"
        )
        quitItem.keyEquivalentModifierMask = [.command, .shift, .control]
        // No target: dispatch through the responder chain to the key
        // window's NvimView, like the other per-window actions.
        fileMenu.insertItem(quitItem, at: closeWindowIndex + 1)
    }

    private func addProfilePickerMenuItem() {
        guard let mainMenu = NSApp.mainMenu,
            let fileMenu = mainMenu.items.first(where: { $0.title == "File" })?.submenu
        else { return }

        // Find "New" item (Cmd+N) and insert our item after it.
        let newItemIndex =
            fileMenu.items.firstIndex(where: {
                $0.keyEquivalent == "n" && $0.keyEquivalentModifierMask == .command
            }) ?? 0

        let pickerItem = NSMenuItem(
            title: "New Window with Profile…",
            action: #selector(newDocumentWithProfilePicker(_:)),
            keyEquivalent: "N"  // Shift+Cmd+N (uppercase N means Shift+Cmd+N in Cocoa)
        )
        pickerItem.keyEquivalentModifierMask = [.command, .shift]
        pickerItem.target = self
        fileMenu.insertItem(pickerItem, at: newItemIndex + 1)
    }
}

private extension NvimView.Renderer {
    init(_ option: VeilRendererOption) {
        switch option {
        case .metal:
            self = .metal
        case .coretext:
            self = .coretext
        }
    }
}
