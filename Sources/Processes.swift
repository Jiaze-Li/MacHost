import Foundation

struct LiveProcess: Identifiable {
    let id: Int32
    let name: String
    let parent: Int32
    let script: String?
    let interpreter: Bool

    static func isInterpreter(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["sh","bash","zsh","dash","ksh","fish","csh","tcsh","osascript","node","nodejs",
                "bun","deno","swift","swift-frontend","pwsh","lua","rscript","tclsh","awk","node_repl",
                "java","julia","groovy","scala","elixir","guile","nu","yarn","npx","npm"].contains(lower)
            || ["python","ruby","perl","php","pypy"].contains { prefix in
                lower.hasPrefix(prefix) && lower.dropFirst(prefix.count).allSatisfy { $0.isNumber || $0 == "." }
            }
    }

    // KERN_PROCARGS2 includes environment data. Only examine leading argv entries,
    // never display command text, options, environment or script arguments.
    static func filename(_ data: ArraySlice<UInt8>) -> String? {
        guard data.count > 4 else { return nil }
        let count = data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count >= 2, let start = data.dropFirst(4).firstIndex(of: 0) else { return nil }
        var rest = data[start...].drop(while: { $0 == 0 })
        for index in 0..<min(Int(count), 16) {
            guard let end = rest.firstIndex(of: 0) else { return nil }
            let part = rest[..<end]
            rest = rest[rest.index(after: end)...]
            if index == 0 { continue }
            guard part.count <= 4096, let value = String(bytes: part, encoding: .utf8) else { return nil }
            if ["-B","-I","-u","-E","-s","-O","-S","-x","-f","--"].contains(value) { continue }
            guard !value.hasPrefix("-"), !value.contains("://"),
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let leaf = (value as NSString).lastPathComponent
            let ext = (leaf as NSString).pathExtension.lowercased()
            guard ["py","pyw","sh","command","bash","zsh","js","cjs","mjs","ts","rb","pl","php","lua",
                   "swift","scpt","applescript","r","ps1","fish","tcl","jl","awk","jar"].contains(ext),
                  leaf.count <= 150 else { return nil }
            return leaf
        }
        return nil
    }

    static func scriptName(_ pid: Int32) -> String? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 262144
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return filename(buffer.prefix(size))
    }
}

struct Processes {
    var rows: [LiveProcess] = []
    var hidden = 0
    var partial = false

    static func sample() -> Processes {
        var result = Processes()
        var ids = [Int32](repeating: 0, count: 16384)
        let n = Int(proc_listallpids(&ids, Int32(ids.count * MemoryLayout<Int32>.stride)))
        result.partial = n <= 0 || n >= ids.count
        for pid in ids.prefix(max(0, n)) where pid > 0 {
            var buf = [CChar](repeating: 0, count: 256)
            guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { result.hidden += 1; continue }
            let name = String(cString: buf).components(separatedBy: .controlCharacters).joined()
            let interpreter = LiveProcess.isInterpreter(name)
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            let ok = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size
            let script = interpreter && ok && info.pbi_uid == getuid() ? LiveProcess.scriptName(pid) : nil
            result.rows.append(LiveProcess(id: pid, name: name, parent: ok ? Int32(info.pbi_ppid) : 0,
                                           script: script, interpreter: interpreter))
        }
        result.rows.sort { $0.id > $1.id }
        return result
    }
}
