// Mac CI: a menu bar item for everything CI does on this Mac.
// Built and installed by menubar/install.sh (macOS 13+).
//
// The panel shows how loaded the Mac is (CPU, memory, the runner budget),
// the runner pools of every configured repository with their busy and waiting
// jobs (and a pause switch), every running Docker container with its CPU and
// memory, and the recent pushes of all repositories in the config, including
// "watch" repositories whose CI runs elsewhere.
//
// Data: the agent's status.json and config.json (in its state folder), the
// Docker CLI, the `gh` CLI you are signed in to, and the kernel's CPU tick,
// memory, memory pressure and swap counters. Local data refreshes every 5
// seconds, GitHub every 30.
//
// The numbers aim to match what the Mac is really doing:
// - CPU is the share of CPU time that was not idle since the last refresh
//   (tick deltas). The load average is shown only as a note: on macOS it also
//   counts threads waiting on disk and memory, so it can read 20 on a 10-core
//   Mac whose CPU is mostly idle.
// - Memory in use is counted the way Activity Monitor does (app memory, wired,
//   compressed), and the bar's colour is the kernel's own memory pressure
//   level and active swapping, not a share of RAM: a full RAM of cached files
//   is fine, a half-full one that swaps is not.
// - A runner container counts as running a job only while its Runner.Worker
//   process exists; otherwise it is waiting for one.
//
// No @State: with only the Command Line Tools, swiftc has no SwiftUI macro
// plugin, and @State is a macro in recent SDKs.
import AppKit
import Darwin
import SwiftUI

let home = FileManager.default.homeDirectoryForCurrentUser
let env = ProcessInfo.processInfo.environment
let stateDir = URL(fileURLWithPath: env["MAC_CI_HOME"]
    ?? home.appendingPathComponent("Library/Application Support/mac-ci").path)
let logDir = URL(fileURLWithPath: env["MAC_CI_LOGS"]
    ?? home.appendingPathComponent("Library/Logs/mac-ci").path)
let agentLabel = env["MAC_CI_LABEL"] ?? "io.github.mac-ci.agent"
let toolPath = "\(home.path)/.orbstack/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

/// Terminal conclusions that mean CI did not pass.
let failedConclusions: Set<String> = ["failure", "timed_out", "startup_failure", "action_required"]

// MARK: - Shell

/// Runs a command with a PATH that finds Homebrew and OrbStack tools.
func run(_ args: [String]) -> (Int32, String, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = args
    var environment = env
    environment["PATH"] = toolPath
    process.environment = environment
    let out = Pipe()
    let err = FileManager.default.temporaryDirectory
        .appendingPathComponent("mac-ci-\(UUID().uuidString).err")
    FileManager.default.createFile(atPath: err.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: err) }
    guard let errHandle = try? FileHandle(forWritingTo: err) else { return (-1, "", "cannot create a temp file") }
    process.standardOutput = out
    process.standardError = errHandle
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return (-1, "", error.localizedDescription) }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try? errHandle.close()
    let errText = (try? String(contentsOf: err, encoding: .utf8)) ?? ""
    return (process.terminationStatus, String(decoding: data, as: UTF8.self), errText)
}

