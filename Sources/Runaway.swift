import Foundation

// Finds the process behind a sustained fall in free space and stops only that process.
// Runs on the WriterProbe queue while the host is already abnormal. Never on the protection loop.
//
// Three facts must agree in two consecutive windows. Anything else is "unknown" and is left to shutdown.
// 1. Net growth: files the suspect itself holds open for writing gained blocks that still exist.
// 2. Own writes: the kernel counter of the same process covers that growth.
// 3. Exclusion: everybody else wrote too little to explain the loss.
struct Finding: Equatable {
    static let share = 0.6
    static let spareForOthers = 0.4
    static let minimumFiles = 8

    struct Suspect {
        var written: Int64 = 0          // Kernel logical writes in this window
        var direct: Int64 = 0           // Block growth that the suspect's own file offset moved through
        var born = 0                    // Distinct new files seen open for writing
        var survived = 0                // Of those, still allocated at the end
        var overwriting = false         // Writes seen that add nothing here (old blocks or another volume)
        var growing = false             // Any file gained blocks

        // Small files are open too briefly to add up. Their surviving share scales the exact write counter.
        var consumed: Int64 {
            let sampled = survived >= Finding.minimumFiles && !overwriting
                ? Int64(Double(written) * Double(survived) / Double(max(born, 1))) : 0
            return max(0, min(written, max(direct, sampled)))
        }
        var harmless: Bool { overwriting && !growing && born == 0 }
    }

    // others: writes by processes that were not examined closely.
    static func culprit(lost: Int64, suspects: [Suspect], others: Int64) -> Int? {
        guard lost > 0, others >= 0 else { return nil }
        let matches = suspects.indices.filter { index in
            let rest = suspects.indices.reduce(others) { sum, other in
                other == index || suspects[other].harmless ? sum : sum + suspects[other].written
            }
            return Double(suspects[index].consumed) >= Double(lost) * share &&
                Double(rest) <= Double(lost) * spareForOthers
        }
        return matches.count == 1 ? matches[0] : nil
    }

    // Leave a process alone until the emergency shutdown line is about two minutes away.
    static func urgent(free: Int64, lost: Int64, seconds: Double) -> Bool {
        lost > 0 && seconds > 0 && Double(free - Level.stop) <= Double(lost) / seconds * 120
    }
}

// PID plus the kernel's pid version. exec, exit and PID reuse all invalidate it.
struct ProcessIdentity: Equatable {
    let token: audit_token_t
    var pid: Int32 { Int32(bitPattern: token.val.5) }
    static func == (a: Self, b: Self) -> Bool { a.token.val.5 == b.token.val.5 && a.token.val.7 == b.token.val.7 }

    init?(_ pid: Int32) {
        var name = mach_port_t()
        guard pid > 1, task_name_for_pid(mach_task_self_, pid, &name) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(mach_task_self_, name) }
        var value = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &value) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, Int32(bitPattern: value.val.5) == pid else { return nil }
        token = value
    }

    // The kernel compares the version while delivering. There is no bare PID fallback.
    static func deliver(_ target: ProcessIdentity, _ signal: Int32) -> Bool {
        var token = target.token
        return proc_signal_with_audittoken(&token, signal) == 0
    }

    var running: Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_status != UInt32(SZOMB) else { return false }
        return ProcessIdentity(pid) == self
    }

    var children: [Int32] {
        var ids = [Int32](repeating: 0, count: 256)
        let count = proc_listchildpids(pid, &ids, Int32(ids.count * MemoryLayout<Int32>.stride))
        return Array(ids.prefix(max(0, min(ids.count, Int(count)))))
    }
}

// Metadata of files one process has open for writing. No paths and no contents.
struct OpenFiles {
    struct Key: Hashable { let device: UInt32, inode: UInt64 }
    struct File {
        var baseline: Int64
        var blocks: Int64
        let firstOffset: Int64
        var offset: Int64
        let born: Bool
        var touched: Bool
        var linked: Bool
        var open = true
        var sightings = 1
    }

    private(set) var files: [Key: File] = [:]
    private let home: UInt32
    private let start: Double
    static let limit = 4096

    init(home: UInt32, start: Double) {
        self.home = home
        self.start = start
    }

    // Files still open carry their size into the next window, so growth is never counted twice.
    func next(start: Double) -> OpenFiles {
        var copy = OpenFiles(home: home, start: start)
        for (key, old) in files where old.open {
            copy.files[key] = File(baseline: old.blocks, blocks: old.blocks, firstOffset: old.offset,
                                   offset: old.offset, born: false, touched: false, linked: old.linked)
        }
        return copy
    }

