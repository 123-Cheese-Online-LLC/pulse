import Foundation
import AppKit
import Security

struct UsageWindow: Codable {
    let label: String
    let usedPercent: Double
    let resetsAt: Double
    var estimated: Bool? = nil // From local token counts and a learned tokens-per-percent, not an exact reading.
}
struct UsageRecord: Codable {
    let updatedAt: Double
    let windows: [UsageWindow]
    var note: String? = nil // Why there is no exact reading, e.g. no Claude Code login.
    var local: LocalTokens? = nil // Fallback when no % is available.
    var spend: Spend? = nil // API providers report dollars instead of a %.
}
struct Spend: Codable {
    let usd: Double
    let label: String
}
/// Every provider the bridge can read, in display order. Claude and Codex always show.
let providerOrder = ["claude", "codex", "gemini", "copilot", "cursor", "antigravity", "neon", "openai-api", "anthropic-api"]
let providerNames = ["claude": "Claude", "codex": "Codex", "gemini": "Gemini", "copilot": "Copilot", "cursor": "Cursor", "antigravity": "Antigravity", "neon": "Neon",
                     "openai-api": "OpenAI API", "anthropic-api": "Anthropic API"]
struct LocalTokens: Codable {
    let fiveHourTokens: Int
    let weekTokens: Int
    var windowTokens: Int? = nil    // tokens in Claude's open 5-hour window
    var windowResetsAt: Double? = nil
    var text: String {
        guard let windowTokens, let windowResetsAt else { return "\(compactTokens(weekTokens)) tokens this week" }
        let reset = Date(timeIntervalSince1970: windowResetsAt).formatted(date: .omitted, time: .shortened)
        return "\(compactTokens(windowTokens)) tokens this window · resets \(reset)"
    }
}
func compactTokens(_ n: Int) -> String {
    n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000) : n >= 1_000 ? "\(n / 1_000)K" : "\(n)"
}
struct ProviderUsage: Identifiable {
    let id: String
    let record: UsageRecord?
    var name: String { providerNames[id] ?? id }
    /// Readings older than 15 minutes are never shown as current.
    private var fresh: UsageRecord? {
        let now = Date().timeIntervalSince1970
        guard let record, now - record.updatedAt < 900, record.updatedAt <= now + 60 else { return nil }
        return record
    }
    var activeWindows: [UsageWindow] {
        let now = Date().timeIntervalSince1970
        return (fresh?.windows ?? []).filter { $0.usedPercent.isFinite && (0...100).contains($0.usedPercent) && $0.resetsAt > now }
    }
    var localTokens: LocalTokens? { fresh?.local }
    var spend: Spend? { fresh?.spend }
    /// Short tile value: %, then $, then tokens.
    var valueText: String {
        if let limiting { return "\(limiting.estimated == true ? "~" : "")\(Int(limiting.usedPercent))%" }
        if let spend { return String(format: "$%.2f", spend.usd) }
        if let localTokens { return compactTokens(localTokens.windowTokens ?? localTokens.weekTokens) }
        return "—"
    }
    /// Which limit the tile's % refers to, e.g. "5h" or "week".
    var valueCaption: String? {
        guard let label = limiting?.label else { return spend != nil ? "month" : localTokens == nil ? nil : localTokens?.windowTokens != nil ? "tok" : "tok/wk" }
        return ["5 hour": "5h", "Weekly": "week", "Weekly Opus": "Opus wk", "Weekly Sonnet": "Sonnet wk"][label] ?? label.lowercased()
    }
    /// One-line reading when there's no % to show.
    var detailText: String? {
        if let spend { return String(format: "$%.2f · %@", spend.usd, spend.label.lowercased()) }
        if let localTokens { return localTokens.text }
        return record?.note
    }
    var limiting: UsageWindow? { activeWindows.max { $0.usedPercent < $1.usedPercent } }
    var recommendation: String {
        guard let used = limiting?.usedPercent else { return "unknown" }
        return used >= 95 ? "pause" : used >= 80 ? "conserve" : "continue"
    }
    var summary: String {
        guard let window = limiting else {
            return "\(name): " + (detailText ?? "no current reading")
        }
        let reset = Date(timeIntervalSince1970: window.resetsAt).formatted(date: .abbreviated, time: .shortened)
        return "\(name): \(window.estimated == true ? "~" : "")\(Int(window.usedPercent))% used\(window.estimated == true ? " (est.)" : "") · \(window.label) · resets \(reset) · \(recommendation)"
    }
}

final class AccountUsage {
    static var directory: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Pulse") }
    private var process: Process?
    private var lastRefresh = Date.distantPast
    private var fastUntil = Date.distantPast // After Connect, poll every 30s for 5 min to pick up the new login.
    var writeError: String?