func readJSON(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

// MARK: - Config

struct Config: Sendable {
    var dockerContext = "orbstack"
    /// Repositories with runners on this Mac, then watched ones.
    var repos: [String] = []
    var watch: [String] = []
    var aliases: [String: String] = [:]

    static func load() -> Config {
        var c = Config()
        guard let json = readJSON(stateDir.appendingPathComponent("config.json")) else { return c }
        c.dockerContext = json["dockerContext"] as? String ?? "orbstack"
        c.repos = (json["repos"] as? [[String: Any]] ?? []).compactMap { $0["repo"] as? String }
        let menu = json["menu"] as? [String: Any] ?? [:]
        c.watch = (menu["watch"] as? [String] ?? []).filter { !c.repos.contains($0) }
        c.aliases = menu["workflowAliases"] as? [String: String] ?? [:]
        return c
    }

    var allRepos: [String] { repos + watch }
}

// MARK: - Local data

struct Pool: Identifiable, Sendable {
    let id: String
    let repo: String
    let name: String
    let active: Int
    let max: Int
    let demand: Int
    let blocked: Int
    let paused: Bool
    let ready: Bool
    let cpu: Double
    let memGB: Double
}

/// What the CPU did since the previous refresh.
struct CPUUse: Sendable {
    /// Shares of all CPU time, 0...1.
    var user = 0.0, system = 0.0
    var busy: Double { user + system }
}

/// Memory as Activity Monitor and the kernel see it.
struct MemoryUse: Sendable {
    var totalGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    /// App memory (anonymous pages, not purgeable), wired, and RAM held by the compressor.
    var appGB = 0.0, wiredGB = 0.0, compressedGB = 0.0
    /// The data the compressor holds, before compression.
    var compressedDataGB = 0.0
    /// File cache and purgeable memory: the system takes it back when apps need it.
    var cachedGB = 0.0
    var swapUsedGB = 0.0
    /// MB per second swapped out and in since the previous refresh.
    var swapOutMBs = 0.0, swapInMBs = 0.0
    /// kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical (0: unknown).
    var pressure = 0
    var usedGB: Double { appGB + wiredGB + compressedGB }
    var swapping: Bool { swapOutMBs + swapInMBs >= 1 }
}

struct Container: Identifiable, Sendable {
    let id: String
    let name: String
    /// owner/repo for runners started by mac-ci, "" for anything else.
    let repo: String
    /// mac-ci pool key for runners, "" for anything else.
    let pool: String
    let cpuPercent: Double
    let memory: String
    let image: String
    let runningFor: String
    /// Runners only: whether a job runs in it (its Runner.Worker process exists).
    let job: Bool
}

struct Local: Sendable {
    var loaded = false
    var agentLoaded = false
    var docker = false
    var statusAge: Int?
    var budgetCPU = 0.0, usedCPU = 0.0, budgetGB = 0.0, usedGB = 0.0
    var pools: [Pool] = []
    var containers: [Container] = []
    var cores = ProcessInfo.processInfo.activeProcessorCount
    var load1 = 0.0
    var cpu: CPUUse?
    var memory = MemoryUse()

    static func take(_ config: Config) -> Local {
        var s = Local()
        s.loaded = true
        s.agentLoaded = run(["launchctl", "print", "gui/\(getuid())/\(agentLabel)"]).0 == 0
        var loads = [0.0, 0.0, 0.0]
        if getloadavg(&loads, 3) > 0 { s.load1 = loads[0] }
        (s.cpu, s.memory) = hostSampler.sample()

        if let st = readJSON(stateDir.appendingPathComponent("status.json")) {
            if let time = st["time"] as? Double { s.statusAge = Int(Date().timeIntervalSince1970 - time) }
            let budget = st["budget"] as? [String: Any] ?? [:]
            let used = st["used"] as? [String: Any] ?? [:]
            s.budgetCPU = (budget["cpu"] as? Double ?? 0) / 1000
            s.budgetGB = (budget["mem"] as? Double ?? 0) / 1024
            s.usedCPU = (used["cpu"] as? Double ?? 0) / 1000
            s.usedGB = (used["mem"] as? Double ?? 0) / 1024
            s.pools = (st["pools"] as? [[String: Any]] ?? []).map { p in
                let start = p["start"] as? Int ?? 0
                return Pool(id: p["key"] as? String ?? UUID().uuidString,
                            repo: p["repo"] as? String ?? "", name: p["pool"] as? String ?? "",
                            active: (p["active"] as? Int ?? 0) + start, max: p["max"] as? Int ?? 0,
                            demand: p["demand"] as? Int ?? 0, blocked: p["blocked"] as? Int ?? 0,
                            paused: p["paused"] as? Bool ?? false, ready: p["ready"] as? Bool ?? false,
                            cpu: (p["cpu"] as? Double ?? 0) / 1000, memGB: (p["mem"] as? Double ?? 0) / 1024)
            }
        }

        let docker = ["docker", "--context", config.dockerContext]
        s.docker = run(docker + ["info", "--format", "{{.ServerVersion}}"]).0 == 0
        if s.docker {
            let ps = run(docker + ["ps", "--format",
                                   "{{.ID}}\t{{.Names}}\t{{.Label \"mac-ci.repo\"}}\t{{.Image}}\t{{.RunningFor}}"
                                   + "\t{{.Label \"mac-ci.pool\"}}"]).1
            let stats = run(docker + ["stats", "--no-stream", "--format", "{{.ID}}\t{{.CPUPerc}}\t{{.MemUsage}}"]).1
            var usage: [String: (Double, String)] = [:]
            for line in stats.split(separator: "\n") {
                let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard f.count == 3 else { continue }
                let cpu = Double(f[1].replacingOccurrences(of: "%", with: "")) ?? 0
                let mem = f[2].components(separatedBy: " / ").first ?? f[2]
                usage[String(f[0].prefix(12))] = (cpu, mem)
            }
            s.containers = ps.split(separator: "\n").compactMap { line in
                let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard f.count == 6 else { return nil }
                let u = usage[String(f[0].prefix(12))] ?? (0, "")
                // The runner starts Runner.Worker for a job and ends it after; the Listener alone waits.
                let job = !f[2].isEmpty && run(docker + ["top", f[0], "-o", "comm"]).1.contains("Runner.Worker")
                return Container(id: f[0], name: f[1], repo: f[2], pool: f[5], cpuPercent: u.0, memory: u.1,
                                 image: f[3], runningFor: f[4], job: job)
            }
            .sorted { $0.cpuPercent > $1.cpuPercent }
        }
        return s
    }
}

/// Samples the kernel's CPU ticks, VM counters, memory pressure and swap.
/// CPU use and swap rates are deltas, so it keeps the previous sample; on the
/// first call it samples twice, half a second apart.
final class HostSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (ticks: [UInt32], swapins: UInt64, swapouts: UInt64, time: Date)?

    func sample() -> (CPUUse?, MemoryUse) {
        lock.lock()
        defer { lock.unlock() }
        if last == nil {
            last = raw()
            usleep(500_000)
        }
        guard let prev = last, let now = raw() else { return (nil, MemoryUse()) }
        last = now

        var cpu: CPUUse?
        // user, system, idle, nice; natural_t counters that wrap, hence &-.
        let d = (0..<4).map { Double(now.ticks[$0] &- prev.ticks[$0]) }
        let total = d.reduce(0, +)
        if total > 0 { cpu = CPUUse(user: (d[0] + d[3]) / total, system: d[1] / total) }

        var m = MemoryUse()
        let page = Double(sysconf(_SC_PAGESIZE))
        let gb = page / 1_073_741_824
        if let vm = vmStatistics() {
            m.appGB = Double(vm.internal_page_count > vm.purgeable_count
                             ? vm.internal_page_count - vm.purgeable_count : 0) * gb
            m.wiredGB = Double(vm.wire_count) * gb
            m.compressedGB = Double(vm.compressor_page_count) * gb
            m.compressedDataGB = Double(vm.total_uncompressed_pages_in_compressor) * gb
            m.cachedGB = Double(vm.external_page_count + vm.purgeable_count) * gb
        }
        let seconds = max(now.time.timeIntervalSince(prev.time), 0.1)
        m.swapOutMBs = Double(now.swapouts &- prev.swapouts) * page / 1_048_576 / seconds
        m.swapInMBs = Double(now.swapins &- prev.swapins) * page / 1_048_576 / seconds
        m.pressure = Int(sysctlInt32("kern.memorystatus_vm_pressure_level") ?? 0)
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            m.swapUsedGB = Double(swap.xsu_used) / 1_073_741_824
        }
        return (cpu, m)
    }

    private func raw() -> (ticks: [UInt32], swapins: UInt64, swapouts: UInt64, time: Date)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, let vm = vmStatistics() else { return nil }
        let t = info.cpu_ticks
        return ([t.0, t.1, t.2, t.3], vm.swapins, vm.swapouts, Date())
    }
}

