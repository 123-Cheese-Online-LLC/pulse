import Foundation
import Darwin

struct ClockLap: Codable, Equatable {
    let label: String
    let elapsedSeconds: Double
    let at: Double
}

struct ClockEntry: Codable, Identifiable, Equatable {
    let id: String
    let kind: String // "stopwatch" or "timer"
    var label: String
    var state: String // "running", "paused", "stopped"
    let createdAt: Double
    var startedAt: Double?
    var accumulatedSeconds: Double
    var durationSeconds: Double?
    var laps: [ClockLap]

    var isRunning: Bool { state == "running" }
    var isTimer: Bool { kind == "timer" }

    func elapsed(at now: Double) -> Double {
        if isRunning, let startedAt {
            return accumulatedSeconds + max(0, now - startedAt)
        }
        return accumulatedSeconds
    }

    func isExpired(at now: Double) -> Bool {
        guard isTimer, let durationSeconds else { return false }
        return elapsed(at: now) >= durationSeconds
    }

    func readout(at now: Double) -> String {
        if isTimer, let durationSeconds {
            let e = elapsed(at: now)
            if e >= durationSeconds { return "+" + formatClockDuration(e - durationSeconds) }
            return formatClockDuration(durationSeconds - e)
        }
        return formatClockDuration(elapsed(at: now))
    }
}

func formatClockDuration(_ seconds: Double) -> String {
    let total = Int(max(0, seconds).rounded())
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

private struct ClockFile: Codable {
    let version: Int
    let clocks: [ClockEntry]
}

final class ClockStore {
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    private var cached: [ClockEntry] = []
    private var lastMtimeSec = 0
    private var lastMtimeNsec = 0
    private var lastSize: off_t = -1

    private var fileURL: URL { AccountUsage.directory.appendingPathComponent("clocks.json") }
    private var lockPath: String { AccountUsage.directory.appendingPathComponent("clocks.lock").path }

    /// Cheap stat()-gated read; only decodes JSON when clocks.json actually changed on disk.
    func read(force: Bool = false) -> [ClockEntry] {
        var st = stat()
        if stat(fileURL.path, &st) != 0 {
            if lastSize != -1 {
                cached = []
                lastSize = -1
                lastMtimeSec = 0
                lastMtimeNsec = 0
            }
            return cached
        }
        if !force && st.st_mtimespec.tv_sec == lastMtimeSec && st.st_mtimespec.tv_nsec == lastMtimeNsec && st.st_size == lastSize {
            return cached
        }
        lastMtimeSec = st.st_mtimespec.tv_sec
        lastMtimeNsec = st.st_mtimespec.tv_nsec
        lastSize = st.st_size
        if let data = try? Data(contentsOf: fileURL), let decoded = try? decoder.decode(ClockFile.self, from: data) {
            cached = decoded.clocks
        }
        return cached
    }

    /// Shares clocks.lock with pulse_mcp.py so UI actions and MCP tool calls never race.
    @discardableResult
    private func mutate(_ body: (inout [ClockEntry], Double) -> Void) -> [ClockEntry] {
        try? FileManager.default.createDirectory(at: AccountUsage.directory, withIntermediateDirectories: true)
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer {
            if fd >= 0 { flock(fd, LOCK_UN); close(fd) }
        }
        var clocks = read(force: true)
        body(&clocks, Date().timeIntervalSince1970)
        if let data = try? encoder.encode(ClockFile(version: 1, clocks: clocks)) {
            try? data.write(to: fileURL, options: .atomic)
        }
        cached = clocks
        var st = stat()
        if stat(fileURL.path, &st) == 0 {
            lastMtimeSec = st.st_mtimespec.tv_sec
            lastMtimeNsec = st.st_mtimespec.tv_nsec
            lastSize = st.st_size
        }
        return clocks
    }

    @discardableResult
    func start(kind: String, label: String, durationSeconds: Double? = nil) -> [ClockEntry] {
        mutate { clocks, now in
            let id = String(UUID().uuidString.prefix(8)).lowercased()
            clocks.append(ClockEntry(id: id, kind: kind, label: label, state: "running",
                                     createdAt: now, startedAt: now, accumulatedSeconds: 0,
                                     durationSeconds: durationSeconds, laps: []))
        }
    }

    @discardableResult
    func togglePause(id: String) -> [ClockEntry] {
        mutate { clocks, now in
            guard let i = clocks.firstIndex(where: { $0.id == id }) else { return }
            if clocks[i].isRunning {
                clocks[i].accumulatedSeconds = clocks[i].elapsed(at: now)
                clocks[i].startedAt = nil
                clocks[i].state = "paused"
            } else {
                clocks[i].startedAt = now
                clocks[i].state = "running"
            }
        }
    }

    @discardableResult
    func lap(id: String) -> [ClockEntry] {
        mutate { clocks, now in
            guard let i = clocks.firstIndex(where: { $0.id == id }) else { return }
            let elapsed = (clocks[i].elapsed(at: now) * 100).rounded() / 100
            clocks[i].laps.append(ClockLap(label: "Lap \(clocks[i].laps.count + 1)", elapsedSeconds: elapsed, at: now))
        }
    }

    @discardableResult
    func delete(id: String) -> [ClockEntry] {
        mutate { clocks, _ in clocks.removeAll { $0.id == id } }
    }

    @discardableResult
    func clearAll() -> [ClockEntry] {
        mutate { clocks, _ in clocks.removeAll() }
    }
}
