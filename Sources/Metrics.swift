import Foundation

struct CPUTicks {
    var user: UInt64
    var system: UInt64
    var idle: UInt64
    var nice: UInt64
}

func cpuPercent(previous: CPUTicks?, current: CPUTicks) -> Double? {
    guard let previous,
          current.user >= previous.user, current.system >= previous.system,
          current.idle >= previous.idle, current.nice >= previous.nice else { return nil }
    let busy = Double(current.user - previous.user) + Double(current.system - previous.system) + Double(current.nice - previous.nice)
    let total = busy + Double(current.idle - previous.idle)
    return total > 0 ? min(100, max(0, 100 * busy / total)) : nil
}

struct ProcessReading {
    let pid: Int32
    let parentPID: Int32
    let start: UInt64
    let cpuTime: UInt64
    let memory: UInt64
    let path: String
}

func processCPU(previous: ProcessReading?, current: ProcessReading, elapsed: Double) -> Double {
    guard let previous, elapsed > 0, previous.pid == current.pid,
          previous.start == current.start, current.cpuTime >= previous.cpuTime else { return 0 }
    return Double(current.cpuTime - previous.cpuTime) / 1_000_000_000 / elapsed * 100
}

func outerAppPath(_ path: String) -> String? {
    // Pure UTF-8 byte scan for ".app/" avoids Foundation's Unicode-normalized String.range(of:).
    let utf8 = path.utf8
    guard utf8.count >= 5 else { return nil }
    var i = utf8.startIndex
    let end = utf8.index(utf8.endIndex, offsetBy: -4)
    while i < end {
        if utf8[i] == 0x2E { // '.'
            let i1 = utf8.index(after: i)
            if utf8[i1] == 0x61 { // 'a'
                let i2 = utf8.index(after: i1)
                if utf8[i2] == 0x70 { // 'p'
                    let i3 = utf8.index(after: i2)
                    if utf8[i3] == 0x70 { // 'p'
                        let i4 = utf8.index(after: i3)
                        if utf8[i4] == 0x2F { // '/'
                            return String(path[..<i4])
                        }
                    }
                }
            }
        }
        i = utf8.index(after: i)
    }
    return nil
}

private func baseName(_ path: String, stripAppExtension: Bool) -> String {
    let trimmed = path.hasSuffix("/") ? path.dropLast() : Substring(path)
    let component = trimmed.lastIndex(of: "/").map { trimmed[trimmed.index(after: $0)...] } ?? trimmed
    if stripAppExtension && component.hasSuffix(".app") { return String(component.dropLast(4)) }
    return String(component)
}

struct History {
    var values: [Double] = []
    mutating func append(_ value: Double) {
        values.append(value)
        if values.count > 41 { values.removeFirst(values.count - 41) }
    }
}

struct AppUsage: Identifiable {
    let id: String
    let name: String
    let appPath: String?
    var cpu: Double
    var memory: UInt64
    var pids: [Int32]
}

func groupProcesses(_ readings: [ProcessReading], previous: [Int32: ProcessReading], elapsed: Double) -> [AppUsage] {
    var byPID: [Int32: ProcessReading] = Dictionary(minimumCapacity: readings.count)
    var appPaths: [Int32: String?] = Dictionary(minimumCapacity: readings.count)
    for reading in readings {
        byPID[reading.pid] = reading
        appPaths[reading.pid] = outerAppPath(reading.path)
    }
    var groups: [String: AppUsage] = Dictionary(minimumCapacity: readings.count / 2 + 1)
    for process in readings {
        var appPath = appPaths[process.pid] ?? nil
        // Helpers outside a bundle can still belong to a running app. Limit and detect cycles.
        if appPath == nil && process.parentPID > 1 {
            var parent = process.parentPID
            var visited: Set<Int32> = [process.pid]
            for _ in 0..<12 where appPath == nil && parent > 1 {
                guard visited.insert(parent).inserted, let ancestor = byPID[parent] else { break }
                appPath = appPaths[parent] ?? nil
                parent = ancestor.parentPID
            }
        }
        let id = appPath ?? "pid:\(process.pid):\(process.start)"
        let cpu = processCPU(previous: previous[process.pid], current: process, elapsed: elapsed)
        if var existing = groups[id] {
            existing.cpu += cpu
            existing.memory += process.memory
            existing.pids.append(process.pid)
            groups[id] = existing
        } else {
            let name = appPath.map { baseName($0, stripAppExtension: true) } ?? baseName(process.path, stripAppExtension: false)
            groups[id] = AppUsage(id: id, name: name, appPath: appPath, cpu: cpu, memory: process.memory, pids: [process.pid])
        }
    }
    return Array(groups.values)
}

func formatBytes(_ bytes: UInt64) -> String {
    let gb = Double(bytes) / 1_073_741_824
    return gb >= 1 ? String(format: "%.1f GB", gb) : String(format: "%.0f MB", Double(bytes) / 1_048_576)
}