let hostSampler = HostSampler()

func vmStatistics() -> vm_statistics64? {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    return result == KERN_SUCCESS ? stats : nil
}

func sysctlInt32(_ name: String) -> Int32? {
    var value: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
}

// MARK: - GitHub data

struct Run: Identifiable, Sendable {
    let id: String
    let repo: String
    let status: String
    let conclusion: String
    let minutesAgo: Int
    let workflow: String
    let branch: String
    let title: String
    let url: String
    let sha: String
    let seconds: Int
    let pr: String
    let alias: String

    var health: Health {
        if status != "completed" { return .running }
        if conclusion == "success" { return .passing }
        if failedConclusions.contains(conclusion) { return .failed }
        return .neutral
    }
}

enum Health {
    case passing, running, failed, neutral

    var color: Color {
        switch self {
        case .passing: return .green
        case .running: return .blue
        case .failed: return .red
        case .neutral: return .secondary
        }
    }

    var symbol: String {
        switch self {
        case .passing: return "checkmark.circle.fill"
        case .running: return "arrow.triangle.2.circlepath.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .neutral: return "minus.circle.fill"
        }
    }
}

/// All workflow runs of one commit in one repository.
struct Push: Identifiable {
    let id: String
    let repo: String
    let runs: [Run]
    var replacedBy: String? = nil

