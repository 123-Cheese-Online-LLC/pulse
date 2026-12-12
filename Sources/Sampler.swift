import Foundation

struct Snapshot {
    let date: Date
    let cpu: Double?
    let memoryUsed: UInt64?
    let memoryTotal: UInt64
    let compressed: UInt64
    let swapUsed: UInt64?
    let pressure: Int
    let apps: [AppUsage]
    let skipped: Int
    let processError: Bool
    let hasProcessSample: Bool
}

/// Exclusively driven from MonitorModel's serial sampler queue (or single-threaded --diagnose).
final class Sampler: @unchecked Sendable {
    private var previousTicks: CPUTicks?
    private var previousProcesses: [Int32: ProcessReading] = [:]
    private var previousProcessTime: TimeInterval?
    /// Cached executable path keyed by PID; validated against start time so reused PIDs never collide.
    private var pathCache: [Int32: (start: UInt64, path: String)] = [:]
    private let statCapacity = 8192
    private var statBuffer: UnsafeMutablePointer<PulseProcessStat>?
    private var pathBuffer: UnsafeMutablePointer<CChar>?

    deinit {
        statBuffer?.deallocate()
        pathBuffer?.deallocate()
    }

    func sample(includeProcesses: Bool = true) -> Snapshot {
        var host = PulseHost()
        pulse_host(&host)
        let now = ProcessInfo.processInfo.systemUptime
        let ticks = CPUTicks(user: host.user, system: host.system, idle: host.idle, nice: host.nice)
        let cpu = host.cpu_valid != 0 ? cpuPercent(previous: previousTicks, current: ticks) : nil
        previousTicks = host.cpu_valid != 0 ? ticks : nil

        guard includeProcesses else {
            return Snapshot(date: Date(), cpu: cpu, memoryUsed: host.memory_valid != 0 ? host.memory_used : nil,
                            memoryTotal: host.memory_total, compressed: host.compressed,
                            swapUsed: host.swap_valid != 0 ? host.swap_used : nil, pressure: Int(host.pressure),
                            apps: [], skipped: 0, processError: false, hasProcessSample: false)
        }

        let proc = sampleProcesses(at: now)
        return Snapshot(date: Date(), cpu: cpu, memoryUsed: host.memory_valid != 0 ? host.memory_used : nil,
                        memoryTotal: host.memory_total, compressed: host.compressed,
                        swapUsed: host.swap_valid != 0 ? host.swap_used : nil, pressure: Int(host.pressure),
                        apps: proc.apps, skipped: proc.skipped, processError: proc.error, hasProcessSample: true)
    }

    /// Samples only processes (without touching host CPU tick deltas), used for instant panel open.
    func sampleProcessesOnly() -> (apps: [AppUsage], skipped: Int, error: Bool) {
        sampleProcesses(at: ProcessInfo.processInfo.systemUptime)
    }

    private func sampleProcesses(at now: TimeInterval) -> (apps: [AppUsage], skipped: Int, error: Bool) {
        let stats = statBuffer ?? {
            let ptr = UnsafeMutablePointer<PulseProcessStat>.allocate(capacity: statCapacity)
            statBuffer = ptr
            return ptr
        }()
        let pathBuf = pathBuffer ?? {
            let ptr = UnsafeMutablePointer<CChar>.allocate(capacity: 4096)
            pathBuffer = ptr
            return ptr
        }()
        var skipped: Int32 = 0
        let count = pulse_process_stats(stats, Int32(statCapacity), &skipped)
        var processes: [ProcessReading] = []
        var nextPathCache: [Int32: (start: UInt64, path: String)] = [:]
        if count > 0 {
            processes.reserveCapacity(Int(count))
            nextPathCache.reserveCapacity(Int(count))
            for index in 0..<Int(count) {
                let raw = stats[index]
                let path: String
                if let cached = pathCache[raw.pid], cached.start == raw.start {
                    path = cached.path
                } else {
                    _ = pulse_process_path(raw.pid, pathBuf, 4096)
                    path = String(cString: pathBuf)
                }
                nextPathCache[raw.pid] = (raw.start, path)
                processes.append(ProcessReading(pid: raw.pid, parentPID: raw.parent_pid, start: raw.start,
                                                cpuTime: raw.cpu_time, memory: raw.memory, path: path))
            }
        }
        pathCache = nextPathCache
        // Drop stale process deltas (>12s old) so reopening the panel doesn't show a stale multi-minute average.
        let rawElapsed = previousProcessTime.map { now - $0 } ?? 0
        let freshDelta = rawElapsed > 0 && rawElapsed <= 12
        let apps = groupProcesses(processes, previous: freshDelta ? previousProcesses : [:], elapsed: freshDelta ? rawElapsed : 0)
        previousProcesses = Dictionary(minimumCapacity: processes.count)
        for p in processes { previousProcesses[p.pid] = p }
        previousProcessTime = now
        return (apps, Int(skipped), count < 0)
    }

    /// True if the last process baseline is stale (>9s old) and a quick follow-up delta sample would populate live CPU.
    var needsFreshProcessDelta: Bool {
        guard let last = previousProcessTime else { return true }
        return ProcessInfo.processInfo.systemUptime - last > 9
    }
}
