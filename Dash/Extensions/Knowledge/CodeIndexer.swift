import CryptoKit
import DashKit
import Foundation

/// Indexes one local repository into the knowledge graph, incrementally: only files whose
/// content changed are parsed again. Builds repository → directory → file → symbol nodes,
/// import edges, call edges (resolved by name), and, from git history, who changes which
/// files, which files change together, and which tickets touched them.
struct CodeIndexer: Sendable {
    let root: URL
    let store: KnowledgeStore
    var readHistory = true
    var historyDays = 180
    var extractors: [any CodeExtractor] = CodeExtractors.all

    struct Report: Sendable, Equatable {
        var files = 0
        var parsed = 0
        var removed = 0
        var symbols = 0
        /// Time spent in the extractors (services, endpoints, …) and in the link pass after them.
        var extractTime: Duration = .zero
        var linkTime: Duration = .zero
        /// Git history was read again (a new commit or a new day).
        var history = false
    }

    var repoID: String { "repo:" + root.path }

    /// What phase 2 (calls and inheritance) needs from a changed file: much smaller than the
    /// parsed file, its text and its extracted nodes, which are released after phase 1.
    struct ChangedFile: Sendable {
        struct Symbol: Sendable {
            let id: String
            let name: String
            let calls: [String]
            let inherits: [String]
        }
        let path: String
        let symbols: [Symbol]
    }

    static let skippedDirectories: Set<String> = ["node_modules", "vendor", "Pods", ".build", "build", "dist", "DerivedData",
                                                  "target", ".git", ".worktrees", ".terraform", "__pycache__", ".venv", "venv", "third_party", "Carthage"]
    static let maxFileBytes = 1_000_000