    var label: String {
        if let pr = runs.first(where: { !$0.pr.isEmpty })?.pr { return "#\(pr)" }
        return String((runs.first?.sha ?? "").prefix(7))
    }
    var title: String {
        let text = runs.first?.title ?? ""
        guard let pr = runs.first(where: { !$0.pr.isEmpty })?.pr else { return text }
        return "#\(pr) \(text)"
    }
    var repoName: String { String(repo.split(separator: "/").last ?? Substring(repo)) }
    var branch: String { runs.first?.branch ?? "" }
    var minutesAgo: Int { runs.map(\.minutesAgo).min() ?? 0 }
    var seconds: Int { runs.map(\.seconds).max() ?? 0 }
    var url: String { runs.first?.url ?? "" }

    var health: Health {
        if replacedBy != nil { return .neutral }
        let all = runs.map(\.health)
        if all.contains(.running) { return .running }
        if all.contains(.failed) { return .failed }
        if all.contains(.passing) { return .passing }
        return .neutral
    }
}

struct Remote: Sendable {
    var runs: [Run] = []
    /// "owner/repo: first line of gh's error" for repositories that could not be read.
    var errors: [String] = []
    var loaded = false

    static func take(_ config: Config) -> Remote {
        var r = Remote()
        r.loaded = true
        // A merge commit shows the PR's own title and number instead of "Merge pull request #N from ...".
        let jq = """
        .workflow_runs[]
        | ((.head_commit.message // "") | capture("^Merge pull request #(?<n>[0-9]+)[^\\n]*\\n+(?<t>[^\\n]+)")? // null) as $m
        | [.id, .status, (.conclusion // ""), ((now - (.created_at | fromdate)) / 60 | floor),
          .name, .head_branch, (($m.t // .display_title) | gsub("\\t"; " ") | .[0:70]), .html_url, .head_sha,
          (((if .status == "completed" then (.updated_at | fromdate) else now end)
            - ((.run_started_at // .created_at) | fromdate)) | floor),
          (($m.n // (.pull_requests[0].number // empty | tostring)) // "")] | @tsv
        """
        for repo in config.allRepos {
            let (code, out, err) = run(["gh", "api", "repos/\(repo)/actions/runs?per_page=12", "--jq", jq])
            if code != 0 {
                let line = err.split(separator: "\n").first.map(String.init) ?? "gh exited with \(code)"
                r.errors.append("\(repo): \(line.prefix(100))")
                continue
            }
            r.runs += out.split(separator: "\n").compactMap { line in
                let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard f.count == 11 else { return nil }
                return Run(id: f[0], repo: repo, status: f[1], conclusion: f[2], minutesAgo: Int(f[3]) ?? 0,
                           workflow: f[4], branch: f[5], title: f[6], url: f[7], sha: f[8],
                           seconds: Int(f[9]) ?? 0, pr: f[10], alias: config.aliases[f[4]] ?? f[4])
            }
        }
        return r
    }
}

// MARK: - Copy as text

@MainActor
final class CopyFeedback: ObservableObject {
    @Published var copied = false
}

/// Copies a plain-text report of one push (repository, branch, commit, each
/// workflow's state and link, failed jobs and steps), to paste into a chat.
struct CopyButton: View {
    let push: Push
    @StateObject private var feedback = CopyFeedback()

