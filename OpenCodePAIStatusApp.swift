import Cocoa
import ServiceManagement

class AppDelegate: NSObject, NSApplicationDelegate {
    // Icon states: green = running, red = error, grey = stopped
    private enum AppState {
        case running
        case error
        case stopped
    }

    private var statusItem: NSStatusItem!
    private var statusMenuItem: NSMenuItem!
    private var timer: Timer?
    private var isServerRunning = false
    private var isInterceptorRunning = false

    // Error tracking (accessed on main thread only)
    private var lastError: String?          // set by failed actions (e.g. refresh script)
    private var startRequestedAt: Date?     // set when user/autostart asks the server to start
    private let startGracePeriod: TimeInterval = 15.0

    private let serverPort = 3000
    private let serverHostname = "0.0.0.0"
    private let serverLog = "/tmp/opencode-server.log"
    private let serverAuthEnvPath = NSHomeDirectory() + "/.config/opencode/server-auth.env"
    private let serverWorkingDirectory = "/Volumes/GCMC_user_data/Users/Gee/ai_lab/PAI"

    // Paperclip server (managed alongside OpenCode)
    private let paperclipPort = 3100
    private let paperclipDir = "/Volumes/GCMC_user_data/Users/Gee/ai_lab/paperclip/cli/installs/npm/2026.1005.0"
    private let paperclipEntry = "node_modules/@paperclipai/server/dist/index.js"
    private let paperclipPattern = "paperclipai/server/dist/index.js"
    private let paperclipLog = "/tmp/paperclip-server.log"
    private var isPaperclipRunning = false
    private var paperclipStatusMenuItem: NSMenuItem!

    private let interceptorDaemonPath = NSHomeDirectory() + "/Projects/interceptor/daemon/index.ts"
    private let refreshScriptPath = NSHomeDirectory() + "/bin/refresh-ollama-models"
    private let refreshAllScriptPath = NSHomeDirectory() + "/bin/refresh-all-models"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Create the status bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        applyState(.stopped, detail: "Checking...")

        setupMenu()

