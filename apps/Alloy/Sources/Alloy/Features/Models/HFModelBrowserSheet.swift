import SwiftUI

nonisolated struct HFSearchModel: Identifiable, Sendable, Equatable {
    var id: String { repoID }
    var repoID: String
    var downloads: Int
    var likes: Int
    var sizeBytes: Int64
    var sizeFormatted: String
    var paramsFormatted: String?

    init(json: JSONValue) {
        repoID = json["repo_id"]?.string ?? json["id"]?.string ?? json["name"]?.string ?? ""
        downloads = json["downloads"]?.int ?? 0
        likes = json["likes"]?.int ?? 0
        sizeBytes = json["size"]?.int64 ?? json["size_bytes"]?.int64 ?? 0
        sizeFormatted = json["size_formatted"]?.string ?? (sizeBytes > 0 ? Fmt.bytes(sizeBytes) : "")
        paramsFormatted = json["params_formatted"]?.string
    }
}

nonisolated struct HFDownloadTask: Identifiable, Sendable, Equatable {
    var id: String
    var repoID: String
    var status: String
    var progress: Double
    var error: String?

    init(json: JSONValue) {
        id = json["task_id"]?.string ?? json["id"]?.string ?? UUID().uuidString
        repoID = json["repo_id"]?.string ?? json["model_id"]?.string ?? ""
        status = json["status"]?.string ?? "unknown"
        progress = json["progress"]?.double ?? 0
        error = json["error"]?.string
    }

    var isFailed: Bool { status.lowercased() == "failed" || error != nil }
    var isActive: Bool { !isFailed && ["pending", "downloading", "running", "queued"].contains(status.lowercased()) }
}

/// Pure fit calculator (unit-tested in AlloyTests).
nonisolated enum HFFitCalculator {
    struct Estimate: Equatable, Sendable {
        enum Band: Equatable, Sendable { case unknown, comfortable, tight, nearLimit, overLimit }
        let band: Band
        let label: String
        let ratio: Double
        let estimatedRAMBytes: Int64
        let usesPLE: Bool
    }

    static func estimate(repoID: String, sizeBytes: Int64, limitBytes: Int64) -> Estimate {
        guard sizeBytes > 0, limitBytes > 0 else {
            return Estimate(band: .unknown, label: "Fit unknown", ratio: 0, estimatedRAMBytes: 0, usesPLE: false)
        }
        let low = repoID.lowercased()
        let pleCapable = low.contains("qwen4") || low.contains("qwen-4")
        let usePLE = pleCapable && Double(sizeBytes) > Double(limitBytes) * 0.78
        let estRAM = usePLE ? Int64(Double(sizeBytes) * 0.62) : sizeBytes
        let ratio = Double(estRAM) / Double(limitBytes)

        if ratio <= 0.72 {
            return Estimate(band: .comfortable, label: usePLE ? "Comfortable · PLE" : "Comfortable", ratio: ratio, estimatedRAMBytes: estRAM, usesPLE: usePLE)
        }
        if ratio <= 0.94 {
            return Estimate(band: .tight, label: usePLE ? "Tight · PLE" : "Tight", ratio: ratio, estimatedRAMBytes: estRAM, usesPLE: usePLE)
        }
        if ratio <= 1.0 {
            return Estimate(band: .nearLimit, label: "Near limit", ratio: ratio, estimatedRAMBytes: estRAM, usesPLE: usePLE)
        }
        return Estimate(band: .overLimit, label: "Over limit", ratio: ratio, estimatedRAMBytes: estRAM, usesPLE: usePLE)
    }
}