    var body: some View {
        Button {
            let push = push
            let feedback = feedback
            Task.detached {
                let text = pushReport(push)
                await MainActor.run {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    feedback.copied = true
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await MainActor.run { feedback.copied = false }
            }
        } label: {
            Image(systemName: feedback.copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 12))
                .foregroundColor(feedback.copied ? .green : .secondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Copy as text")
    }
}

func pushReport(_ push: Push) -> String {
    let sha = String((push.runs.first?.sha ?? "").prefix(7))
    let time = push.health == .running ? "running \(duration(push.seconds))" : "took \(duration(push.seconds))"
    var lines = ["\(push.repo): \(push.title)",
                 "Branch: \(push.branch) · commit \(sha) · \(ago(push.minutesAgo)) · \(time)"]
    if let newer = push.replacedBy {
        lines.append("Replaced by newer push \(newer) on \(push.branch); its checks run instead.")
    }
    for r in push.runs {
        var state = r.status == "completed" ? (r.conclusion.isEmpty ? "completed" : r.conclusion) : r.status
        if r.conclusion == "cancelled", let newer = push.replacedBy {
            state = "cancelled, replaced by newer push \(newer) (not an error)"
        }
        lines.append("- \(r.workflow): \(state) — \(r.url)")
        guard r.status == "completed", r.conclusion != "success", r.conclusion != "skipped",
              r.conclusion != "cancelled" else { continue }
        let jq = """
        .jobs[] | select(.conclusion != null and .conclusion != "success" and .conclusion != "skipped")
        | "  \\(.name): \\(.conclusion)"
          + ([.steps[]? | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out") | .name]
             | if length > 0 then " at step " + join(", ") else "" end)
        """
        let (code, out, _) = run(["gh", "api", "repos/\(push.repo)/actions/runs/\(r.id)/jobs?filter=latest&per_page=50", "--jq", jq])
        if code == 0 { lines += out.split(separator: "\n").map(String.init) }
    }
    return lines.joined(separator: "\n")
}

// MARK: - State

@MainActor
final class CIState: ObservableObject {
    @Published var config = Config.load()
    @Published var local = Local()
    @Published var remote = Remote()
    /// Since when each runner that runs a job has used under 2% CPU.
    @Published var quietSince: [String: Date] = [:]
    private var timers: [Timer] = []
    private var busyLocal = false
    private var busyRemote = false

    init() {
        refreshLocal()
        refreshRemote()
        timers.append(Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshLocal() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshRemote() }
        })
    }

    func refreshLocal() {
        guard !busyLocal else { return }
        busyLocal = true
        Task.detached {
            let config = Config.load()
            let next = Local.take(config)
            await MainActor.run {
                self.config = config
                self.local = next
                self.trackQuiet()
                self.busyLocal = false
            }
        }
    }

    func refreshRemote() {
        guard !busyRemote else { return }
        busyRemote = true
        let config = config
        Task.detached {
            let next = Remote.take(config)
            await MainActor.run {
                self.remote = next
                self.busyRemote = false
            }
        }
    }

    func refreshAll() {
        refreshLocal()
        refreshRemote()
    }

    func setPaused(_ repo: String, _ paused: Bool) {
        let script = stateDir.appendingPathComponent("bin/mac-ci").path
        Task.detached {
            _ = run(["/bin/bash", script, paused ? "pause" : "resume", repo])
            await MainActor.run { self.refreshLocal() }
        }
    }

    /// A job that has used almost no CPU for a long time may be stuck waiting
    /// (on a service, a lock, the network). Runners waiting for a job are idle
    /// by design and do not count.
    private func trackQuiet() {
        let now = Date()
        var next: [String: Date] = [:]
        for c in local.containers where c.job && c.cpuPercent < 2 {
            next[c.id] = quietSince[c.id] ?? now
        }
        quietSince = next
    }

    /// Whole minutes a runner's job has been quiet, from 10 minutes on.
    func quietMinutes(_ c: Container) -> Int? {
        guard let since = quietSince[c.id] else { return nil }
        let minutes = Int(Date().timeIntervalSince(since) / 60)
        return minutes >= 10 ? minutes : nil
    }

    /// Runners of a pool that run a job right now.
    func jobs(_ pool: Pool) -> Int {
        local.containers.filter { $0.pool == pool.id && $0.job }.count
    }

    var cpuDetail: String {
        let load = "load average \(number((local.load1 * 10).rounded() / 10))"
        guard let cpu = local.cpu else { return load }
        let parts = "user \(Int((cpu.user * 100).rounded()))% · system \(Int((cpu.system * 100).rounded()))%"
        // The load average also counts threads waiting on disk and memory.
        if local.load1 > Double(local.cores) && cpu.busy < 0.7 {
            return "\(parts) · \(load): threads waiting on disk or memory, not CPU"
        }
        return "\(parts) · \(load)"
    }

    var memoryDetail: String {
        let m = local.memory
        var parts: [String] = []
        if m.compressedGB >= 0.5 {
            parts.append("\(number(m.compressedDataGB.rounded())) GB compressed into \(number(m.compressedGB.rounded()))")
        }
        if m.swapUsedGB >= 0.1 { parts.append("swap \(number((m.swapUsedGB * 10).rounded() / 10)) GB") }
        if m.swapping {
            parts.append("swapping \(number((m.swapOutMBs + m.swapInMBs).rounded())) MB/s")
        }
        parts.append("\(number(m.cachedGB.rounded())) GB cached files")
        return parts.joined(separator: " · ")
    }