    private struct CachedFile {
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: off_t
        let record: UsageRecord?
    }
    private var fileCache: [String: CachedFile] = [:]
    private var cachedUsage: [ProviderUsage] = []
    private var lastReadCheck = Date.distantPast
    private var forceReload = true
    private let decoder = JSONDecoder()

    private let publishQueue = DispatchQueue(label: "app.pulse.publish", qos: .utility)
    private var didEnsureDirectory = false
    private var lastPublishTime = Date.distantPast
    private var lastPublishedSignature = ""

    func read(force: Bool = false) -> [ProviderUsage] {
        let now = Date()
        if !force && !forceReload && !cachedUsage.isEmpty && now.timeIntervalSince(lastReadCheck) < 15 {
            return cachedUsage
        }
        forceReload = false
        lastReadCheck = now
        let dirPath = Self.directory.path
        var changed = cachedUsage.isEmpty
        var nextCache = fileCache
        for name in providerOrder {
            let path = "\(dirPath)/\(name)-usage.json"
            var st = stat()
            if stat(path, &st) == 0 {
                let sec = st.st_mtimespec.tv_sec
                let nsec = st.st_mtimespec.tv_nsec
                let size = st.st_size
                if let existing = fileCache[name], existing.mtimeSec == sec, existing.mtimeNsec == nsec, existing.size == size {
                    continue
                }
                let record = (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap { try? decoder.decode(UsageRecord.self, from: $0) }
                nextCache[name] = CachedFile(mtimeSec: sec, mtimeNsec: nsec, size: size, record: record)
                changed = true
            } else if fileCache[name] != nil {
                nextCache.removeValue(forKey: name)
                changed = true
            }
        }
        if changed {
            fileCache = nextCache
            cachedUsage = providerOrder.compactMap { name in
                let record = fileCache[name]?.record
                // Providers that aren't set up have no file and no tile.
                return record != nil || name == "claude" || name == "codex" ? ProviderUsage(id: name, record: record) : nil
            }
        }
        return cachedUsage
    }
    func refreshIfNeeded() {
        guard Date().timeIntervalSince(lastRefresh) >= (Date() < fastUntil ? 30 : 300), process?.isRunning != true,
              let script = Bundle.main.url(forResource: "usage_bridge", withExtension: "py") else { return }
        lastRefresh = Date()
        let task = Process(), input = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = [script.path, "refresh"] // Every provider
        task.standardInput = input
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.forceReload = true }
        }
        do { try task.run(); process = task } catch { process = nil; return }
        // Cursor's key goes over stdin for this one run (never argv, env or disk), and only after Connect.
        // The Keychain read can wait on a macOS prompt, so it happens off the main thread.
        let connected = UserDefaults.standard.bool(forKey: "cursorConnected")
        DispatchQueue.global(qos: .utility).async {
            let key = connected ? Self.cachedCursorKey() : nil
            let body = (try? JSONSerialization.data(withJSONObject: key.map { ["cursorKey": $0] } ?? [:])) ?? Data()
            input.fileHandleForWriting.write(body)
            try? input.fileHandleForWriting.close()
        }
    }
    /// Asked for at most once per launch: macOS may prompt each time Pulse reads another app's Keychain item,
    /// so the key is kept in memory. If you cancel the prompt, Cursor is disconnected rather than asked again.
    private static var cursorKeyCache: String?
    private static var cursorKeyAsked = false
    private static let cursorKeyLock = NSLock()
    static func cachedCursorKey() -> String? {
        cursorKeyLock.lock(); defer { cursorKeyLock.unlock() }
        if !cursorKeyAsked {
            cursorKeyAsked = true
            cursorKeyCache = cursorKey()
            if cursorKeyCache == nil { UserDefaults.standard.set(false, forKey: "cursorConnected") }
        }
        return cursorKeyCache
    }
    /// Cursor's "Cursor Safe Storage" Keychain password.
    static func cursorKey() -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Cursor Safe Storage",
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    /// Turns on Cursor reading and refreshes right away, so the Keychain prompt appears while you're looking.
    func connectCursor() {
        UserDefaults.standard.set(true, forKey: "cursorConnected")
        Self.cursorKeyLock.lock(); Self.cursorKeyAsked = false; Self.cursorKeyLock.unlock() // Connect asks again
        fastUntil = Date().addingTimeInterval(120); lastRefresh = .distantPast
        refreshIfNeeded()
    }
    /// Opens Terminal to sign Claude Code in; Pulse reads exact limits once that login exists.
    func connectClaude() {
        let script = Self.directory.appendingPathComponent("connect-claude.command")
        let bridge = Bundle.main.url(forResource: "usage_bridge", withExtension: "py")?.path ?? ""
        // Several copies of `claude` can be installed and old ones may crash; use the newest that runs.
        let body = """
        #!/bin/zsh -l
        best=""; bestv=""
        for c in $(whence -ap claude) ~/.nvm/versions/node/*/bin/claude(N) ~/.local/bin/claude(N) /opt/homebrew/bin/claude(N); do
          v=$("$c" --version 2>/dev/null | awk '{print $1}') || continue
          [[ -n "$v" && "$(printf '%s\\n%s\\n' "$bestv" "$v" | sort -V | tail -1)" == "$v" ]] && { best=$c; bestv=$v; }
        done
        [[ -n "$best" ]] || { echo "Claude Code isn't installed. Get it at https://claude.com/claude-code"; exit 1; }
        # Versions before 2.0 have no `auth login` and would open a chat instead of signing in.
        if (( ${bestv%%.*} < 2 )); then
          echo "Claude Code $bestv is too old to sign in from here. Update it, then click Connect again:"
          echo "  npm install -g @anthropic-ai/claude-code"
          exit 1
        fi
        echo "using Claude Code $bestv"
        if "$best" auth login; then
          # Refresh right away so the exact limits appear within seconds, not at the next 5-minute check.
          /usr/bin/python3 "\(bridge)" claude-api >/dev/null 2>&1
          echo "\nDone. Pulse now shows your exact Claude limits. You can close this window."
        fi
        """
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        guard (try? body.write(to: script, atomically: true, encoding: .utf8)) != nil,
              (try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)) != nil else { return }
        NSWorkspace.shared.open(script) // .command files open in Terminal without extra permissions.
        fastUntil = Date().addingTimeInterval(300)
        lastRefresh = .distantPast
    }
    /// Opens Terminal with Claude Code's token totals priced at API rates (for plan vs API decisions).
    func showTokenCost() {
        guard let bridge = Bundle.main.url(forResource: "usage_bridge", withExtension: "py")?.path else { return }
        let script = Self.directory.appendingPathComponent("token-usage.command")
        let body = "#!/bin/zsh\nclear\n/usr/bin/python3 '\(bridge.replacingOccurrences(of: "'", with: "'\\''"))' tokens\n"
        guard (try? body.write(to: script, atomically: true, encoding: .utf8)) != nil,
              (try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)) != nil else { return }
        NSWorkspace.shared.open(script)
    }
    /// Whether an admin key is saved for this provider (checks Keychain attributes only; never reads the secret).
    func hasKey(_ provider: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Pulse: \(provider)-admin-key",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }
    /// Saves (or, when empty, removes) an admin API key in the Keychain for the bridge to read.
    /// The key goes to `security` on stdin, never on a command line, and is limited to key characters.
    func saveKey(_ provider: String, key: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines), service = "Pulse: \(provider)-admin-key"
        guard key.isEmpty || key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return false }
        let task = Process(), input = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["-i"]
        task.standardInput = input
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return false }
        let command = key.isEmpty ? "delete-generic-password -s \"\(service)\"\n"
            : "add-generic-password -U -a pulse -s \"\(service)\" -w \"\(key)\"\n"
        input.fileHandleForWriting.write(command.data(using: .utf8)!)
        input.fileHandleForWriting.closeFile()
        task.waitUntilExit()
        fastUntil = Date().addingTimeInterval(120); lastRefresh = .distantPast; forceReload = true
        return true
    }
    func publish(_ snapshot: Snapshot, providers: [ProviderUsage], pressure: Int, cpuHistory: [Double]) {
        let sustainedCPU = cpuHistory.count >= 10 && cpuHistory.suffix(10).allSatisfy { $0 >= 90 }
        let machine = pressure == 4 ? "pause" : pressure == 2 || sustainedCPU ? "conserve" : snapshot.cpu == nil ? "unknown" : "continue"
        // Write at least every 9s (inside staleAfterSeconds: 15), or right away if advice/pressure changes.
        let signature = "\(machine)|\(pressure)|" + providers.map { "\($0.id):\($0.recommendation):\($0.record?.updatedAt ?? 0)" }.joined(separator: ",")
        let now = snapshot.date
        guard signature != lastPublishedSignature || now.timeIntervalSince(lastPublishTime) >= 9 else { return }
        lastPublishedSignature = signature
        lastPublishTime = now
        let accounts = Dictionary(uniqueKeysWithValues: providers.map { provider in
            (provider.id, ["recommendation": provider.recommendation,
                           "usedPercent": provider.limiting?.usedPercent as Any? ?? NSNull(),
                           "resetsAt": provider.limiting?.resetsAt as Any? ?? NSNull(),
                           "updatedAt": provider.record?.updatedAt as Any? ?? NSNull()] as [String: Any])
        })
        let data: [String: Any] = ["updatedAt": now.timeIntervalSince1970, "staleAfterSeconds": 15,
                                  "advisoryOnly": true, "machine": machine,
                                  "memoryPressure": pressure, "cpuPercent": snapshot.cpu as Any? ?? NSNull(), "accounts": accounts]
        let dir = Self.directory
        let needsDir = !didEnsureDirectory
        publishQueue.async { [weak self] in
            do {
                if needsDir {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    DispatchQueue.main.async { self?.didEnsureDirectory = true }
                }
                let encoded = try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys])
                try encoded.write(to: dir.appendingPathComponent("agent-status.json"), options: .atomic)
                DispatchQueue.main.async { self?.writeError = nil }
            } catch {
                DispatchQueue.main.async { self?.writeError = "Agent status could not be saved." }
            }
        }
    }
}