/// LM Studio + Raycast Discover Modal: frameless search, filter capsules, quant emblems, per-row 96pt RAM-fit bar,
/// shared model library location + easy Trash deletion.
struct HFModelBrowserSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var searchFocused: Bool

    @State private var query = ""
    @State private var fitMyMac = true
    @State private var mlxOnly = true
    @State private var installedOnly = false
    @State private var sort = "trending"
    @State private var results: [HFSearchModel] = []
    @State private var tasks: [HFDownloadTask] = []
    @State private var isSearching = false
    @State private var searchGeneration = 0
    @State private var debounceTask: Task<Void, Never>?
    @State private var hoveredRepo: String?
    @State private var error: String?
    @State private var pollTask: Task<Void, Never>?
    @State private var startingDownloads: Set<String> = []
    @State private var isRefreshingLibrary = false
    @State private var libraryToasts = ToastCenter()

    private let fitColumnWidth: CGFloat = 172
    private let actionColumnWidth: CGFloat = 124

    private var hardwareLimitBytes: Int64 {
        let g = app.telemetry.guardBytes
        return g > 0 ? g : SystemSampler.metalCap
    }

    /// Resolves a Hugging Face `owner/repo` to its mounted local `ModelEntry` via manifest mapping + normalized slug.
    private func localModelMatch(for repoID: String) -> (entry: ModelEntry?, onDisk: Bool) {
        let lowRepo = repoID.lowercased()
        let basename = repoID.split(separator: "/").last.map { String($0).lowercased() } ?? lowRepo
        let normalizedBase = basename.replacingOccurrences(of: "-a3b-", with: "-")

        if let manifestEntry = app.bridgeInfo?.models.first(where: { $0.repo.lowercased() == lowRepo }) {
            if let serverEntry = app.telemetry.model(manifestEntry.slug) {
                return (serverEntry, true)
            }
            if manifestEntry.present {
                return (nil, true)
            }
        }
        if let serverEntry = app.telemetry.models.first(where: {
            let sid = $0.id.lowercased()
            return sid == basename || sid == normalizedBase || sid.replacingOccurrences(of: "-a3b-", with: "-") == normalizedBase
        }) {
            return (serverEntry, true)
        }
        return (nil, false)
    }

    var body: some View {
        let displayed = displayedResults

        VStack(alignment: .leading, spacing: 0) {
            // 1. Frameless Raycast-style Search Header
            HStack(spacing: Space.m) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Palette.accent)

                TextField(
                    "",
                    text: $query,
                    prompt: Text("Search Hugging Face MLX models or paste org/repo…").foregroundStyle(Palette.text2)
                )
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($searchFocused)
                .accessibilityIdentifier(AccessibilityID.hfSearchField)
                .onSubmit { runSearch() }
                .onChange(of: query) { _, next in
                    debounceTask?.cancel()
                    let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                    debounceTask = Task {
                        try? await Task.sleep(for: .milliseconds(280))
                        guard !Task.isCancelled else { return }
                        if trimmed.isEmpty { loadRecommended() } else { runSearch() }
                    }
                }

                if isSearching {
                    ProgressView().controlSize(.small)
                } else if !query.isEmpty {
                    Button { query = ""; loadRecommended() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.text2)
                    }
                    .buttonStyle(.plain)
                }

                Button("Done") { dismiss() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .keyboardShortcut(.escape, modifiers: [])
                    .accessibilityIdentifier(AccessibilityID.hfDoneButton)
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.l)

            Hairline()

            // 2. Interactive Filter Capsules + Sort + Shared Library Folder Path
            HStack(spacing: Space.s) {
                ToggleChip(title: "Hide over-limit models", isOn: $fitMyMac)
                    .accessibilityIdentifier(AccessibilityID.hfFilterFitsMac)
                    .help("Hide models whose estimated RAM exceeds the \(Fmt.gibString(hardwareLimitBytes, decimals: 0)) GiB memory budget (unknown sizes remain visible)")
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ToggleChip(title: "MLX", isOn: $mlxOnly)
                        .accessibilityIdentifier(AccessibilityID.hfFilterMlx)
                        .onChange(of: mlxOnly) { _, _ in runSearch() }
                }
                ToggleChip(title: "Installed", isOn: $installedOnly)
                    .accessibilityIdentifier(AccessibilityID.hfFilterInstalled)

                if hardwareLimitBytes > 0 {
                    Text("· \(Fmt.gibString(hardwareLimitBytes, decimals: 0)) GiB budget")
                        .font(Typo.monoCaption.monospacedDigit())
                        .foregroundStyle(Palette.text3)
                }

                Spacer()

                Picker("Sort", selection: $sort) {
                    Text("Trending").tag("trending")
                    Text("Downloads").tag("downloads")
                    Text("Smallest").tag("smallest")
                    Text("Largest").tag("largest")
                }
                .labelsHidden()
                .frame(width: 118)
                .controlSize(.small)
                .onChange(of: sort) { _, _ in if !query.isEmpty { runSearch() } }
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            .background(Palette.surface.opacity(0.6))

            Hairline()

            if let error {
                StatusLine(kind: .bad, text: error)
                    .padding(.horizontal, Space.xl)
                    .padding(.top, Space.s)
            }

            // 3. Aligned Results List with Shimmer Skeletons & Per-Row 96pt RAM-Fit Bar
            if isSearching && displayed.isEmpty {
                VStack(spacing: Space.s) {
                    ForEach(0..<4, id: \.self) { _ in
                        HStack(spacing: Space.m) {
                            RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Palette.fill).frame(width: 34, height: 34)
                            VStack(alignment: .leading, spacing: 6) {
                                RoundedRectangle(cornerRadius: 4).fill(Palette.fill).frame(width: 240, height: 12)
                                RoundedRectangle(cornerRadius: 4).fill(Palette.fill.opacity(0.7)).frame(width: 160, height: 9)
                            }
                            Spacer()
                            RoundedRectangle(cornerRadius: 4).fill(Palette.fill).frame(width: 96, height: 8)
                                .frame(width: fitColumnWidth, alignment: .leading)
                            RoundedRectangle(cornerRadius: 6).fill(Palette.fill).frame(width: 84, height: 26)
                                .frame(width: actionColumnWidth, alignment: .trailing)
                        }
                        .padding(.horizontal, Space.m)
                        .padding(.vertical, Space.m)
                    }
                    Spacer()
                }
                .padding(.horizontal, Space.l)
                .padding(.top, Space.m)
                .frame(minHeight: 330, maxHeight: 380)
            } else if !isSearching && displayed.isEmpty {
                EmptyState(
                    symbol: "line.3.horizontal.decrease.circle",
                    title: "No matching models",
                    message: fitMyMac || installedOnly
                        ? "Active filters hid all results for this query. Clear filters to inspect larger or uninstalled checkpoints."
                        : "Try a broader model family or paste an exact Hugging Face org/repo."
                ) {
                    Button("Clear filters") { fitMyMac = false; mlxOnly = false; installedOnly = false }
                        .buttonStyle(AlloySecondaryButtonStyle())
                }
                .frame(minHeight: 330, maxHeight: 380)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(displayed.enumerated()), id: \.element.id) { idx, item in
                            discoverRow(item)
                            if idx < displayed.count - 1 { Hairline().padding(.horizontal, Space.m) }
                        }
                    }
                    .padding(.horizontal, Space.m)
                    .padding(.vertical, Space.s)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hoveredRepo)
                }
                .softTopScrollEdge()
                .softBottomScrollEdge()
                .frame(minHeight: 380, maxHeight: 470)
            }

            Hairline()

            // 4. Shared Model Library Storage Footer (with 1-click Reveal in Finder + Free Disk Space)
            HStack(spacing: Space.s) {
                Image(systemName: "folder.fill")
                    .font(.caption)
                    .foregroundStyle(Palette.text2)
                Text("Shared library:")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.text2)
                Text(app.modelsLibraryDir.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(Typo.monoCaption)
                    .foregroundStyle(Palette.text)
                if let free = app.modelsVolumeFreeBytes {
                    Text("· \(Fmt.bytes(free)) free")
                        .font(Typo.monoCaption.monospacedDigit())
                        .foregroundStyle(Palette.text2)
                }
                Spacer()
                Button {
                    app.revealInFinder(app.modelsLibraryDir)
                } label: {
                    Label("Open Folder", systemImage: "arrow.up.forward.square")
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, 10)
            .background(Palette.surface.opacity(0.8))
        }
        .background(Palette.cardFill)
        .frame(width: 820)
        .overlay { ToastOverlay(center: libraryToasts) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(AccessibilityID.hfSheet)
        .onAppear {
            searchFocused = true
            loadRecommended()
            startPollingTasks()
        }
        .onDisappear {
            debounceTask?.cancel()
            pollTask?.cancel()
        }
    }

    private func discoverRow(_ item: HFSearchModel) -> some View {
        let parts = item.repoID.split(separator: "/", maxSplits: 1)
        let owner = parts.count == 2 ? String(parts[0]) : ""
        let modelName = parts.count == 2 ? String(parts[1]) : item.repoID
        let match = localModelMatch(for: item.repoID)
        let task = tasks.last { $0.repoID.caseInsensitiveCompare(item.repoID) == .orderedSame }
        let fit = HFFitCalculator.estimate(repoID: item.repoID, sizeBytes: item.sizeBytes, limitBytes: hardwareLimitBytes)
        let fitTint = color(for: fit.band)
        let hovered = hoveredRepo == item.repoID

        return HStack(spacing: Space.m) {
            // Column 1: Model Name & Publisher Metadata
            VStack(alignment: .leading, spacing: 3) {
                Text(modelName)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                HStack(spacing: 6) {
                    if !owner.isEmpty {
                        Text(owner).font(Typo.monoCaption).foregroundStyle(Palette.text2)
                    }
                    if let p = item.paramsFormatted, !p.isEmpty {
                        Text("· \(p)").font(Typo.monoCaption).foregroundStyle(Palette.text2)
                    }
                    if item.downloads > 0 {
                        Text("· ↓ \(Fmt.grouped(item.downloads))").font(Typo.monoCaption.monospacedDigit()).foregroundStyle(Palette.text3)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Column 2: Visual 96×5pt RAM-Fit Bar + Honest Disk Caption
            VStack(alignment: .leading, spacing: 3) {
                if fit.band == .unknown {
                    GeometryReader { geo in
                        Path { p in
                            p.move(to: CGPoint(x: 0, y: 2.5))
                            p.addLine(to: CGPoint(x: geo.size.width, y: 2.5))
                        }
                        .stroke(Palette.text3.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                    }
                    .frame(width: 96, height: 5)
                    Text("Fit unknown").font(Typo.monoCaption).foregroundStyle(Palette.text3)
                } else {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Palette.fill)
                            Capsule().fill(fitTint)
                                .frame(width: max(4, geo.size.width * min(1.0, fit.ratio)))
                        }
                    }
                    .frame(width: 96, height: 5)

                    Text("~\(Fmt.gibString(fit.estimatedRAMBytes, decimals: 1)) GiB RAM · \(fit.label)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Palette.text2)
                        .fixedSize(horizontal: false, vertical: true)
                    if fit.usesPLE {
                        Text("\(Fmt.bytes(item.sizeBytes)) on disk")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Palette.text2)
                    }
                }
            }
            .frame(width: fitColumnWidth, alignment: .leading)

            VStack(alignment: .trailing, spacing: 4) {
                if let task, task.isActive {
                    HStack(spacing: 4) {
                        ProgressView(value: min(max(task.progress / 100.0, 0), 1)).frame(width: 48)
                        Text("\(Int(task.progress))%").font(Typo.monoCaption.monospacedDigit()).fixedSize()
                        Button("Cancel") { cancelDownload(task.id) }
                            .buttonStyle(.borderless).font(.caption).foregroundStyle(Palette.Status.bad)
                    }
                } else if let entry = match.entry {
                    Button("Show in Models") {
                        app.selectModel(entry.id, navigateToModels: true)
                        dismiss()
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .accessibilityIdentifier(AccessibilityID.hfRowAction(item.repoID))
                } else if match.onDisk {
                    Text("On disk · missing from library")
                        .font(.caption)
                        .foregroundStyle(Palette.text2)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(isRefreshingLibrary ? "Refreshing…" : "Refresh library") {
                        refreshLibrary(for: item.repoID)
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .disabled(isRefreshingLibrary)
                    .accessibilityIdentifier(AccessibilityID.hfRowAction(item.repoID))
                } else if let task, task.isFailed {
                    let message = task.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let summary = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Download failed"
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(Palette.Status.bad)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                        .help(message.isEmpty ? summary : message)
                    Button("Retry download") { startDownload(item.repoID, retrying: task) }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                        .disabled(startingDownloads.contains(item.repoID))
                        .accessibilityIdentifier(AccessibilityID.hfRowAction(item.repoID))
                } else {
                    Button {
                        startDownload(item.repoID)
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .disabled(startingDownloads.contains(item.repoID))
                    .accessibilityIdentifier(AccessibilityID.hfRowAction(item.repoID))
                }
            }
            .frame(width: actionColumnWidth, alignment: .trailing)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, Space.m)
        .background(
            hovered ? Palette.hoverFill : Color.clear,
            in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
        )
        .accessibilityIdentifier(AccessibilityID.hfModelRow(item.repoID))
        .onHover { hoveredRepo = $0 ? item.repoID : (hoveredRepo == item.repoID ? nil : hoveredRepo) }
    }

    private func color(for band: HFFitCalculator.Estimate.Band) -> Color {
        switch band {
        case .comfortable: Palette.live.opacity(0.65)
        case .tight: Palette.offload
        case .nearLimit: Palette.offload
        case .overLimit: Palette.Status.bad
        case .unknown: Palette.text2
        }
    }

    private var displayedResults: [HFSearchModel] {
        var list = results
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("/") && !trimmed.contains(" ") && !list.contains(where: { $0.repoID.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            list.insert(HFSearchModel(json: .object(["repo_id": .string(trimmed)])), at: 0)
        }
        if fitMyMac && hardwareLimitBytes > 0 {
            list = list.filter { item in
                let est = HFFitCalculator.estimate(repoID: item.repoID, sizeBytes: item.sizeBytes, limitBytes: hardwareLimitBytes)
                return est.band != .overLimit
            }
        }
        if installedOnly {
            list = list.filter { localModelMatch(for: $0.repoID).onDisk }
        }
        if trimmed.isEmpty {
            switch sort {
            case "smallest":
                return list.sorted { a, b in
                    let aKnown = a.sizeBytes > 0
                    let bKnown = b.sizeBytes > 0
                    if aKnown != bKnown { return aKnown }
                    if aKnown && a.sizeBytes != b.sizeBytes { return a.sizeBytes < b.sizeBytes }
                    return false
                }
            case "largest":
                return list.sorted { a, b in
                    let aKnown = a.sizeBytes > 0
                    let bKnown = b.sizeBytes > 0
                    if aKnown != bKnown { return aKnown }
                    if aKnown && a.sizeBytes != b.sizeBytes { return a.sizeBytes > b.sizeBytes }
                    return false
                }
            case "downloads":
                return list.sorted { a, b in
                    if a.downloads != b.downloads { return a.downloads > b.downloads }
                    return false
                }
            default:
                return list.sorted { a, b in
                    let aKnown = a.sizeBytes > 0
                    let bKnown = b.sizeBytes > 0
                    if aKnown != bKnown { return aKnown }
                    return false
                }
            }
        }
        return list.sorted { a, b in
            let aKnown = a.sizeBytes > 0
            let bKnown = b.sizeBytes > 0
            if aKnown != bKnown { return aKnown }
            return false
        }
    }

    private func runSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searchGeneration += 1
        let gen = searchGeneration
        isSearching = true
        error = nil
        Task {
            defer { if searchGeneration == gen { isSearching = false } }
            do {
                let json = try await app.client.hfSearch(query: q, sort: sort, limit: 30, mlxOnly: mlxOnly, maxSizeBytes: nil)
                guard searchGeneration == gen else { return }
                results = (json["models"]?.array ?? []).map(HFSearchModel.init(json:)).filter { !$0.repoID.isEmpty }
            } catch {
                guard searchGeneration == gen else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func loadRecommended() {
        searchGeneration += 1
        let gen = searchGeneration
        isSearching = true
        error = nil
        Task {
            defer { if searchGeneration == gen { isSearching = false } }
            do {
                let json = try await app.client.hfRecommended()
                guard searchGeneration == gen else { return }
                let arr: [JSONValue] =
                    json["models"]?.array
                    ?? json["recommended"]?.array
                    ?? {
                        let trending = json["trending"]?.array ?? []
                        let popular = json["popular"]?.array ?? []
                        var seen = Set<String>()
                        var merged: [JSONValue] = []
                        for item in trending + popular {
                            let rid = item["repo_id"]?.string ?? item["id"]?.string ?? ""
                            if !rid.isEmpty && seen.insert(rid).inserted { merged.append(item) }
                        }
                        return merged
                    }()
                var found = arr.map(HFSearchModel.init(json:)).filter { !$0.repoID.isEmpty }
                if found.isEmpty {
                    let fallback = try await app.client.hfSearch(query: "Qwen4", sort: "trending", limit: 15, mlxOnly: true, maxSizeBytes: nil)
                    guard searchGeneration == gen else { return }
                    found = (fallback["models"]?.array ?? []).map(HFSearchModel.init(json:)).filter { !$0.repoID.isEmpty }
                }
                results = found
            } catch {
                guard searchGeneration == gen else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func refreshLibrary(for repoID: String) {
        guard !isRefreshingLibrary else { return }
        if !app.telemetry.loadedModels.isEmpty {
            // Never silently call /admin/api/reload while models are loaded (oMLX unloads all engines).
            isRefreshingLibrary = true
            Task {
                defer { isRefreshingLibrary = false }
                await app.telemetry.refreshModels()
                if localModelMatch(for: repoID).entry != nil {
                    libraryToasts.show("Model is now in the library", kind: .success)
                } else {
                    libraryToasts.show("Unload active models first to rescan newly added disk folders.", kind: .warning, duration: .seconds(5))
                }
            }
            return
        }
        isRefreshingLibrary = true
        Task {
            defer { isRefreshingLibrary = false }
            do {
                try await app.client.reloadModels()
                await app.telemetry.refreshModels()
                if localModelMatch(for: repoID).entry != nil {
                    libraryToasts.show("Model is now in the library", kind: .success)
                } else {
                    libraryToasts.show("Model is still missing from the library", kind: .warning)
                }
            } catch {
                libraryToasts.show("Library refresh failed: \(error.localizedDescription)", kind: .error)
            }
        }
    }

    private func startDownload(_ repoID: String, retrying task: HFDownloadTask? = nil) {
        guard startingDownloads.insert(repoID).inserted else { return }
        error = nil
        Task {
            defer { startingDownloads.remove(repoID) }
            do {
                if let task, task.status.lowercased() == "failed" {
                    let taskID = OMLXPaths.modelComponent(task.id)
                    _ = try await app.client.send("POST", "/admin/api/hf/retry/\(taskID)", timeout: 30)
                } else {
                    _ = try await app.client.hfDownload(repoID: repoID)
                }
                app.toasts.show("Downloading \(repoID) to \(app.modelsLibraryDir)", kind: .info)
                await refreshTasks()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func cancelDownload(_ taskID: String) {
        Task {
            try? await app.client.hfCancel(taskID: taskID)
            await refreshTasks()
        }
    }

    private func startPollingTasks() {
        pollTask?.cancel()
        pollTask = Task {
            var hadActive = false
            while !Task.isCancelled {
                await refreshTasks()
                let anyActive = tasks.contains(where: \.isActive)
                if hadActive && !anyActive {
                    await app.telemetry.refreshModels()
                    app.scheduleHarnessSyncIfNeeded(reason: "downloaded model")
                }
                hadActive = anyActive
                try? await Task.sleep(for: .seconds(anyActive ? 2 : 5))
            }
        }
    }

    private func refreshTasks() async {
        if let json = try? await app.client.hfTasks() {
            let arr = json["tasks"]?.array ?? json.array ?? []
            tasks = arr.map(HFDownloadTask.init(json:))
        }
    }
}