        // Start checking status periodically
        checkAllStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            self?.checkAllStatus()
        }

        // Auto-start on launch
        autoStart()
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        // The Paperclip server must not outlive this app.
        stopPaperclip(wait: true)
    }

    private func setupMenu() {
        let menu = NSMenu()

        // OpenCode Server Status
        statusMenuItem = NSMenuItem(title: "OpenCode Server: Checking...", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        // Interceptor Status
        let interceptorMenuItem = NSMenuItem(title: "Interceptor: Checking...", action: nil, keyEquivalent: "")
        interceptorMenuItem.isEnabled = false
        menu.addItem(interceptorMenuItem)

        // Paperclip Server Status
        paperclipStatusMenuItem = NSMenuItem(title: "Paperclip Server: Checking...", action: nil, keyEquivalent: "")
        paperclipStatusMenuItem.isEnabled = false
        menu.addItem(paperclipStatusMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Refresh Ollama Models
        let refreshModelsItem = NSMenuItem(title: "🔄 Refresh Ollama Models", action: #selector(refreshOllamaModels), keyEquivalent: "r")
        refreshModelsItem.target = self
        menu.addItem(refreshModelsItem)

        // Refresh All Models (Ollama + OpenCode Go + Zen free-only + Paperclip)
        let refreshAllItem = NSMenuItem(title: "🔄 Refresh All Models", action: #selector(refreshAllModels), keyEquivalent: "")
        refreshAllItem.target = self
        menu.addItem(refreshAllItem)

        menu.addItem(NSMenuItem.separator())

        // Start/Stop OpenCode Server
        let startStopItem = NSMenuItem(title: "Start/Stop OpenCode Server", action: #selector(toggleServer), keyEquivalent: "s")
        startStopItem.target = self
        menu.addItem(startStopItem)

        // Restart OpenCode Server
        let restartItem = NSMenuItem(title: "Restart OpenCode Server", action: #selector(restartServer), keyEquivalent: "t")
        restartItem.target = self
        menu.addItem(restartItem)

        menu.addItem(NSMenuItem.separator())

        // Paperclip controls
        let startStopPaperclipItem = NSMenuItem(title: "Start/Stop Paperclip Server", action: #selector(togglePaperclip), keyEquivalent: "p")
        startStopPaperclipItem.target = self
        menu.addItem(startStopPaperclipItem)

        let restartPaperclipItem = NSMenuItem(title: "Restart Paperclip Server", action: #selector(restartPaperclip), keyEquivalent: "")
        restartPaperclipItem.target = self
        menu.addItem(restartPaperclipItem)

        menu.addItem(NSMenuItem.separator())

        // Open Web UI
        let openItem = NSMenuItem(title: "Open OpenCode UI (0.0.0.0:3000)", action: #selector(openWebUI), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let openPaperclipItem = NSMenuItem(title: "Open Paperclip UI (localhost:3100)", action: #selector(openPaperclipUI), keyEquivalent: "")
        openPaperclipItem.target = self
        menu.addItem(openPaperclipItem)

        menu.addItem(NSMenuItem.separator())

        // Launch at Login
        let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginItem.target = self
        launchAtLoginItem.state = isLaunchAtLoginEnabled() ? .on : .off
        menu.addItem(launchAtLoginItem)

        menu.addItem(NSMenuItem.separator())

        // Quit
        let quitItem = NSMenuItem(title: "Quit OpenCode PAI", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func autoStart() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self else { return }
            if !self.isServerRunning {
                self.startServer()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self = self else { return }
            if !self.isPaperclipRunning {
                self.startPaperclip()
            }
        }
    }

    // MARK: - State handling

    /// Colours the menu bar icon and updates the status text.
    private func applyState(_ state: AppState, detail: String) {
        let symbol: String
        let color: NSColor
        let title: String

        switch state {
        case .running:
            symbol = "cpu.fill"
            color = .systemGreen
            title = "OpenCode Server: Running (port \(serverPort))"
        case .error:
            symbol = "exclamationmark.triangle.fill"
            color = .systemRed
            title = "OpenCode Server: Error – \(detail)"
        case .stopped:
            symbol = "cpu"
            color = .systemGray
            title = "OpenCode Server: Stopped"
        }

        statusMenuItem?.title = title
        if let button = statusItem.button {
            button.image = tintedImage(symbol, color: color, description: title)
            button.toolTip = title
        }
    }

    /// Returns an SF Symbol drawn in a fixed colour (not a template, so the colour is kept).
    private func tintedImage(_ name: String, color: NSColor, description: String) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: description) else {
            return nil
        }
        let config = NSImage.SymbolConfiguration(paletteColors: [color])
        let image = base.withSymbolConfiguration(config)
        image?.isTemplate = false
        return image
    }

    private func checkAllStatus() {
        let serverRunning = isPortListening(serverPort)
        let paperclipRunning = isPortListening(paperclipPort)
        let interceptorRunning = isInterceptorRunningCheck()

        isServerRunning = serverRunning
        isPaperclipRunning = paperclipRunning
        isInterceptorRunning = interceptorRunning

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            // Update Paperclip status line
            self.paperclipStatusMenuItem?.title = paperclipRunning
                ? "Paperclip Server: Running (port \(self.paperclipPort))"
                : "Paperclip Server: Stopped"

            // Server is up: clear any pending start request
            if serverRunning {
                self.startRequestedAt = nil
            }

            // Decide state. Error = failed action, or start requested but server
            // still not listening after the grace period.
            let startFailed = !serverRunning
                && (self.startRequestedAt.map { Date().timeIntervalSince($0) > self.startGracePeriod } ?? false)

            let state: AppState
            let detail: String
            if let err = self.lastError {
                state = .error
                detail = err
            } else if startFailed {
                state = .error
                detail = "server did not start"
            } else if serverRunning {
                state = .running
                detail = ""
            } else {
                state = .stopped
                detail = ""
            }

            self.applyState(state, detail: detail)

            // Update interceptor status (find the menu item)
            if let menu = self.statusItem.menu {
                for item in menu.items {
                    if item.title.hasPrefix("Interceptor:") {
                        item.title = interceptorRunning ? "Interceptor: Running" : "Interceptor: Stopped"
                        break
                    }
                }
            }
        }
    }

    private func isPortListening(_ port: Int) -> Bool {
        let task = Process()
        task.launchPath = "/usr/sbin/lsof"
        task.arguments = ["-i", ":\(port)", "-sTCP:LISTEN"]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe

        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func isInterceptorRunningCheck() -> Bool {
        let task = Process()
        task.launchPath = "/usr/bin/pgrep"
        task.arguments = ["-f", "interceptor.*daemon"]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe

        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }

    @objc private func refreshOllamaModels() {
        runRefreshScript(path: refreshScriptPath, successTitle: "✅ Ollama Models Refreshed")
    }

    @objc private func refreshAllModels() {
        runRefreshScript(path: refreshAllScriptPath, successTitle: "✅ All Model Catalogs Refreshed")
    }

    private func runRefreshScript(path: String, successTitle: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [path]
        task.environment = ProcessInfo.processInfo.environment

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        task.standardOutput = outputPipe
        task.standardError = errorPipe

        do {
            try task.run()
            task.waitUntilExit()

            let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: outputData, encoding: .utf8) ?? ""
            let error = String(data: errorData, encoding: .utf8) ?? ""
            let succeeded = task.terminationStatus == 0

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }

                if succeeded {
                    self.lastError = nil
                } else {
                    let message = error.isEmpty ? output : error
                    self.lastError = "Refresh failed: " + (message.split(separator: "\n").first.map(String.init) ?? "unknown error")
                }
                self.checkAllStatus()

                let alert = NSAlert()
                if succeeded {
                    alert.messageText = successTitle
                    alert.informativeText = output
                    alert.alertStyle = .informational
                } else {
                    alert.messageText = "❌ Refresh Failed"
                    alert.informativeText = error.isEmpty ? output : error
                    alert.alertStyle = .critical
                }
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.lastError = "Refresh script could not run"
                self?.checkAllStatus()

                let alert = NSAlert()
                alert.messageText = "❌ Failed to run refresh script"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .critical
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    @objc private func toggleServer() {
        if isServerRunning {
            stopServer()
        } else {
            startServer()
        }
    }

    private func startServer() {
        // Record the request on the main thread so the grace period applies
        startRequestedAt = Date()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            let homePath = NSHomeDirectory()
            let opencodePath = "\(homePath)/.opencode/bin/opencode"

            var env = ProcessInfo.processInfo.environment
            let additionalPaths = [
                "\(homePath)/.bun/bin",
                "\(homePath)/.local/bin",
                "/opt/homebrew/bin",
                "/usr/local/bin"
            ]
            env["PATH"] = additionalPaths.joined(separator: ":") + ":/usr/bin:/bin"
            env["HOME"] = homePath

            // Load server auth credentials from server-auth.env
            if let authContents = try? String(contentsOfFile: self.serverAuthEnvPath, encoding: .utf8) {
                for line in authContents.split(separator: "\n") {
                    let parts = line.split(separator: "=", maxSplits: 1)
                    if parts.count == 2 {
                        let key = String(parts[0]).trimmingCharacters(in: .whitespaces)
                        let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
                        if !key.isEmpty {
                            env[key] = value
                        }
                    }
                }
            }

            let task = Process()
            task.executableURL = URL(fileURLWithPath: opencodePath)
            task.arguments = ["serve", "--port", "\(self.serverPort)", "--hostname", self.serverHostname]
            task.environment = env
            task.currentDirectoryURL = URL(fileURLWithPath: self.serverWorkingDirectory)

            // Redirect output to log file
            if !FileManager.default.fileExists(atPath: self.serverLog) {
                FileManager.default.createFile(atPath: self.serverLog, contents: nil)
            }
            if let handle = FileHandle(forWritingAtPath: self.serverLog) {
                handle.seekToEndOfFile()
                task.standardOutput = handle
                task.standardError = handle
            } else {
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
            }

            var launchFailed = false
            do {
                try task.run()
            } catch {
                launchFailed = true
            }

            DispatchQueue.main.async {
                if launchFailed {
                    self.lastError = "Could not launch opencode"
                } else {
                    self.lastError = nil
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self.checkAllStatus()
            }
        }
    }

    private func stopServer() {
        // User asked for a stop: no start is pending any more
        startRequestedAt = nil

        let task = Process()
        task.launchPath = "/usr/bin/pkill"
        task.arguments = ["-f", "opencode serve.*port \(serverPort)"]

        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            // Ignore
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.checkAllStatus()
        }
    }

    @objc private func restartServer() {
        stopServer()

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.startServer()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self?.checkAllStatus()
            }
        }
    }

    // MARK: - Paperclip server control

    @objc private func togglePaperclip() {
        if isPaperclipRunning {
            stopPaperclip(wait: false)
        } else {
            startPaperclip()
        }
    }

    /// True if a Paperclip server process already exists (prevents duplicate starts).
    private func paperclipServerProcessRunning() -> Bool {
        let task = Process()
        task.launchPath = "/usr/bin/pgrep"
        task.arguments = ["-f", paperclipPattern]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func startPaperclip() {
        // Never spawn a second server: the menu action and auto-start can race.
        if paperclipServerProcessRunning() {
            DispatchQueue.main.async { self.checkAllStatus() }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            var env = ProcessInfo.processInfo.environment
            let homePath = NSHomeDirectory()
            env["HOME"] = homePath
            env["PAPERCLIP_HOME"] = "\(homePath)/.paperclip"
            env["TRUST_PROXY"] = "100.65.241.25"
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/node")
            task.arguments = [self.paperclipEntry]
            task.currentDirectoryURL = URL(fileURLWithPath: self.paperclipDir)
            task.environment = env

            if !FileManager.default.fileExists(atPath: self.paperclipLog) {
                FileManager.default.createFile(atPath: self.paperclipLog, contents: nil)
            }
            if let handle = FileHandle(forWritingAtPath: self.paperclipLog) {
                handle.seekToEndOfFile()
                task.standardOutput = handle
                task.standardError = handle
            }

            do {
                try task.run()
            } catch {
                DispatchQueue.main.async { self.lastError = "Could not launch Paperclip" }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { self.checkAllStatus() }
        }
    }

    /// Stops the Paperclip server. `wait: true` blocks until the process is gone
    /// (used from applicationWillTerminate).
    private func stopPaperclip(wait: Bool) {
        let term = Process()
        term.launchPath = "/usr/bin/pkill"
        term.arguments = ["-f", paperclipPattern]
        try? term.run()
        if wait { term.waitUntilExit() }

        // Escalate to SIGKILL after a grace period.
        let hard = Process()
        hard.launchPath = "/bin/sh"
        hard.arguments = ["-c", "sleep 2; pkill -9 -f '\(paperclipPattern)' 2>/dev/null || true"]
        try? hard.run()
        if wait { hard.waitUntilExit() }

        isPaperclipRunning = false
        if !wait {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.checkAllStatus()
            }
        }
    }

    @objc private func restartPaperclip() {
        stopPaperclip(wait: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.startPaperclip()
        }
    }

    @objc private func openPaperclipUI() {
        if let url = URL(string: "http://localhost:\(paperclipPort)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openWebUI() {
        if let url = URL(string: "http://localhost:\(serverPort)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openWebUILAN() {
        if let url = URL(string: "http://192.168.8.187:\(serverPort)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        let newState = sender.state == .off
        setLaunchAtLogin(enabled: newState)
        sender.state = newState ? .on : .off
    }

    private func isLaunchAtLoginEnabled() -> Bool {
        let launchAgentPath = NSHomeDirectory() + "/Library/LaunchAgents/com.pai.opencode-status.plist"
        return FileManager.default.fileExists(atPath: launchAgentPath)
    }

    private func setLaunchAtLogin(enabled: Bool) {
        let launchAgentPath = NSHomeDirectory() + "/Library/LaunchAgents/com.pai.opencode-status.plist"
        let appPath = Bundle.main.bundlePath

        if enabled {
            let plistContent = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key>
                <string>com.pai.opencode-status</string>
                <key>ProgramArguments</key>
                <array>
                    <string>/usr/bin/open</string>
                    <string>-a</string>
                    <string>\(appPath)</string>
                </array>
                <key>RunAtLoad</key>
                <true/>
                <key>KeepAlive</key>
                <false/>
            </dict>
            </plist>
            """

            do {
                let launchAgentsDir = NSHomeDirectory() + "/Library/LaunchAgents"
                try FileManager.default.createDirectory(atPath: launchAgentsDir, withIntermediateDirectories: true)
                try plistContent.write(toFile: launchAgentPath, atomically: true, encoding: .utf8)

                let task = Process()
                task.launchPath = "/bin/launchctl"
                task.arguments = ["load", launchAgentPath]
                try task.run()
                task.waitUntilExit()
            } catch {
                // Ignore errors
            }
        } else {
            do {
                let task = Process()
                task.launchPath = "/bin/launchctl"
                task.arguments = ["unload", launchAgentPath]
                try task.run()
                task.waitUntilExit()

                try FileManager.default.removeItem(atPath: launchAgentPath)
            } catch {
                // Ignore errors
            }
        }
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(self)
    }
}

// Main entry point
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