    /// Colour by the kernel's memory pressure and active swapping, not by the share of RAM in use.
    var memoryColor: Color {
        let m = local.memory
        if m.pressure >= 4 { return .red }
        if m.pressure == 2 || m.swapping { return .orange }
        return .green
    }

    var memoryTitle: String {
        switch local.memory.pressure {
        case 4: return "Memory · pressure critical"
        case 2: return "Memory · pressure high"
        case 1: return local.memory.swapping ? "Memory · swapping" : "Memory · pressure normal"
        default: return "Memory in use"
        }
    }

    /// The agent ran within the last two minutes and Docker is up.
    var online: Bool { local.agentLoaded && local.docker && (local.statusAge ?? Int.max) < 120 }

    /// Recent pushes of all repositories, newest first, one per commit.
    var pushes: [Push] {
        var order: [String] = []
        var byKey: [String: [Run]] = [:]
        for r in remote.runs.sorted(by: { $0.minutesAgo < $1.minutesAgo }) {
            let key = "\(r.repo)@\(r.sha)"
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(r)
        }
        let all = order.map { key -> Push in
            let runs = byKey[key] ?? []
            return Push(id: key, repo: runs.first?.repo ?? "", runs: runs)
        }
        var result: [Push] = []
        for (i, push) in all.enumerated() {
            var p = push
            if p.runs.contains(where: { $0.conclusion == "cancelled" }),
               let newer = all[..<i].last(where: { $0.repo == push.repo && $0.branch == push.branch }) {
                p.replacedBy = newer.label
            }
            result.append(p)
        }
        return Array(result.prefix(8))
    }

    /// The latest push of each repository that finished or is running.
    var latestByRepo: [Push] {
        var seen = Set<String>()
        return pushes.filter { $0.health != .neutral && seen.insert($0.repo).inserted }
    }

    var overall: Health? {
        if remote.runs.isEmpty && !remote.errors.isEmpty { return nil }
        let latest = latestByRepo.map(\.health)
        if latest.contains(.running) { return .running }
        if latest.contains(.failed) { return .failed }
        return latest.isEmpty ? .neutral : .passing
    }

    var headline: String {
        guard local.loaded else { return "Loading…" }
        let failed = latestByRepo.filter { $0.health == .failed }.map(\.repoName)
        let running = latestByRepo.filter { $0.health == .running }.count
        if !failed.isEmpty { return "Failed: \(failed.joined(separator: ", "))" }
        if running > 0 { return "\(running) repositor\(running == 1 ? "y" : "ies") checking…" }
        if remote.runs.isEmpty && !remote.errors.isEmpty { return "Can't read GitHub runs" }
        if !remote.loaded { return "Loading…" }
        return remote.runs.isEmpty ? "No runs yet" : "All latest checks passed"
    }

    var icon: NSImage {
        guard let health = overall else { return symbol("exclamationmark.triangle", nil) }
        switch health {
        case .running: return symbol("arrow.triangle.2.circlepath", .systemBlue)
        case .failed: return symbol("xmark.circle.fill", .systemRed)
        case .passing, .neutral:
            return online ? symbol("checkmark.circle.fill", .systemGreen) : symbol("checkmark.circle", .systemGray)
        }
    }

    var agentLine: String {
        if !local.agentLoaded { return "Agent not installed or stopped (mac-ci install CONFIG)." }
        if !local.docker { return "Docker is stopped: no runners; CI goes elsewhere." }
        guard let age = local.statusAge else { return "The agent has not run yet." }
        if age >= 120 { return "No update from the agent for \(duration(age))." }
        return "Agent running · updated \(duration(age)) ago"
    }

    /// CI runners first, then everything else, busiest first; at most 10 rows.
    var shownContainers: [Container] {
        Array((local.containers.filter { !$0.repo.isEmpty } + local.containers.filter { $0.repo.isEmpty }).prefix(10))
    }
}

func symbol(_ name: String, _ color: NSColor?) -> NSImage {
    let base = NSImage(systemSymbolName: name, accessibilityDescription: "Mac CI") ?? NSImage()
    guard let color else {
        base.isTemplate = true
        return base
    }
    let image = base.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color])) ?? base
    image.isTemplate = false
    return image
}

func openLink(_ url: String) {
    if let u = URL(string: url) { NSWorkspace.shared.open(u) }
}

func duration(_ seconds: Int) -> String {
    if seconds < 60 { return "\(max(seconds, 0))s" }
    if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
    return "\(seconds / 3600)h \(seconds % 3600 / 60)m"
}