    func index() async throws -> Report {
        var report = Report()
        // A mirror of a remote repository says where it comes from; a checkout has its origin.
        let mirror = RemoteRepository.marker(in: root)
        let origin = mirror == nil ? Self.remote(root) : nil
        let remote = mirror?.slug ?? origin?.slug
        // The page on the host the origin names (GitHub, GitLab, a company server), not always github.com.
        let repoNode = KnowledgeNode(id: repoID, kind: "repo", name: mirror.map { String($0.slug.split(separator: "/").last ?? "") } ?? root.lastPathComponent,
                                     qualified: remote ?? "", repo: repoID, path: "",
                                     url: mirror?.webURL ?? origin.flatMap { origin in origin.host.map { "https://\($0)/\(origin.slug)" } } ?? "", source: "code")
        let files = listFiles()
        report.files = files.count
        // The file list as it was at the last index: directories and test links only follow it.
        let listing = KnowledgeAnalysis.stableHash(files.joined(separator: "\n"))
        let sameFiles = try await store.meta("files:" + repoID) == listing
        // Call names are kept per symbol since v2 of the index, and extractors find more with each
        // version: parse everything once when either is missing.
        let callsStored = try await store.meta("calls-v2:" + repoID) != nil
        let extractStored = try await store.meta(CodeExtractors.version + ":" + repoID) != nil
        // A run stopped between writing files and rebuilding calls, inheritance and links left hashes
        // that say "done" for edges never made: everything is parsed again.
        let indexingKey = "indexing:" + repoID
        let interrupted = try await store.meta(indexingKey) != nil
        let indexed = try await store.fileHashes(repo: repoID)
        let known = callsStored && extractStored && !interrupted ? indexed : [:]
        // A file whose modification time and size are what they were when it was indexed isn't read.
        let stamps = known.isEmpty ? [:] : try await store.fileStamps(repo: repoID)
        var freshStamps: [String: String] = [:]
        // Names defined in files that change or go: their callers elsewhere are resolved again.
        var touchedNames = Set<String>()
        let goModule = Self.goModule(root)
        let context = ExtractionContext(root: root, files: files, goModule: goModule)
        var timings: [String: Duration] = [:]

        // Phase 1: nodes, containment, definitions and imports of changed files.
        // Only what phase 2 needs is kept per changed file (symbol ids, names, calls, supertypes),
        // never the parsed file, the text or the extracted nodes: those go to the store in
        // batches of 200 and are released.
        var changed: [ChangedFile] = []
        var parsedPaths = Set<String>()
        var touchedDirectories = Set<String>()
        // Written in batches, one transaction each.
        var batch: [KnowledgeStore.FileGraph] = []
        // Types elsewhere that extend a symbol of a file about to be replaced, with the name they
        // extend: resolved again once the files are written, as the symbol may have moved.
        var inheritors: [(id: String, name: String)] = []
        var marked = interrupted
        func flush() async throws {
            guard !batch.isEmpty else { return }
            if !marked {
                try await store.setMeta(indexingKey, "1")
                marked = true
            }
            for file in batch where indexed[file.path] != nil {
                for row in try await store.strings("""
                    SELECT e.src || char(31) || n.name FROM nodes n JOIN edges e ON e.dst = n.id AND e.kind = 'inherits'
                    WHERE n.repo = ?1 AND n.path = ?2 AND n.kind = 'symbol'
                    """, [repoID, file.path]) {
                    let parts = row.split(separator: "\u{1f}", maxSplits: 1)
                    if parts.count == 2 { inheritors.append((String(parts[0]), String(parts[1]))) }
                }
            }
            try await store.replaceFiles(repo: repoID, batch)
            batch.removeAll(keepingCapacity: true)
        }
        // A Go package's string constants spell routes in its other files and in the files that
        // import it: path → hash of the constants a file declares (none: no entry).
        var goConstants = try await store.meta("go-constants:" + repoID).flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
        let storedGoConstants = goConstants
        var constantDirectories = Set<String>()
        func process(_ path: String, force: Bool) async throws {
            let url = root.appending(path: path)
            guard let language = CodeParser.language(of: path) else { return }
            let stamp = Self.stamp(url)
            if !force, let stamp, known[path] != nil, stamps[path] == stamp { return }
            // Reading, parsing and extracting one file create many short-lived Foundation
            // objects: drain them per file rather than at the end of the run.
            let prepared: (hash: String, text: String)? = autoreleasepool {
                guard let data = try? Data(contentsOf: url), data.count <= Self.maxFileBytes,
                      let text = String(data: data, encoding: .utf8) else { return nil }
                return (SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), text)
            }
            guard let prepared else { return }
            if let stamp { freshStamps[path] = stamp }
            let hash = prepared.hash
            if !force && known[path] == hash { return }
            if known[path] != nil { touchedNames.formUnion(try await store.symbolNames(repo: repoID, path: path)) }
            if language == "go" && !path.hasSuffix("_test.go") {
                let constants = Self.constantsHash(prepared.text)
                if goConstants[path] != constants {
                    goConstants[path] = constants
                    constantDirectories.insert(Self.directory(of: path))
                }
            }
            let (fileGraph, kept) = autoreleasepool { () -> (KnowledgeStore.FileGraph, ChangedFile) in
                let text = prepared.text
                let parsed = CodeParser.parse(text, language: language)
                var (nodes, edges, symbolIDs) = graph(for: path, parsed: parsed, hash: hash, goModule: goModule, paths: context.paths())
                let extra = configAndDecisions(text, path: path, language: language, files: files)
                nodes += extra.nodes
                edges += extra.edges
                let input = ExtractionInput(root: root.path, path: path, language: language, text: text, parsed: parsed,
                                            symbolIDs: symbolIDs, files: files, context: context)
                let extracted = CodeExtractors.run(input, extractors: extractors, timings: &timings)
                nodes += extracted.nodes
                edges += extracted.edges
                return (KnowledgeStore.FileGraph(path: path, nodes: nodes, edges: edges, refs: extracted.refs),
                        ChangedFile(path: path, symbols: zip(symbolIDs, parsed.symbols).map { ChangedFile.Symbol(id: $0, name: $1.name, calls: Array($1.calls), inherits: $1.inherits) }))
            }
            batch.append(fileGraph)
            if batch.count >= 200 { try await flush() }
            changed.append(kept)
            parsedPaths.insert(path)
            report.parsed += 1
            report.symbols += kept.symbols.count
            touchedDirectories.formUnion(Self.ancestors(of: path))
        }
        var pace = KnowledgePace()
        for path in files {
            try await process(path, force: false)
            await pace.breathe()
        }
        let current = Set(files)
        let gone = indexed.keys.filter { !current.contains($0) }
        for path in gone where goConstants.removeValue(forKey: path) != nil { constantDirectories.insert(Self.directory(of: path)) }
        // Files that read what changed elsewhere are parsed again though their own text is the same
        // (everything was parsed when nothing was known).
        let readers = known.isEmpty ? [] : try await dependents(of: constantDirectories, gone: gone, files: files, sameFiles: sameFiles)
        for path in files where readers.contains(path) && !parsedPaths.contains(path) {
            try await process(path, force: true)
            await pace.breathe()
        }
        for path in gone {
            touchedNames.formUnion(try await store.symbolNames(repo: repoID, path: path))
            try await store.removeSymbolCalls(repo: repoID, path: root.path + "/" + path)
            batch.append(KnowledgeStore.FileGraph(path: path, nodes: [], edges: []))
            report.removed += 1
            touchedDirectories.formUnion(Self.ancestors(of: path))
        }
        try await flush()
        try await store.setFileStamps(repo: repoID, freshStamps, removing: gone)
        if goConstants != storedGoConstants, let data = try? JSONEncoder().encode(goConstants) {
            try await store.setMeta("go-constants:" + repoID, String(decoding: data, as: UTF8.self))
        }

