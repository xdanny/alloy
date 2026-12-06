import Foundation

/// JSONL experiment log in `~/Library/Application Support/Alloy/experiments.jsonl` (§4.8).
@Observable
final class ExperimentStore {
    private(set) var experiments: [Experiment] = []
    private(set) var lastError: String?
    let fileURL: URL

    init(directory: URL? = nil) {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = directory ?? appSupport.appendingPathComponent("Alloy", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("experiments.jsonl")
        if directory == nil && !FileManager.default.fileExists(atPath: fileURL.path) {
            let legacy = appSupport
                .appendingPathComponent("CodexMLXStudio", isDirectory: true)
                .appendingPathComponent("experiments.jsonl")
            if FileManager.default.fileExists(atPath: legacy.path) {
                try? FileManager.default.copyItem(at: legacy, to: fileURL)
            }
        }
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL) else { experiments = []; return }
        experiments = data.split(separator: UInt8(ascii: "\n")).compactMap {
            try? Experiment.decoder.decode(Experiment.self, from: Data($0))
        }.sorted { $0.ts > $1.ts }
    }

    func add(_ e: Experiment) {
        experiments.insert(e, at: 0)
        do {
            var line = try Experiment.encoder.encode(e)
            line.append(UInt8(ascii: "\n"))
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let h = try FileHandle(forWritingTo: fileURL)
                defer { try? h.close() }
                try h.seekToEnd()
                try h.write(contentsOf: line)
            } else {
                try line.write(to: fileURL, options: .atomic)
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func update(_ id: String, _ change: (inout Experiment) -> Void) {
        guard let i = experiments.firstIndex(where: { $0.id == id }) else { return }
        change(&experiments[i])
        persistAll()
    }

    func delete(_ ids: Set<String>) {
        experiments.removeAll { ids.contains($0.id) }
        persistAll()
    }

    /// Exactly one baseline per model.
    func setBaseline(_ id: String) {
        guard let model = experiments.first(where: { $0.id == id })?.model else { return }
        for i in experiments.indices where experiments[i].model == model {
            experiments[i].baseline = experiments[i].id == id
        }
        persistAll()
    }

    func baseline(for model: String) -> Experiment? {
        experiments.first { $0.model == model && $0.baseline }
            ?? experiments.last { $0.model == model && $0.kind == "speed-check" }
    }

    func latest(for model: String, preset: String? = nil) -> Experiment? {
        experiments.first { $0.model == model && (preset == nil || $0.preset == preset) && $0.kind == "speed-check" }
    }

    func recent(for model: String, limit: Int = 3) -> [Experiment] {
        Array(experiments.filter { $0.model == model }.prefix(limit))
    }

    /// Export to `<repo>/results/studio/<date>.jsonl` (next to the bench results).
    func export(_ items: [Experiment], repoPath: String) throws -> URL {
        let dir = URL(fileURLWithPath: repoPath).appendingPathComponent("results/studio", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        let url = dir.appendingPathComponent("\(f.string(from: Date())).jsonl")
        var data = Data()
        for e in items.sorted(by: { $0.ts < $1.ts }) {
            data.append(try Experiment.encoder.encode(e))
            data.append(UInt8(ascii: "\n"))
        }
        try data.write(to: url, options: .atomic)
        return url
    }

    private func persistAll() {
        do {
            var data = Data()
            for e in experiments.sorted(by: { $0.ts < $1.ts }) {
                data.append(try Experiment.encoder.encode(e))
                data.append(UInt8(ascii: "\n"))
            }
            try data.write(to: fileURL, options: .atomic)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }
}