    mutating func look(_ pid: Int32) {
        var table = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
        let stride = MemoryLayout<proc_fdinfo>.stride
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &table, Int32(table.count * stride))
        for entry in table.prefix(max(0, Int(bytes) / stride)) where entry.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfo()
            let size = Int32(MemoryLayout<vnode_fdinfo>.size)
            guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDVNODEINFO, &info, size) == size,
                  info.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
            let st = info.pvi.vi_stat
            guard st.vst_mode & S_IFMT == S_IFREG else { continue }
            let key = Key(device: st.vst_dev, inode: st.vst_ino)
            let blocks = st.vst_blocks * 512
            let modified = Double(st.vst_mtime) + Double(st.vst_mtimensec) / 1e9 >= start
            if var file = files[key] {
                file.blocks = blocks
                file.offset = max(file.offset, info.pfi.fi_offset)
                file.touched = file.touched || modified
                file.linked = st.vst_nlink > 0
                file.open = true
                file.sightings += 1
                files[key] = file
            } else if files.count < Self.limit {
                let born = Double(st.vst_birthtime) + Double(st.vst_birthtimensec) / 1e9 >= start
                files[key] = File(baseline: born ? 0 : blocks, blocks: blocks,
                                  firstOffset: born ? 0 : info.pfi.fi_offset, offset: info.pfi.fi_offset,
                                  born: born, touched: modified, linked: st.vst_nlink > 0)
            }
        }
    }

    // Call after a final look. Closed files are checked by inode. A deleted file gives its space back.
    mutating func summary(_ pid: Int32, written: Int64) -> Finding.Suspect {
        let before = files.mapValues(\.sightings)
        look(pid)
        var result = Finding.Suspect(written: written)
        for (key, var file) in files {
            let open = file.sightings > before[key, default: 0]
            if !open {
                file.open = false
                var st = stat()
                file.blocks = lstat("/.vol/\(key.device)/\(key.inode)", &st) == 0 ? st.st_blocks * 512 : 0
                files[key] = file
            }
            guard file.touched || file.born else { continue }
            guard key.device == home else { result.overwriting = true; continue }
            let growth = file.blocks - file.baseline
            result.direct += min(growth, max(0, file.offset - file.firstOffset))
            if growth > 0 { result.growing = true }
            if file.born {
                result.born += 1
                if growth > 0 { result.survived += 1 }
            } else if growth <= 0 {
                result.overwriting = true
            }
        }
        // Forget files that are gone, so the table stays small.
        files = files.filter { $0.value.blocks > 0 || $0.value.linked }
        return result
    }
}

final class Investigator {
    struct Tools {
        var list: (inout [Int32]) -> Int32 = Activity.everyProcess
        var free: () -> Int64? = {
            var fs = statfs()
            guard statfs("/System/Volumes/Data", &fs) == 0 else { return nil }
            return Int64(exactly: fs.f_bavail * UInt64(fs.f_bsize))
        }
        // Off unless the installed service turns it on. Tests and the viewer can never stop a process.
        var signal: (ProcessIdentity, Int32) -> Bool = { _, _ in false }
        var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
        var step: Int64 = 64_000_000        // Net loss that closes a window
    }

    static let shortest = 2.5
    static let longest = 60.0               // Slower losses never lead to a termination
    static let watched = 3

    private struct Watch { let identity: ProcessIdentity; let process: Activity.Key; var files: OpenFiles }
    private struct Window {
        let start: Double
        let wall: Double
        let free: Int64
        var writes: [Activity.Key: Int64] = [:]
        var complete = true
    }
    private struct Verdict { let identity: ProcessIdentity; let process: Activity.Key; let lost: Int64; let seconds: Double; let at: Double }
    private struct Aftermath { let pid: Int32; let at: Double; let free: Int64; let children: [Int32] }

    private let tools: Tools
    private let home: UInt32
    private var activity = Activity()
    private var window: Window?
    private var watches: [Watch] = []
    private var verdict: Verdict?
    private var streak = 0
    private var lastRound: Double?
    private var aftermath: [Aftermath] = []

    init(tools: Tools = Tools(), volume: String = "/System/Volumes/Data") {
        self.tools = tools
        var st = stat()
        home = stat(volume, &st) == 0 ? UInt32(bitPattern: st.st_dev) : 0
    }

    private func open(at now: Double, free: Int64) {
        let wall = Date().timeIntervalSince1970
        window = Window(start: now, wall: wall, free: free)
        watches = watches.map { Watch(identity: $0.identity, process: $0.process, files: $0.files.next(start: wall)) }
    }

    private func forget() {
        window = nil
        watches = []
        verdict = nil
        streak = 0
    }