        // Directories: new or changed ones get a fresh `updated` (so Claude looks again);
        // directories without files any more go. Nothing to do when no file came, went or changed.
        if try await store.node(repoID).map({ $0.name != repoNode.name || $0.qualified != repoNode.qualified || $0.url != repoNode.url }) ?? true {
            try await store.upsert([repoNode])
        }
        if !(sameFiles && changed.isEmpty && report.removed == 0) {
            let liveDirectories = Set(files.filter { CodeParser.language(of: $0) != nil }.flatMap(Self.ancestors))
            let existingDirectories = try await store.nodes(kind: "directory", repo: repoID, limit: 100_000)
            for directory in existingDirectories where !liveDirectories.contains(directory.path) {
                try await store.removeNode(directory.id)
            }
            let existingPaths = Set(existingDirectories.map(\.path))
            var directoryNodes: [KnowledgeNode] = []
            var directoryEdges: [KnowledgeEdge] = []
            for path in liveDirectories where touchedDirectories.contains(path) || !existingPaths.contains(path) {
                directoryNodes.append(KnowledgeNode(id: directoryID(path), kind: "directory", name: (path as NSString).lastPathComponent,
                                                    qualified: path, repo: repoID, path: path, source: "code"))
                let parent = (path as NSString).deletingLastPathComponent
                directoryEdges.append(KnowledgeEdge(src: parent.isEmpty ? repoID : directoryID(parent), dst: directoryID(path), kind: "contains", source: "code"))
            }
            try await store.upsert(directoryNodes)
            try await store.upsert(directoryEdges)
        }

        // Phase 2: calls, resolved by name with a confidence (same file, imported file, same
        // directory, unique in the repository, ambiguous). The changed files' symbols are resolved,
        // and so is every symbol elsewhere that calls a name a changed file defines or dropped, so
        // edges never point at what was renamed or moved.
        // Nothing changed and no name went: every call edge is as it was.
        if !changed.isEmpty || !touchedNames.isEmpty {
            for file in changed {
                try await store.replaceSymbolCalls(repo: repoID, path: root.path + "/" + file.path, file.symbols.map { ($0.id, $0.calls) })
                touchedNames.formUnion(file.symbols.map(\.name))
            }
            let index = CallIndex(try await store.symbolIndex(repo: repoID), root: root.path)
            let imports = try await store.importTargets(repo: repoID)
            // Resolved and written in slices, so the call edges of the whole repository are never
            // held at once.
            var resolved = Set<String>()
            func writeCalls(_ callers: [(id: String, names: [String])]) async throws {
                // Thousands of callers make many short-lived strings: drained per slice.
                let edges = autoreleasepool {
                    callers.flatMap { Self.resolveCalls(from: $0.id, names: $0.names, index: index, imports: imports, root: root.path) }
                }
                try await store.replaceCallEdges(from: Set(callers.map(\.id)), edges)
            }
            var slice: [(id: String, names: [String])] = []
            // Backwards, so a symbol id that appears twice (overloads) keeps its last definition's
            // calls, as before.
            for file in changed.reversed() {
                for symbol in file.symbols.reversed() where resolved.insert(symbol.id).inserted {
                    slice.append((symbol.id, symbol.calls))
                    if slice.count >= 2_000 {
                        try await writeCalls(slice)
                        slice.removeAll(keepingCapacity: true)
                    }
                }
            }
            if !touchedNames.isEmpty {
                for (id, names) in try await store.symbolCalls(repo: repoID, calling: touchedNames) where resolved.insert(id).inserted {
                    slice.append((id, names))
                    if slice.count >= 2_000 {
                        try await writeCalls(slice)
                        slice.removeAll(keepingCapacity: true)
                    }
                }
            }
            try await writeCalls(slice)
            slice = []
            resolved = []
            // Inheritance: a changed type's supertypes and protocols, resolved to types of the repository.
            var inheritEdges: [KnowledgeEdge] = []
            for file in changed {
                for symbol in file.symbols where !symbol.inherits.isEmpty {
                    inheritEdges += Self.inheritEdges(from: symbol.id, path: file.path, names: symbol.inherits, index: index, root: root.path)
                }
            }
            // Types in unchanged files that extended a symbol of a replaced file: replacing it dropped
            // their edge when the symbol moved or went, and their own file won't be parsed again.
            for (id, name) in inheritors {
                let path = Self.path(ofSymbol: id, root: root.path)
                guard current.contains(path), !parsedPaths.contains(path) else { continue }
                inheritEdges += Self.inheritEdges(from: id, path: path, names: [name], index: index, root: root.path)
            }
            inheritors = []
            changed = []
            try await store.upsert(inheritEdges)
        }
        if !callsStored { try await store.setMeta("calls-v2:" + repoID, "1") }

        // What extractors found that needs the whole repository: handlers, run folders, …
        report.extractTime = timings.values.reduce(.zero, +)
        // Mentions in tickets and notes are matched against the code: they're read again after it changes.
        if report.parsed > 0 || report.removed > 0 { try await store.setMeta("code-revision", UUID().uuidString) }
        if report.parsed > 0 || report.removed > 0 || !extractStored {
            report.linkTime = try await ContinuousClock().measure {
                try await ExtractionLinks.link(repo: repoID, store: store, sharedKinds: extractors.flatMap(\.sharedKinds))
                try await ServiceLinks.link(store: store, sharedKinds: extractors.flatMap(\.sharedKinds))
            }
            let each = timings.sorted { $0.key < $1.key }.map { "\($0.key) \(Self.milliseconds($0.value))" }.joined(separator: ", ")
            DashLog.info("Indexed \(root.lastPathComponent): \(report.parsed) of \(report.files) files parsed; extractors \(Self.milliseconds(report.extractTime))"
                         + (each.isEmpty ? "" : " (\(each))") + ", links \(Self.milliseconds(report.linkTime))", category: "knowledge")
        }
        if !extractStored { try await store.setMeta(CodeExtractors.version + ":" + repoID, "1") }
        if marked { try await store.run("DELETE FROM meta WHERE key = ?1", [indexingKey]) }