func usageDial(_ used: Double?, color: NSColor) -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        let ring = NSBezierPath(ovalIn: NSRect(x: 2, y: 2, width: 14, height: 14))
        ring.lineWidth = 2.3
        NSColor.secondaryLabelColor.withAlphaComponent(0.3).setStroke(); ring.stroke()
        if let used {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: NSPoint(x: 9, y: 9), radius: 7, startAngle: 90, endAngle: 90 - CGFloat(used * 3.6), clockwise: true)
            arc.lineWidth = 2.3; arc.lineCapStyle = .round
            (used >= 80 ? NSColor.systemOrange : color).setStroke(); arc.stroke()
        } else {
            NSColor.secondaryLabelColor.setFill()
            NSBezierPath(rect: NSRect(x: 6, y: 8, width: 6, height: 2)).fill()
        }
        return true
    }
    image.isTemplate = false
    return image
}

/// API spend tiles reuse the company logo of the matching assistant.
private let providerLogoID = ["openai-api": "codex", "anthropic-api": "claude"]
private let providerLogos: [String: NSImage] = Dictionary(uniqueKeysWithValues: ["codex", "claude"].compactMap { id in
    Bundle.main.url(forResource: id, withExtension: "png").flatMap { NSImage(contentsOf: $0) }.map { (id, $0) }
})
/// Tools with their own Mac app borrow its icon from the installed copy, so no logo has to be bundled.
private let providerAppIDs = ["cursor": "com.todesktop.230313mzl4w4u92", "antigravity": "com.google.antigravity"]
private let appLogos: [String: NSImage] = providerAppIDs.compactMapValues { bundleID in
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
}