func hoursMinutes(_ minutes: Int) -> String {
    minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h \(minutes % 60)m"
}

func ago(_ minutes: Int) -> String {
    if minutes < 1 { return "just now" }
    if minutes < 60 { return "\(minutes) min ago" }
    if minutes < 48 * 60 { return "\(minutes / 60) h ago" }
    return "\(minutes / 1440) d ago"
}

func number(_ value: Double) -> String {
    value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
}

// MARK: - Views

struct Chip: View {
    let text: String
    let color: Color
    var symbolName: String? = nil

    var body: some View {
        HStack(spacing: 3) {
            if let symbolName { Image(systemName: symbolName).font(.system(size: 9)) }
            Text(text).font(.system(size: 10, weight: .medium)).lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundColor(color)
        .background(color.opacity(0.12))
        .clipShape(Capsule())
    }
}

struct SectionTitle: View {
    let text: String
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(.secondary)
    }
}

/// A labelled bar: "CPU   4.1 of 10 cores busy", with an optional note below.
struct Meter: View {
    let title: String
    let value: Double
    let total: Double
    let unit: String
    var detail: String? = nil
    /// Overrides the colour by share (green, orange from 70%, red from 90%).
    var tint: Color? = nil

    var fraction: Double { total > 0 ? min(value / total, 1) : 0 }
    var color: Color { tint ?? (fraction > 0.9 ? .red : fraction > 0.7 ? .orange : .green) }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).font(.system(size: 11))
                Spacer()
                Text("\(number(value)) of \(number(total)) \(unit)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(color).frame(width: geo.size.width * fraction)
                }
            }
            .frame(height: 5)
            if let detail {
                Text(detail).font(.system(size: 10)).foregroundColor(.secondary).lineLimit(2)
            }
        }
    }
}

struct PoolRow: View {
    let pool: Pool
    /// Runners of this pool that run a job now.
    let jobs: Int
    let toggle: (Bool) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(dot).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(pool.repo) · \(pool.name)").font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(detail).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if pool.blocked > 0 {
                Chip(text: "\(pool.blocked) waiting", color: .orange, symbolName: "hourglass")
            }
            Button(pool.paused ? "Resume" : "Pause") { toggle(!pool.paused) }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .help(pool.paused
                      ? "Start runners for \(pool.repo) on this Mac again"
                      : "Stop starting runners for \(pool.repo); its CI goes elsewhere")
        }
    }

    var dot: Color {
        if pool.paused { return .gray }
        if !pool.ready { return .orange }
        return jobs > 0 ? .blue : .green
    }

    var detail: String {
        let size = "\(number(pool.cpu)) CPU · \(number(pool.memGB)) GB each"
        if pool.paused { return "Paused · \(size)" }
        if !pool.ready { return "No runner image yet · \(size)" }
        // A runner that is up is not busy until GitHub gives it a job (spare runners wait for one).
        let busy: String
        if pool.active == 0 {
            busy = "no runners"
        } else if jobs == 0 {
            busy = "\(pool.active) of \(pool.max) up, waiting for jobs"
        } else {
            busy = "\(jobs) running a job, \(pool.active) of \(pool.max) up"
        }
        return "\(busy) · \(size)"
    }
}

struct ContainerRow: View {
    let container: Container
    /// Minutes the runner's job has used under 2% CPU, from 10 on.
    var quietMinutes: Int? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: container.repo.isEmpty ? "shippingbox" : "hammer")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(container.repo.isEmpty ? container.name : "CI runner · \(container.repo)")
                    .font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                Text(subtitle)
                    .font(.system(size: 10)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let quiet = quietMinutes {
                Chip(text: "quiet \(hoursMinutes(quiet))", color: .orange, symbolName: "zzz")
                    .help("This job has used under 2% CPU for \(hoursMinutes(quiet)): it may be stuck waiting on something.")
            }
            Text("\(number((container.cpuPercent * 10).rounded() / 10))%")
                .font(.system(size: 11).monospacedDigit())
                .frame(width: 48, alignment: .trailing)
            Text(container.memory)
                .font(.system(size: 11).monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 70, alignment: .trailing)
        }
    }

    var subtitle: String {
        let up = "up \(container.runningFor.replacingOccurrences(of: " ago", with: ""))"
        guard !container.repo.isEmpty else { return "\(container.image) · \(up)" }
        return "\(container.job ? "running a job" : "waiting for a job") · \(up) · \(container.image)"
    }
}