        if !sameFiles { try await indexTests(files) }
        if readHistory { report.history = try await indexHistory() }
        if !sameFiles { try await store.setMeta("files:" + repoID, listing) }
        try await store.setMeta("indexed:" + repoID, ISO8601DateFormatter().string(from: .now))
        return report
    }

    /// When a file last changed (to the nanosecond) and its size: equal stamps mean the file
    /// wasn't touched, so it isn't read and hashed again.
    static func stamp(_ url: URL) -> String? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)-\(info.st_size)"
    }

    /// Files whose graph depends on other files that changed, beyond their own text: Go files of a
    /// package whose constants changed, and the Go files importing it; and when files came or went
    /// (`sameFiles` false), manifests, tsconfig and CI workflows (they name the repository's paths),
    /// files with relative imports that didn't resolve to a file and files importing one that's gone
    /// (`util.js` renamed `util.ts` is still `./util`).
    func dependents(of constantDirectories: Set<String>, gone: [String], files: [String], sameFiles: Bool) async throws -> Set<String> {
        guard !constantDirectories.isEmpty || !sameFiles else { return [] }
        var result = Set<String>()
        for path in files where path.hasSuffix(".go") && !path.hasSuffix("_test.go") && constantDirectories.contains(Self.directory(of: path)) {
            result.insert(path)
        }
        let imports = try await store.importTargets(repo: repoID)
        let packages = Set(constantDirectories.map { $0.isEmpty ? repoID : directoryID($0) })
        // Their edges go with the nodes: read here, before those are removed.
        let folders = Set(files.flatMap(Self.ancestors))
        let removed = Set(gone.map(fileID)).union(Set(gone.flatMap(Self.ancestors)).subtracting(folders).map(directoryID))
        let filePrefix = "file:" + root.path + "/"
        for (file, targets) in imports where file.hasPrefix(filePrefix) {
            let path = String(file.dropFirst(filePrefix.count))
            if path.hasSuffix(".go") && !targets.isDisjoint(with: packages) { result.insert(path) }
            if !sameFiles && targets.contains(where: Self.isUnresolvedRelative) { result.insert(path) }
            if !targets.isDisjoint(with: removed) { result.insert(path) }
        }
        if !sameFiles {
            for path in files {
                let name = (path as NSString).lastPathComponent
                if name == "package.json" || (name.hasPrefix("tsconfig") && name.hasSuffix(".json")) || CIExtractor.system(path) != nil { result.insert(path) }
            }
        }
        return result
    }

    /// A package node standing for a relative import that matched no file ("pkg:typescript:./util").
    static func isUnresolvedRelative(_ target: String) -> Bool {
        guard target.hasPrefix("pkg:") else { return false }
        let rest = target.dropFirst(4)
        guard let colon = rest.firstIndex(of: ":") else { return false }
        let language = rest[..<colon], name = rest[rest.index(after: colon)...]
        if ["typescript", "javascript", "vue"].contains(language) { return name.hasPrefix(".") }
        if ["markdown", "terraform", "makefile"].contains(language) { return !name.hasPrefix("/") && !name.hasPrefix("#") && !name.contains(":") }
        return false
    }

    /// A hash of what a package's other files read from a Go file, nil when it's nothing: the string
    /// constants it declares, and all of a file using goji, which may mount the routes another lists.
    static func constantsHash(_ text: String) -> String? {
        var shared = SourceScan.goConstants(text).sorted { $0.key < $1.key }.map { $0.key + "=" + $0.value }
        if text.contains("\"goji.io") { shared.append(KnowledgeAnalysis.stableHash(text)) }
        return shared.isEmpty ? nil : KnowledgeAnalysis.stableHash(shared.joined(separator: "\n"))
    }

    /// `inherits` edges from a type to the repository's types named as its supertypes: those in its
    /// own file first, else the name's types when there are at most two.
    static func inheritEdges(from id: String, path: String, names: [String], index: CallIndex, root: String) -> [KnowledgeEdge] {
        var edges: [KnowledgeEdge] = []
        for name in names {
            let targets = (index[name] ?? []).filter { $0 != id && !$0.contains("#" + name + ".") }
            let sameFile = targets.filter { Self.path(ofSymbol: $0, root: root) == path }
            let chosen = !sameFile.isEmpty ? sameFile : targets.count <= 2 ? targets : []
            for target in chosen { edges.append(KnowledgeEdge(src: id, dst: target, kind: "inherits", weight: 1 / Double(chosen.count), source: "code")) }
        }
        return edges
    }

    static func milliseconds(_ duration: Duration) -> String {
        "\(Int((Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18) * 1000)) ms"
    }

    /// The path of a symbol id "sym:<root>/<path>#<qualified>".
    static func path(ofSymbol id: String, root: String) -> String {
        let body = id.dropFirst(("sym:" + root + "/").count)
        return String(body.prefix { $0 != "#" })
    }

    /// Call edges from one symbol, weighted by how sure the match is: 0.95 same file, 0.85 a file or
    /// package the caller imports, 0.7 same directory (≤3 candidates), 0.6 the only one in the
    /// repository, 0.3 split between up to three; more candidates make no edge.
    static func resolveCalls(from id: String, names: [String], index: [String: [String]], imports: [String: Set<String>], root: String) -> [KnowledgeEdge] {
        resolveCalls(from: id, names: names, index: CallIndex(index, root: root), imports: imports, root: root)
    }

    /// The same with the names already grouped (`CallIndex`): the caller's file, imports and
    /// folder are looked up rather than every symbol of the name compared.
    static func resolveCalls(from id: String, names: [String], index: CallIndex, imports: [String: Set<String>], root: String) -> [KnowledgeEdge] {
        let path = Self.path(ofSymbol: id, root: root)
        let directory = Self.directory(of: path)
        let imported = imports["file:" + root + "/" + path] ?? []
        let filePrefix = "file:" + root + "/", directoryPrefix = "dir:" + root + "/"
        var edges: [KnowledgeEdge] = []
        for name in Set(names) {
            guard let symbols = index.names[name] else { continue }
            func others(_ ids: [String]?) -> [String] { (ids ?? []).filter { $0 != id } }
            let count = symbols.ids.count - (symbols.ids.contains(id) ? 1 : 0)
            guard count > 0 else { continue }
            let sameFile = others(symbols.byFile[path])
            var viaImport = Set<String>()
            for target in imported {
                if target.hasPrefix(filePrefix) {
                    viaImport.formUnion(others(symbols.byFile[String(target.dropFirst(filePrefix.count))]))
                } else if target.hasPrefix(directoryPrefix) {
                    viaImport.formUnion(others(symbols.byDirectory[String(target.dropFirst(directoryPrefix.count))]))
                }
            }
            let sameDirectory = others(symbols.byDirectory[directory])
            let (targets, confidence): ([String], Double) =
                !sameFile.isEmpty ? (sameFile, 0.95)
                : !viaImport.isEmpty && viaImport.count <= 3 ? (Array(viaImport), 0.85)
                : !sameDirectory.isEmpty && sameDirectory.count <= 3 ? (sameDirectory, 0.7)
                : count == 1 ? (others(symbols.ids), 0.6)
                : count <= 3 ? (others(symbols.ids), 0.3)
                : ([], 0)
            for target in targets {
                edges.append(KnowledgeEdge(src: id, dst: target, kind: "calls", weight: targets.count == 1 ? confidence : confidence / Double(targets.count), source: "code"))
            }
        }
        return edges
    }

    /// "a/b/c.go" → "a/b"; "c.go" → "".
    static func directory(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    /// Environment variables the file reads or sets, and, for a decision record, a `decision`
    /// node `about` the files it names. Replaced with the file, like its symbols.
    func configAndDecisions(_ text: String, path: String, language: String, files: [String]) -> (nodes: [KnowledgeNode], edges: [KnowledgeEdge]) {
        var nodes: [KnowledgeNode] = [], edges: [KnowledgeEdge] = []
        let file = fileID(path)
        let reads = CodeParser.structured.contains(language) ? [] : KnowledgeAnalysis.environmentReads(text)
        let sets = ["yaml", "toml", "terraform", "makefile"].contains(language) || (path as NSString).lastPathComponent.hasPrefix(".env")
            ? KnowledgeAnalysis.environmentSets(text, path: path) : []
        for name in reads.union(sets) { nodes.append(KnowledgeNode(id: "env:" + name, kind: "env", name: name, qualified: name, source: "code")) }
        for name in reads { edges.append(KnowledgeEdge(src: file, dst: "env:" + name, kind: "reads_env", source: "code")) }
        for name in sets { edges.append(KnowledgeEdge(src: file, dst: "env:" + name, kind: "sets_env", source: "code")) }
        if language == "markdown", KnowledgeAnalysis.isDecision(path: path, text: text) {
            // Its title and text go through secret masking, like other documents.
            let text = Sanitizer.clean(text)
            let record = KnowledgeAnalysis.decision(text)
            let id = "decision:" + root.path + "/" + path
            nodes.append(KnowledgeNode(id: id, kind: "decision", name: record.title, qualified: record.title, repo: repoID, path: path,
                                       signature: [record.status, record.date].filter { !$0.isEmpty }.joined(separator: " · "),
                                       summary: String(text.prefix(600)), source: "code"))
            edges.append(KnowledgeEdge(src: id, dst: file, kind: "documented_in", source: "code"))
            for mention in record.mentions {
                if let match = files.first(where: { $0 == mention || $0.hasSuffix("/" + mention) }) {
                    edges.append(KnowledgeEdge(src: id, dst: fileID(match), kind: "about", source: "code"))
                } else if files.contains(where: { $0.hasPrefix(mention.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/") }) {
                    edges.append(KnowledgeEdge(src: id, dst: directoryID(mention.trimmingCharacters(in: CharacterSet(charactersIn: "/"))), kind: "about", source: "code"))
                }
            }
        }
        return (nodes, edges)
    }

    // MARK: Nodes for one file

    func fileID(_ path: String) -> String { "file:" + root.path + "/" + path }
    func directoryID(_ path: String) -> String { "dir:" + root.path + "/" + path }

    private func graph(for path: String, parsed: ParsedFile, hash: String, goModule: String?, paths: (files: Set<String>, directories: Set<String>))
        -> (nodes: [KnowledgeNode], edges: [KnowledgeEdge], symbolIDs: [String]) {
        let file = fileID(path)
        let directory = (path as NSString).deletingLastPathComponent
        var nodes = [KnowledgeNode(id: file, kind: "file", name: (path as NSString).lastPathComponent, qualified: path, repo: repoID,
                                   path: path, language: parsed.language, hash: hash, source: "code")]
        var edges = [KnowledgeEdge(src: directory.isEmpty ? repoID : directoryID(directory), dst: file, kind: "contains", source: "code")]
        var used = Set<String>()
        var symbolIDs: [String] = []
        let base = "sym:" + root.path + "/" + path + "#"
        for symbol in parsed.symbols {
            let qualified = symbol.container.isEmpty ? symbol.name : "\(symbol.container).\(symbol.name)"
            var id = base + qualified
            if !used.insert(id).inserted { id += "@\(symbol.line)" }
            symbolIDs.append(id)
            nodes.append(KnowledgeNode(id: id, kind: "symbol", name: symbol.name, qualified: qualified, repo: repoID, path: path,
                                       line: symbol.line, endLine: symbol.endLine, language: symbol.kind, signature: symbol.signature, source: "code"))
            // Members hang off their type when it's declared in the same file.
            let owner = symbol.container.isEmpty ? nil : nodes.first { $0.kind == "symbol" && $0.qualified == symbol.container }
            edges.append(KnowledgeEdge(src: owner?.id ?? file, dst: id, kind: "defines", source: "code"))
        }
        for name in parsed.imports {
            if let target = resolveImport(name, from: directory, language: parsed.language, goModule: goModule, paths: paths) {
                edges.append(KnowledgeEdge(src: file, dst: target, kind: "imports", source: "code"))
            } else {
                let package = "pkg:\(parsed.language):\(name)"
                nodes.append(KnowledgeNode(id: package, kind: "package", name: name, qualified: name, language: parsed.language, source: "code"))
                edges.append(KnowledgeEdge(src: file, dst: package, kind: "imports", source: "code"))
            }
        }
        return (nodes, edges, symbolIDs)
    }

    /// Imports that point inside the repository: relative JS/TS paths, and Go packages under
    /// the module in go.mod.
    private func resolveImport(_ name: String, from directory: String, language: String, goModule: String?,
                               paths: (files: Set<String>, directories: Set<String>)) -> String? {
        if language == "go", let goModule, name == goModule || name.hasPrefix(goModule + "/") {
            let path = String(name.dropFirst(goModule.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return path.isEmpty ? repoID : directoryID(path)
        }
        // Relative paths: Markdown links, Terraform module sources, Makefile includes.
        if ["markdown", "terraform", "makefile"].contains(language), !name.hasPrefix("/"), !name.contains("://") {
            guard let joined = SourceScan.join(directory, name.removingPercentEncoding ?? name) else { return nil }
            if paths.files.contains(joined) { return fileID(joined) }
            return paths.directories.contains(joined) ? directoryID(joined) : nil
        }
        if ["typescript", "javascript", "vue"].contains(language), name.hasPrefix(".") {
            guard let joined = SourceScan.join(directory, name) else { return nil }
            let index = joined.isEmpty ? "index." : joined + "/index."
            let candidates = [joined] + ["ts", "tsx", "js", "jsx", "mjs", "vue"].flatMap { [joined + "." + $0, index + $0] }
            if let match = candidates.first(where: paths.files.contains) { return fileID(match) }
        }
        return nil
    }

    // MARK: Tests

    /// Links each test file to the file it tests, by naming convention: Go `x_test.go`, Swift and
    /// Kotlin/Java `FooTests`/`FooTest`, TypeScript/JavaScript `x.test.ts`/`x.spec.ts` (also under
    /// `__tests__`), Python `test_x.py`/`x_test.py`.
    func indexTests(_ files: [String]) async throws {
        let edges = Self.testLinks(files).map { KnowledgeEdge(src: fileID($0.test), dst: fileID($0.subject), kind: "tests", source: "code-tests") }
        try await store.removeEdges(source: "code-tests", repo: repoID)
        try await store.upsert(edges)
    }

    nonisolated static func testLinks(_ files: [String]) -> [(test: String, subject: String)] {
        let present = Set(files)
        // Basename (without extension) → paths, for languages that name tests after a type.
        var byBase: [String: [String]] = [:]
        for path in files { byBase[((path as NSString).lastPathComponent as NSString).deletingPathExtension, default: []].append(path) }
        func sameFolder(_ path: String, _ name: String) -> String {
            let folder = (path as NSString).deletingLastPathComponent
            return folder.isEmpty ? name : folder + "/" + name
        }
        var links: [(String, String)] = []
        for path in files {
            let file = (path as NSString).lastPathComponent
            let ext = (file as NSString).pathExtension
            let base = (file as NSString).deletingPathExtension
            var candidates: [String] = []
            switch ext {
            case "go" where base.hasSuffix("_test"):
                candidates = [sameFolder(path, String(base.dropLast(5)) + ".go")]
            case "py" where base.hasPrefix("test_") || base.hasSuffix("_test"):
                let subject = base.hasPrefix("test_") ? String(base.dropFirst(5)) : String(base.dropLast(5))
                candidates = [sameFolder(path, subject + ".py")] + (byBase[subject] ?? []).filter { $0.hasSuffix(".py") }
            case "ts", "tsx", "js", "jsx", "mts", "mjs":
                for marker in [".test", ".spec"] where base.hasSuffix(marker) {
                    let subject = String(base.dropLast(marker.count))
                    let folder = (path as NSString).deletingLastPathComponent
                    let parent = (folder as NSString).lastPathComponent == "__tests__" ? (folder as NSString).deletingLastPathComponent : folder
                    for subjectExt in [ext, "ts", "tsx", "js", "jsx"] {
                        candidates.append(sameFolder(path, subject + "." + subjectExt))
                        candidates.append(parent.isEmpty ? subject + "." + subjectExt : parent + "/" + subject + "." + subjectExt)
                    }
                }
            case "swift", "kt", "java":
                for suffix in ["Tests", "Test", "Spec"] where base.hasSuffix(suffix) && base.count > suffix.count {
                    let subject = String(base.dropLast(suffix.count))
                    let matches = (byBase[subject] ?? []).filter { ($0 as NSString).pathExtension == ext }
                    // Only an unambiguous match: one file of that name.
                    if matches.count == 1 { candidates.append(matches[0]) }
                }
            default:
                break
            }
            if let subject = candidates.first(where: { present.contains($0) && $0 != path }) { links.append((path, subject)) }
        }
        return links
    }

    // MARK: Git history

    /// Who changes which files, which files change together, and which tickets (keys in commit
    /// subjects) touched them, over the last `historyDays`.
    /// Who changed which files, files changed together and tickets named in commits, from the
    /// last `historyDays` days; read again only for a new commit or a new day. True when read.
    @discardableResult
    func indexHistory() async throws -> Bool {
        let head = (Self.git(root, ["rev-parse", "HEAD"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let state = head + " " + ISO8601DateFormatter.string(from: .now, timeZone: .current, formatOptions: [.withFullDate])
        guard try await store.meta("history:" + repoID) != state else { return false }
        guard let log = Self.git(root, ["log", "--since=\(historyDays).days", "--no-merges", "-n", "3000",
                                        "--format=%x1e%an%x1f%ae%x1f%s", "--name-only"]) else { return false }
        let indexed = try await store.fileHashes(repo: repoID)
        var authored: [String: [String: Int]] = [:]
        var names: [String: String] = [:]
        var together: [String: Int] = [:]
        var touched: [String: [String: Int]] = [:]
        for commit in log.split(separator: "\u{1e}") {
            let lines = commit.split(separator: "\n", omittingEmptySubsequences: true)
            guard let header = lines.first else { continue }
            let fields = header.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else { continue }
            let person = "person:" + fields[1].lowercased()
            names[person] = fields[0]
            let paths = lines.dropFirst().map(String.init).filter { indexed[$0] != nil }
            for path in paths { authored[person, default: [:]][path, default: 0] += 1 }
            for key in KnowledgeLinker.ticketKeys(in: fields[2]) {
                for path in paths { touched["ticket:" + key, default: [:]][path, default: 0] += 1 }
            }
            if paths.count >= 2 && paths.count <= 20 {
                let sorted = paths.sorted()
                for i in sorted.indices { for j in sorted.indices where j > i { together[sorted[i] + "\n" + sorted[j], default: 0] += 1 } }
            }
        }
        try await store.removeEdges(source: "git", repo: repoID)
        try await store.ensure(names.map { KnowledgeNode(id: $0.key, kind: "person", name: $0.value, qualified: String($0.key.dropFirst(7)), source: "git") })
        try await store.ensure(touched.keys.map { KnowledgeNode(id: $0, kind: "ticket", name: String($0.dropFirst(7)), qualified: String($0.dropFirst(7)), source: "git") })
        var edges: [KnowledgeEdge] = []
        for (person, files) in authored {
            for (path, count) in files { edges.append(KnowledgeEdge(src: person, dst: fileID(path), kind: "authored", weight: Double(count), source: "git")) }
        }
        for (pair, count) in together where count >= 3 {
            let paths = pair.split(separator: "\n").map(String.init)
            edges.append(KnowledgeEdge(src: fileID(paths[0]), dst: fileID(paths[1]), kind: "changes_with", weight: Double(count), source: "git"))
        }
        for (ticket, files) in touched {
            for (path, count) in files { edges.append(KnowledgeEdge(src: ticket, dst: fileID(path), kind: "touches", weight: Double(count), source: "git")) }
        }
        try await store.upsert(edges)
        try await store.setMeta("history:" + repoID, state)
        return true
    }

    // MARK: Files and git

    /// Tracked and untracked-but-not-ignored files (git), or a plain walk outside git.
    func listFiles() -> [String] {
        let listed = Self.git(root, ["ls-files", "-co", "--exclude-standard"])?
            .split(separator: "\n").map(String.init)
        let all = listed ?? walk()
        return all.filter { path in
            CodeParser.language(of: path) != nil
                && !path.split(separator: "/").dropLast().contains { Self.skippedDirectories.contains(String($0)) }
        }.sorted()
    }

    private func walk() -> [String] {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                              options: [.skipsHiddenFiles]) else { return [] }
        var result: [String] = []
        let prefix = root.standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            if Self.skippedDirectories.contains(url.lastPathComponent) { enumerator.skipDescendants(); continue }
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                result.append(String(url.standardizedFileURL.path.dropFirst(prefix.count)))
            }
        }
        return result
    }

    static func ancestors(of path: String) -> [String] {
        var result: [String] = []
        var current = (path as NSString).deletingLastPathComponent
        while !current.isEmpty {
            result.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        return result
    }

    /// "owner/name" from the origin remote (GitHub, GitLab, SSH or HTTPS).
    static func remoteSlug(_ root: URL) -> String? {
        remote(root)?.slug
    }

    /// The origin remote's host and "owner/name".
    static func remote(_ root: URL) -> (host: String?, slug: String)? {
        guard let remote = git(root, ["config", "--get", "remote.origin.url"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              var parsed = parseRemote(remote) else { return nil }
        // An SSH alias from ~/.ssh/config ("git@github-work:org/app") isn't a web host: use the
        // host it stands for (`ssh -G` reads the config, nothing is contacted), else github.com,
        // where such aliases nearly always point.
        if let host = parsed.host, isAlias(host) {
            parsed.host = sshHostName(sshConfig(host)) ?? "github.com"
        }
        return parsed
    }

    /// A host without a dot (other than localhost) is a name from the SSH config, not a domain.
    static func isAlias(_ host: String) -> Bool { !host.contains(".") && host != "localhost" }

    /// The `hostname` line of `ssh -G <alias>`, when it names a real domain.
    static func sshHostName(_ config: String?) -> String? {
        let line = config?.split(separator: "\n").first { $0.lowercased().hasPrefix("hostname ") }
        let host = line.map { String($0.dropFirst("hostname ".count)).trimmingCharacters(in: .whitespaces) }
        return host.flatMap { isAlias($0) ? nil : $0 }
    }

    /// What `ssh -G` resolves for a host (the config only; no connection is made).
    static func sshConfig(_ host: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "--", host]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }

    /// "git@gitlab.com:group/app.git", "ssh://git@host:2222/owner/name", "https://user@host/owner/name.git"
    /// → the host (no user, no port) and the path. A local path has no host.
    static func parseRemote(_ remote: String) -> (host: String?, slug: String)? {
        var path = remote
        var host: String?
        if let range = path.range(of: "://") {
            let rest = String(path[range.upperBound...])
            host = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
            path = rest.split(separator: "/", maxSplits: 1).dropFirst().joined()
        } else if let colon = path.firstIndex(of: ":") {
            host = String(path[..<colon])
            path = String(path[path.index(after: colon)...])
        }
        host = host.map { String($0.split(separator: "@").last ?? "").split(separator: ":").first.map(String.init) ?? "" }
        if host?.isEmpty == true || host?.contains("/") == true { host = nil }
        if path.hasSuffix(".git") { path.removeLast(4) }
        return path.isEmpty ? nil : (host, path)
    }

    static func goModule(_ root: URL) -> String? {
        guard let text = try? String(contentsOf: root.appending(path: "go.mod"), encoding: .utf8) else { return nil }
        return CodeParser.firstMatch(#"(?m)^module\s+(\S+)"#, in: text)
    }

    static func git(_ root: URL, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }
}

/// Each name's symbols grouped by file and by folder, built once per pass: resolving a call looks
/// up the caller's own file, its imports and its folder instead of comparing every symbol of the
/// name (a common name has hundreds in a large repository).
struct CallIndex: Sendable {
    struct Symbols: Sendable {
        var ids: [String] = []
        var byFile: [String: [String]] = [:]
        var byDirectory: [String: [String]] = [:]
    }

    var names: [String: Symbols] = [:]

    init(_ index: [String: [String]], root: String) {
        for (name, ids) in index {
            var symbols = Symbols(ids: ids)
            for id in ids {
                let file = CodeIndexer.path(ofSymbol: id, root: root)
                symbols.byFile[file, default: []].append(id)
                symbols.byDirectory[CodeIndexer.directory(of: file), default: []].append(id)
            }
            names[name] = symbols
        }
    }

    /// Every symbol of the name.
    subscript(name: String) -> [String]? { names[name]?.ids }
}