private struct DialCacheKey: Hashable {
    let id: String
    let usedHalfPercent: Int?
    let appearance: String
}
private var dialImageCache: [DialCacheKey: NSImage] = [:]

func providerDial(_ id: String, used: Double?) -> NSImage {
    let bucket = used.map { Int((min(100, max(0, $0)) * 2).rounded()) }
    let appearance = NSApp?.effectiveAppearance.name.rawValue ?? ""
    let key = DialCacheKey(id: id, usedHalfPercent: bucket, appearance: appearance)
    if let cached = dialImageCache[key] { return cached }
    if dialImageCache.count > 64 { dialImageCache.removeAll(keepingCapacity: true) }
    let image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { _ in
        let ring = NSBezierPath(ovalIn: NSRect(x: 2, y: 2, width: 20, height: 20))
        ring.lineWidth = 1.8
        if used == nil { ring.setLineDash([2, 2.4], count: 2, phase: 0) } // No reading: dashed, so it never looks like 0%.
        NSColor.secondaryLabelColor.withAlphaComponent(0.3).setStroke(); ring.stroke()
        if let used {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: NSPoint(x: 12, y: 12), radius: 10, startAngle: 90, endAngle: 90 - CGFloat(used * 3.6), clockwise: true)
            arc.lineWidth = 1.8; arc.lineCapStyle = .round
            (used >= 80 ? NSColor.systemOrange : .labelColor).setStroke(); arc.stroke()
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(ovalIn: NSRect(x: 5, y: 5, width: 14, height: 14)).addClip()
        // Fill the circular crop so the original square app tile cannot show.
        if let logo = providerLogos[providerLogoID[id] ?? id] {
            logo.draw(in: NSRect(x: 3, y: 3, width: 18, height: 18))
        } else if let logo = appLogos[id] {
            logo.draw(in: NSRect(x: 1, y: 1, width: 22, height: 22)) // App icons have a ~10% margin; scale past it.
        } else {
            // Tools without a bundled logo get a monochrome initial.
            let letter = (providerNames[id] ?? id).prefix(1) as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: NSColor.labelColor]
            let size = letter.size(withAttributes: attributes)
            letter.draw(at: NSPoint(x: 12 - size.width / 2, y: 12 - size.height / 2), withAttributes: attributes)
        }
        NSGraphicsContext.restoreGraphicsState()
        return true
    }
    image.isTemplate = false
    dialImageCache[key] = image
    return image
}