    // One round. armed is read again right before a signal, so an old permission cannot be used.
    func round(armed: () -> Bool, note: (String) -> Void) -> String {
        burst()
        let (counters, complete) = activity.counters(tools.list)
        let (leader, deltas) = activity.advance(counters)
        let now = tools.clock()
        defer { lastRound = now }
        let clue = Activity.describe(leader)
        guard home != 0, let free = tools.free() else { forget(); return clue + " cause=unknown" }
        if let last = lastRound, now - last > 10 { forget() }
        review(now: now, free: free, note: note)
        guard var current = window else {
            open(at: now, free: free)
            return clue + " cause=unknown"
        }
        for (key, bytes) in deltas { current.writes[key, default: 0] += bytes }
        current.complete = current.complete && complete
        window = current
        let lost = current.free - free
        let seconds = now - current.start
        guard lost > 0 else {
            // Space came back or never fell. Measure from here and stop looking at processes.
            watches = []
            open(at: now, free: free)
            return clue + " cause=unknown"
        }
        // Close looks cost CPU. Only pay for them while the loss is fast enough to matter.
        if Double(lost) * Self.longest >= Double(tools.step) * seconds { choose(current) } else { watches = [] }
        if seconds >= Self.shortest && lost >= tools.step {
            judge(current, lost: lost, seconds: seconds, now: now)
            open(at: now, free: free)
        } else if seconds > Self.longest {
            verdict = nil
            streak = 0
            open(at: now, free: free)
        }
        if let verdict, streak >= 2, now - verdict.at <= Self.longest,
           deltas[verdict.process, default: 0] > 0,
           Finding.urgent(free: free, lost: verdict.lost, seconds: verdict.seconds), armed() {
            stop(verdict, free: free, armed: armed, note: note)
        }
        return clue + " cause=" + (verdict.map { "\($0.identity.pid)x\(streak)" } ?? "unknown")
    }

    // Small files stay open for well under a millisecond. Look often, but only for part of each second.
    private func burst() {
        guard !watches.isEmpty else { return }
        let end = tools.clock() + 0.6
        repeat {
            for index in watches.indices { watches[index].files.look(watches[index].identity.pid) }
            usleep(500)
        } while tools.clock() < end
    }

    private func choose(_ current: Window) {
        let top = current.writes.sorted { $0.value > $1.value }.prefix(Self.watched).map(\.key)
        watches = top.compactMap { process in
            guard process.pid != getpid(), let identity = ProcessIdentity(process.pid) else { return nil }
            if let known = watches.first(where: { $0.process == process && $0.identity == identity }) { return known }
            return Watch(identity: identity, process: process,
                         files: OpenFiles(home: home, start: current.wall))
        }
    }

    private func judge(_ current: Window, lost: Int64, seconds: Double, now: Double) {
        var suspects: [Finding.Suspect] = []
        for index in watches.indices {
            let watch = watches[index]
            var result = watches[index].files.summary(watch.identity.pid, written: current.writes[watch.process, default: 0])
            // A new image in the same process invalidates everything seen before it.
            if !watch.identity.running { result = Finding.Suspect(written: result.written) }
            suspects.append(result)
        }
        let examined = Set(watches.map(\.process))
        let others = current.writes.filter { !examined.contains($0.key) }.values.reduce(0, +)
        guard current.complete, let index = Finding.culprit(lost: lost, suspects: suspects, others: others) else {
            verdict = nil
            streak = 0
            return
        }
        streak = verdict?.identity == watches[index].identity ? streak + 1 : 1
        verdict = Verdict(identity: watches[index].identity, process: watches[index].process,
                          lost: lost, seconds: seconds, at: now)
    }

    private func stop(_ target: Verdict, free: Int64, armed: () -> Bool, note: (String) -> Void) {
        let id = target.identity
        let name = Activity.name(id.pid)
        let children = id.children
        // Attribution starts over whatever happens next. One verdict authorizes one attempt.
        defer { forget() }
        guard tools.signal(id, SIGTERM) else {
            note("stop=refused pid=\(id.pid) name=\(name)")
            return
        }
        let rate = Double(target.lost) / target.seconds
        note("stop=term pid=\(id.pid) name=\(name) free=\(free) lost=\(target.lost) seconds=\(Int(target.seconds))")
        // At most two seconds, less when the shutdown line is close.
        let grace = min(2, max(0.2, Double(free - Level.stop) / rate / 3))
        let start = tools.clock()
        while id.running && tools.clock() - start < grace { usleep(50_000) }
        if id.running {
            // The permission may predate this moment, so look at the disk itself once more.
            guard armed(), let current = tools.free(), current < free else {
                note("stop=waiting pid=\(id.pid)")
                return
            }
            note(tools.signal(id, SIGKILL) ? "stop=kill pid=\(id.pid)" : "stop=refused pid=\(id.pid)")
            let sent = tools.clock()
            while id.running && tools.clock() - sent < 1 { usleep(50_000) }
        }
        note("stop=\(id.running ? "alive" : "exited") pid=\(id.pid)")
        if !id.running {
            aftermath.append(Aftermath(pid: id.pid, at: tools.clock(), free: tools.free() ?? free, children: children))
        }
    }

    // Exit alone is not success. Report whether the host stopped losing space.
    private func review(now: Double, free: Int64, note: (String) -> Void) {
        let due = aftermath.filter { now - $0.at >= 10 }
        aftermath.removeAll { now - $0.at >= 10 }
        for done in due {
            let left = done.children.filter { kill($0, 0) == 0 || errno == EPERM }.count
            let lost = done.free - free
            let falling = Double(lost) * Self.longest >= Double(tools.step) * (now - done.at)
            note("stop=review pid=\(done.pid) freeDelta=\(-lost) seconds=\(Int(now - done.at)) falling=\(falling) children=\(left)")
        }
    }
}
