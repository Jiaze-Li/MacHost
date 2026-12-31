import Foundation

enum Command {
    enum InputError: Error { case invalid }

    // Seconds since start and decimal MB. No live system actions.
    static func replay(_ tokens: [String]) throws -> [String] {
        guard (1...4096).contains(tokens.count) else { throw InputError.invalid }
        var previous = -1
        var sentinel = Sentinel(recovering: false, perform: { _ in true })
        return try tokens.map { token in
            let parts = token.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let second = Int(parts[0]), second > previous else {
                throw InputError.invalid
            }
            previous = second
            var free: Int64?
            if parts[1] != "?" {
                guard let mb = Int64(parts[1]), (0...(Int64.max / 1_000_000)).contains(mb) else {
                    throw InputError.invalid
                }
                free = mb * 1_000_000
            }
            return "\(second) " + sentinel.tick(second, free).rawValue
        }
    }
}

extension Command {
    static func gate(bytes: Int64) -> Admission.Result {
        let lock = Control.system.incident
        if lock.active { return .locked }
        let start = Reading.sample()
        Thread.sleep(forTimeInterval: 2)
        let end = Reading.sample()
        if lock.active { return .locked }
        return Admission().check(start, end, bytes: bytes, heavy: false)
    }
}

enum Catalog {
    struct Entry: Decodable {
        let source: String?
        let purpose: String?
        let entry: String?
        let output: String?
        let impact: String?
    }

    static func rows(_ input: Data) throws -> [String] {
        guard input.count <= 262144 else { throw Command.InputError.invalid }
        let entries = try JSONDecoder().decode([Entry].self, from: input)
        let forbidden = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "|"))
        for row in entries {
            for value in [row.source, row.entry, row.purpose, row.output, row.impact].compactMap({ $0 }) {
                guard value.rangeOfCharacter(from: forbidden) == nil else { throw Command.InputError.invalid }
            }
        }
        let known = entries.filter { !($0.source ?? "").isEmpty }
        let unknown = entries.filter { ($0.source ?? "").isEmpty }.map { [$0] }
        let groups = Array(Dictionary(grouping: known, by: { $0.source }).values) + unknown
        return groups.map { group in
            [\.source, \.purpose, \.entry, \.output, \.impact].map { (key: KeyPath<Entry, String?>) in
                let values = Set(group.compactMap { $0[keyPath: key] }.filter { !$0.isEmpty })
                return values.isEmpty ? "未知" : values.sorted().joined(separator: "、")
            }.joined(separator: " | ")
        }.sorted()
    }
}

extension Command {
    static func clearance(_ samples: [Reading]) -> Bool {
        guard samples.count == 3, samples.allSatisfy({ $0.complete && ($0.free ?? 0) > 30_000_000_000 && $0.seconds >= 0 }),
              samples[2].seconds - samples[0].seconds >= 30 else { return false }
        let gate = Admission()
        return zip(samples, samples.dropFirst()).allSatisfy { a, b in
            let elapsed = b.seconds - a.seconds
            return (15...25).contains(elapsed) && gate.check(a, b, bytes: 10_000_000_000, heavy: false) == .allow
        }
    }
}