struct PushRow: View {
    let push: Push

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Button {
                openLink(push.url)
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: push.health.symbol)
                        .font(.system(size: 18))
                        .foregroundColor(push.health.color)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(push.title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        HStack(spacing: 5) {
                            Chip(text: push.repoName, color: .accentColor)
                            Text(meta)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        HStack(spacing: 4) {
                            ForEach(push.runs) { r in Chip(text: r.alias, color: r.health.color, symbolName: r.health.symbol) }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open on GitHub")
            CopyButton(push: push)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(Color.primary.opacity(0.03))
        .cornerRadius(6)
    }

    var meta: String {
        let time = push.health == .running ? "running \(duration(push.seconds))" : "took \(duration(push.seconds))"
        if let newer = push.replacedBy {
            return "\(push.branch) · replaced by \(newer) · \(ago(push.minutesAgo))"
        }
        return [push.branch, ago(push.minutesAgo), time].joined(separator: " · ")
    }
}

struct FooterButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage).font(.system(size: 11))
        }
        .buttonStyle(.borderless)
    }
}

struct Panel: View {
    @ObservedObject var state: CIState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: state.overall?.symbol ?? "exclamationmark.triangle.fill")
                    .font(.system(size: 26))
                    .foregroundColor(state.overall?.color ?? .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mac CI").font(.system(size: 13, weight: .semibold))
                    Text(state.headline)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }

            // How loaded the Mac is.
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: "This Mac")
                Meter(title: "CPU", value: ((state.local.cpu?.busy ?? 0) * Double(state.local.cores) * 10).rounded() / 10,
                      total: Double(state.local.cores), unit: "cores busy", detail: state.cpuDetail)
                Meter(title: state.memoryTitle, value: (state.local.memory.usedGB * 10).rounded() / 10,
                      total: state.local.memory.totalGB.rounded(), unit: "GB", detail: state.memoryDetail,
                      tint: state.memoryColor)
                if state.local.budgetCPU > 0 {
                    Meter(title: "Runner budget, CPU", value: state.local.usedCPU,
                          total: state.local.budgetCPU, unit: "CPU")
                    Meter(title: "Runner budget, memory", value: state.local.usedGB.rounded(),
                          total: state.local.budgetGB.rounded(), unit: "GB")
                }
                HStack(spacing: 6) {
                    Circle().fill(state.online ? Color.green : Color.gray).frame(width: 7, height: 7)
                    Text(state.agentLine).font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.04))
            .cornerRadius(8)

            if !state.local.pools.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle(text: "Runners")
                    ForEach(state.local.pools) { pool in
                        PoolRow(pool: pool, jobs: state.jobs(pool)) { paused in state.setPaused(pool.repo, paused) }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                SectionTitle(text: "Containers")
                if !state.local.docker {
                    Text("Docker is not running.").font(.system(size: 11)).foregroundColor(.secondary)
                } else if state.local.containers.isEmpty {
                    Text("Nothing running.").font(.system(size: 11)).foregroundColor(.secondary)
                }
                ForEach(state.shownContainers) { c in ContainerRow(container: c, quietMinutes: state.quietMinutes(c)) }
                if state.local.containers.count > 10 {
                    Text("and \(state.local.containers.count - 10) more")
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                SectionTitle(text: "Recent pushes")
                ForEach(state.remote.errors, id: \.self) { error in
                    Text("Can't read \(error)").font(.system(size: 11)).foregroundColor(.orange).lineLimit(2)
                }
                if state.pushes.isEmpty {
                    Text(state.remote.loaded ? "Nothing to show yet." : "Loading…")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .padding(.vertical, 6)
                }
                ForEach(state.pushes) { push in PushRow(push: push) }
            }

            Divider()

            HStack(spacing: 12) {
                FooterButton(title: "Agent log", systemImage: "doc.text") {
                    NSWorkspace.shared.open(logDir.appendingPathComponent("agent.log"))
                }
                FooterButton(title: "Refresh", systemImage: "arrow.clockwise") { state.refreshAll() }
                Spacer()
                FooterButton(title: "Quit", systemImage: "power") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 400)
    }
}

@main
struct MacCIApp: App {
    @StateObject private var state = CIState()

    var body: some Scene {
        MenuBarExtra {
            Panel(state: state)
        } label: {
            Image(nsImage: state.icon)
        }
        .menuBarExtraStyle(.window)
    }
}
