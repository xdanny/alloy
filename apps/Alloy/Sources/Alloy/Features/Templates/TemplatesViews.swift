import AppKit
import SwiftUI

nonisolated enum CodeLanguage: Sendable { case python, jinja }

enum RenderTab: String, CaseIterable, Identifiable {
    case text = "Text"
    case tokens = "Tokens"
    case diff = "Diff"
    var id: String { rawValue }
}

struct TemplateMessage: Identifiable, Equatable {
    let id = UUID()
    var role: String
    var content: String
    var reasoning: String = ""
    var toolCallName: String = ""
    var toolCallArgs: String = ""
    var toolCallID: String = ""

    var json: JSONValue {
        var obj: [String: JSONValue] = ["role": .string(role), "content": .string(content)]
        if role == "assistant" && !reasoning.isEmpty { obj["reasoning_content"] = .string(reasoning) }
        if role == "assistant" && !toolCallName.isEmpty {
            obj["tool_calls"] = .array([.object([
                "id": .string(toolCallID.isEmpty ? "call_1" : toolCallID),
                "type": .string("function"),
                "function": .object(["name": .string(toolCallName), "arguments": .string(toolCallArgs.isEmpty ? "{}" : toolCallArgs)])
            ])])
        }
        if role == "tool" && !toolCallID.isEmpty { obj["tool_call_id"] = .string(toolCallID) }
        return .object(obj)
    }
}

@Observable
final class TemplatesModel {
    var selectedModelID: String?
    var inspection: TemplateInspection?
    var referenceRender: TemplateRender?
    var serverRender: TokenizeResponse?
    var serverError: String?
    var workerError: String?
    var isBusy = false
    var renderTab: RenderTab = .text
    var selectedTokenIndex: Int?

    // Preview-only template settings
    var enableThinking = true
    var reasoningEffort = "high"
    var preserveThinking = true
    var cacheReasoningOutput = false
    var trustRemoteCode = true
    var addGenerationPrompt = true
    var extraKwargsJSON = "{}"

    var messages: [TemplateMessage] = TemplatesModel.scenario(.toolRoundTrip)
    var includeSampleTools = true

    enum Scenario: String, CaseIterable, Identifiable {
        case simple = "Simple"
        case thinking = "Thinking"
        case toolRoundTrip = "Tool round-trip"
        case codex = "Codex"
        var id: String { rawValue }
    }

    static func scenario(_ s: Scenario) -> [TemplateMessage] {
        switch s {
        case .simple:
            return [
                TemplateMessage(role: "system", content: "You are a concise Apple Silicon systems engineer."),
                TemplateMessage(role: "user", content: "Explain why SSD PLE offload saves 18 GiB on Qwen4."),
            ]
        case .thinking:
            return [
                TemplateMessage(role: "system", content: "You are a coding assistant."),
                TemplateMessage(role: "user", content: "Write an O(1) LRU cache."),
                TemplateMessage(role: "assistant", content: "Here is the implementation using OrderedDict.", reasoning: "Let's check O(1) requirements for get and put."),
                TemplateMessage(role: "user", content: "Now add per-key TTL expiration."),
            ]
        case .toolRoundTrip:
            return [
                TemplateMessage(role: "system", content: "You are a coding agent. Use tools before editing files."),
                TemplateMessage(role: "user", content: "Fix the off-by-one bug in src/pagination.py."),
                TemplateMessage(role: "assistant", content: "", reasoning: "Let me inspect src/pagination.py first.", toolCallName: "read_file", toolCallArgs: "{\"path\":\"src/pagination.py\"}", toolCallID: "call_1"),
                TemplateMessage(role: "tool", content: "{\"content\":\"def paginate(items, page, size): return items[page*size:(page+1)*size]\"}", toolCallID: "call_1"),
            ]
        case .codex:
            return [
                TemplateMessage(role: "developer", content: "You are running in Codex CLI against local oMLX."),
                TemplateMessage(role: "user", content: "Run tests and fix failing UTF-8 slice boundaries."),
            ]
        }
    }

    func importFromPlayground(_ entries: [ChatEntry]) {
        messages = entries.map { e in
            TemplateMessage(role: e.role, content: e.content, reasoning: e.reasoning,
                            toolCallName: e.toolCalls.first?.name ?? "",
                            toolCallArgs: e.toolCalls.first?.arguments ?? "")
        }
    }

    var effectiveKwargs: [String: JSONValue] {
        var kw: [String: JSONValue] = [
            "enable_thinking": .bool(enableThinking),
            "preserve_thinking": .bool(preserveThinking),
        ]
        if enableThinking { kw["reasoning_effort"] = .string(reasoningEffort) }
        if let parsed = try? JSONValue.parse(extraKwargsJSON), let obj = parsed.object {
            for (k, v) in obj { kw[k] = v }
        }
        return kw
    }

    var extraKwargsValid: Bool {
        let trimmed = extraKwargsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return (try? JSONValue.parse(trimmed))?.object != nil
    }

    private var renderGeneration = 0
    private(set) var renderedModelID: String?
    private(set) var renderedKwargs: [String: JSONValue] = [:]

    func inspectAndRender(app: AppModel, compareServer: Bool = false, preserveTrustChoice: Bool = false) {
        let modelID = selectedModelID ?? app.effectiveSelectedModelID ?? app.telemetry.defaultModelID ?? app.bridgeInfo?.models.first?.slug ?? "qwen4-35b-oq6e-mtp"
        let switchedModel = (selectedModelID != modelID)
        selectedModelID = modelID
        if (!preserveTrustChoice || switchedModel), let m = app.telemetry.model(modelID) {
            trustRemoteCode = m.trustRemoteCode
        }
        renderGeneration += 1
        let gen = renderGeneration
        isBusy = true
        workerError = nil
        serverError = nil
        let trust = trustRemoteCode
        let msgs = messages.map(\.json)
        let tools: [JSONValue] = includeSampleTools ? TestPresets.sampleTools.map { t in
            .object([
                "type": .string("function"),
                "function": .object([
                    "name": .string(t.name),
                    "description": .string(t.description),
                    "parameters": t.parameters,
                ]),
            ])
        } : []
        let kw = effectiveKwargs
        let addGen = addGenerationPrompt
        let loaded = app.telemetry.model(modelID)?.loaded == true

        Task {
            defer { if renderGeneration == gen { isBusy = false } }
            var newInspection: TemplateInspection?
            var newRef: TemplateRender?
            var newSrv: TokenizeResponse?
            var newWorkerErr: String?
            var newServerErr: String?

            do {
                let insp = try await app.worker.inspect(model: modelID, trustRemoteCode: trust)
                newInspection = insp
                if !insp.requiresTrustRemoteCode {
                    newRef = try await app.worker.render(model: modelID, messages: msgs, tools: tools, kwargs: kw,
                                                         addGenerationPrompt: addGen, trustRemoteCode: trust)
                }
            } catch {
                newWorkerErr = error.localizedDescription
            }

            if loaded || compareServer {
                do {
                    if !loaded && compareServer {
                        try await app.client.load(modelID)
                        await app.telemetry.refreshModels()
                    }
                    let req = TokenizeChatRequest(model: modelID, messages: msgs, tools: tools.isEmpty ? nil : tools,
                                                  addGenerationPrompt: addGen, chatTemplateKwargs: kw)
                    newSrv = try await app.client.tokenize(req)
                } catch {
                    newServerErr = error.localizedDescription
                }
            }

            // Publish inspection, reference, and server parity atomically for the latest generation only!
            guard renderGeneration == gen else { return }
            inspection = newInspection
            referenceRender = newRef
            serverRender = newSrv
            workerError = newWorkerErr
            serverError = newServerErr
            renderedModelID = modelID
            renderedKwargs = kw
        }
    }

    func render(app: AppModel) {
        inspectAndRender(app: app, compareServer: false, preserveTrustChoice: true)
    }

    var firstDivergenceIndex: Int? {
        guard let ref = referenceRender?.ids, let srv = serverRender?.tokens else { return nil }
        let n = min(ref.count, srv.count)
        for i in 0..<n where ref[i] != srv[i] { return i }
        return ref.count == srv.count ? nil : n
    }

    func parityReport(modelID: String) -> String {
        let reportModel = renderedModelID ?? modelID
        let reportKwargs = renderedKwargs.isEmpty ? effectiveKwargs : renderedKwargs
        var lines = [
            "Alloy Studio Template Parity Report",
            "Model: \(reportModel)",
            "Kwargs: \(JSONValue.object(reportKwargs).prettyString)",
            "Reference tokens: \(referenceRender?.count ?? 0)",
            "Server /v1/tokenize tokens: \(serverRender?.count ?? 0)",
        ]
        if let idx = firstDivergenceIndex, let ref = referenceRender, let srv = serverRender {
            lines.append("First divergence at token #\(idx):")
            let lo = max(0, idx - 4)
            let hiRef = min(ref.ids.count, idx + 8)
            let hiSrv = min(srv.tokens.count, idx + 8)
            lines.append("  ref[\(lo)..<\(hiRef)]: \(Array(ref.ids[lo..<hiRef]))")
            lines.append("  srv[\(lo)..<\(hiSrv)]: \(Array(srv.tokens[lo..<hiSrv]))")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - TemplatesView

struct TemplatesView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let tm = app.templates
        let currentModel = app.effectiveSelectedModelID ?? tm.selectedModelID ?? "qwen4-35b-oq6e-mtp"

        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
                Text(currentModel).font(Typo.monoSmall.weight(.semibold))
                if let insp = tm.inspection {
                    Badge(text: insp.kindLabel, tint: Palette.text2)
                }
                Spacer()
                if tm.isBusy { ProgressView().controlSize(.small) }
                Button("Render") { tm.render(app: app) }
                    .buttonStyle(AlloyPrimaryButtonStyle(compact: true))
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.s)
            Hairline()

            HSplitView {
                // LEFT: Source & Preview-Only Settings
                VStack(spacing: 0) {
                    HStack {
                        Text("Template Source").sectionLabelStyle()
                        Spacer()
                        if let path = tm.inspection?.sourcePath {
                            Button("Reveal") { app.revealInFinder(path) }
                                .buttonStyle(.borderless).font(.caption)
                        }
                    }
                    .padding(.horizontal, Space.l)
                    .padding(.vertical, Space.s)

                    if let insp = tm.inspection, insp.requiresTrustRemoteCode {
                        Banner(tint: Palette.Status.warn) {
                            HStack {
                                Text("Python segment encoder requires `trust_remote_code`.")
                                Spacer()
                                Button("Enable for preview") {
                                    tm.trustRemoteCode = true
                                    tm.inspectAndRender(app: app, preserveTrustChoice: true)
                                }
                                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                            }
                        }
                        .padding(.horizontal, Space.l)
                    }

                    CodeTextView(text: tm.inspection?.source ?? "// Click Render to inspect tokenizer source", language: tm.inspection?.language ?? .python)
                        .frame(minHeight: 240, maxHeight: .infinity)

                    Hairline()

                    // Preview-only template settings
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.s) {
                            SectionHeader("Preview Options (Read-Only)")
                            Toggle("enable_thinking", isOn: Binding(get: { tm.enableThinking }, set: { tm.enableThinking = $0; tm.render(app: app) }))
                                .toggleStyle(.switch).tint(Palette.compute).controlSize(.small)
                            HStack {
                                Text("reasoning_effort").font(Typo.monoCaption).foregroundStyle(Palette.text2)
                                Spacer()
                                TactileSegmentedControl(
                                    options: ["off", "low", "high", "xhigh"],
                                    selection: Binding(get: { tm.reasoningEffort }, set: { tm.reasoningEffort = $0; tm.render(app: app) }),
                                    tint: Palette.thinking,
                                    label: { $0 }
                                )
                            }
                            Toggle("preserve_thinking", isOn: Binding(get: { tm.preserveThinking }, set: { tm.preserveThinking = $0; tm.render(app: app) }))
                                .toggleStyle(.switch).tint(Palette.compute).controlSize(.small)
                            Toggle("cache_reasoning_output", isOn: Binding(get: { tm.cacheReasoningOutput }, set: { tm.cacheReasoningOutput = $0 }))
                                .toggleStyle(.switch).tint(Palette.compute).controlSize(.small)
                            Toggle("trust_remote_code", isOn: Binding(get: { tm.trustRemoteCode }, set: { tm.trustRemoteCode = $0; tm.inspectAndRender(app: app) }))
                                .toggleStyle(.switch).tint(Palette.compute).controlSize(.small)

                            HStack {
                                Text("chat_template_kwargs").font(Typo.monoCaption).foregroundStyle(Palette.text2)
                                Spacer()
                                Text(tm.extraKwargsValid ? "✓ JSON" : "✗ Invalid JSON")
                                    .font(Typo.monoCaption)
                                    .foregroundStyle(tm.extraKwargsValid ? Palette.Status.ok : Palette.Status.bad)
                            }
                            TextField("{}", text: Binding(get: { tm.extraKwargsJSON }, set: { tm.extraKwargsJSON = $0 }))
                                .font(Typo.monoSmall)
                                .textFieldStyle(.plain)
                                .padding(.horizontal, Space.s)
                                .padding(.vertical, 5)
                                .insetCodeWell(fallbackRadius: Radius.control)
                        }
                        .padding(Space.l)
                    }
                    .frame(height: 240)
                }
                .frame(minWidth: 340, idealWidth: 440)

                // RIGHT: Conversation Builder + 3-Tab Render Pane
                VStack(spacing: 0) {
                    // Conversation builder
                    VStack(alignment: .leading, spacing: Space.s) {
                        HStack {
                            Text("Conversation").sectionLabelStyle()
                            Spacer()
                            ForEach(TemplatesModel.Scenario.allCases) { s in
                                Button(s.rawValue) {
                                    tm.messages = TemplatesModel.scenario(s)
                                    tm.render(app: app)
                                }
                                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                            }
                        }

                        ScrollView {
                            VStack(spacing: Space.xs) {
                                ForEach(Array(tm.messages.enumerated()), id: \.element.id) { idx, msg in
                                    HStack(spacing: Space.s) {
                                        Badge(text: msg.role, tint: Palette.Tok.role)
                                        TextField("Message content", text: Binding(
                                            get: { tm.messages[idx].content },
                                            set: { tm.messages[idx].content = $0 }
                                        ))
                                        .textFieldStyle(.plain)
                                        .font(.callout)
                                        Button {
                                            tm.messages.remove(at: idx)
                                            tm.render(app: app)
                                        } label: {
                                            Image(systemName: "minus.circle").foregroundStyle(Palette.text3)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, Space.s)
                                    .padding(.vertical, 5)
                                    .background(Palette.raised, in: RoundedRectangle(cornerRadius: Radius.control))
                                }
                            }
                        }
                        .frame(maxHeight: 150)

                        HStack(spacing: Space.m) {
                            Button("+ User Message") {
                                tm.messages.append(TemplateMessage(role: "user", content: "Follow-up question"))
                                tm.render(app: app)
                            }
                            .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                            Toggle("Sample Tools", isOn: Binding(get: { tm.includeSampleTools }, set: { tm.includeSampleTools = $0; tm.render(app: app) }))
                                .toggleStyle(.checkbox).controlSize(.small)
                            Toggle("add_generation_prompt", isOn: Binding(get: { tm.addGenerationPrompt }, set: { tm.addGenerationPrompt = $0; tm.render(app: app) }))
                                .toggleStyle(.checkbox).controlSize(.small)
                        }
                    }
                    .padding(Space.l)

                    Hairline()

                    // Render header
                    HStack {
                        Text("Render").sectionLabelStyle()
                        Spacer()
                        TactileSegmentedControl(
                            options: RenderTab.allCases,
                            selection: Binding(get: { tm.renderTab }, set: { tm.renderTab = $0 }),
                            tint: Palette.accent,
                            label: \.rawValue
                        )
                    }
                    .padding(.horizontal, Space.l)
                    .padding(.vertical, Space.s)

                    // Render body
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.m) {
                            if let err = tm.workerError { StatusLine(kind: .bad, text: err) }
                            if let render = tm.referenceRender {
                                switch tm.renderTab {
                                case .text: RenderedTextView(render: render)
                                case .tokens: RenderedTokensView(render: render, selectedIndex: Binding(get: { tm.selectedTokenIndex }, set: { tm.selectedTokenIndex = $0 }))
                                case .diff: ParityDiffView(modelID: currentModel)
                                }
                            } else {
                                Text("Click Render to inspect exact reference token IDs.").font(.callout).foregroundStyle(Palette.text3)
                            }
                        }
                        .padding(Space.l)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.textBackground)

                    Hairline()
                    ParityFooter(modelID: currentModel)
                }
                .frame(minWidth: 460)
            }
        }
        .onAppear {
            tm.selectedModelID = app.effectiveSelectedModelID
            tm.inspectAndRender(app: app)
        }
    }
}

private struct RenderedTextView: View {
    let render: TemplateRender

    var body: some View {
        FlowLayout(spacing: 2, lineSpacing: 4) {
            ForEach(Array(render.tokenStrs.enumerated()), id: \.offset) { idx, tok in
                let isSp = render.isSpecial(idx)
                let cat = render.category(idx)
                let display = tok.replacingOccurrences(of: "\n", with: "⏎")
                if isSp {
                    Text(display)
                        .font(Typo.tokenChip.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .foregroundStyle(Palette.Tok.color(for: cat))
                        .background(Palette.Tok.color(for: cat).opacity(0.16), in: RoundedRectangle(cornerRadius: Radius.token))
                } else {
                    Text(display)
                        .font(Typo.monoSmall)
                        .foregroundStyle(Palette.text)
                }
            }
        }
    }
}

private struct RenderedTokensView: View {
    let render: TemplateRender
    @Binding var selectedIndex: Int?

    var body: some View {
        FlowLayout(spacing: 4, lineSpacing: 4) {
            ForEach(Array(render.ids.enumerated()), id: \.offset) { idx, tid in
                let text = render.tokenStrs.indices.contains(idx) ? render.tokenStrs[idx] : ""
                let isSp = render.isSpecial(idx)
                let cat = render.category(idx)
                let selected = selectedIndex == idx
                Button {
                    selectedIndex = idx
                } label: {
                    HStack(spacing: 4) {
                        Text("\(tid)").foregroundStyle(Palette.text3)
                        Text(text.replacingOccurrences(of: "\n", with: "⏎"))
                            .foregroundStyle(isSp ? Palette.Tok.color(for: cat) : Palette.text)
                    }
                    .font(Typo.tokenChip)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(isSp ? Palette.Tok.color(for: cat).opacity(0.15) : Palette.raised, in: RoundedRectangle(cornerRadius: Radius.token))
                    .overlay(RoundedRectangle(cornerRadius: Radius.token).stroke(selected ? Palette.accent : Palette.hairline, lineWidth: selected ? 1.5 : 0.5))
                }
                .buttonStyle(.plain)
                .help("#\(idx) · id \(tid) · segment \(render.segment(for: idx)?.tag ?? "")")
            }
        }
    }
}

private struct ParityDiffView: View {
    @Environment(AppModel.self) private var app
    let modelID: String

    var body: some View {
        let tm = app.templates
        if let err = tm.serverError {
            StatusLine(kind: .bad, text: "Server /v1/tokenize error: \(err)")
        } else if let ref = tm.referenceRender, let srv = tm.serverRender {
            if let div = tm.firstDivergenceIndex {
                VStack(alignment: .leading, spacing: Space.s) {
                    HStack {
                        StatusLine(kind: .warn, text: "Reference encoder vs oMLX /v1/tokenize diverges at token #\(div) (ref \(ref.count) vs srv \(srv.count)).")
                        Spacer()
                        Button("Copy Parity Report") {
                            Clipboard.copy(tm.parityReport(modelID: modelID))
                            app.toasts.show("Copied parity report", kind: .success)
                        }
                        .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    }
                    let lo = max(0, div - 4)
                    let hi = min(max(ref.ids.count, srv.tokens.count), div + 12)
                    ForEach(lo..<hi, id: \.self) { i in
                        let rID = ref.ids.indices.contains(i) ? "\(ref.ids[i]) \(ref.tokenStrs[i].debugDescription)" : "—"
                        let sID = srv.tokens.indices.contains(i) ? "\(srv.tokens[i]) \(srv.tokenStrs.indices.contains(i) ? srv.tokenStrs[i].debugDescription : "")" : "—"
                        let same = ref.ids.indices.contains(i) && srv.tokens.indices.contains(i) && ref.ids[i] == srv.tokens[i]
                        HStack {
                            Text("#\(i)").font(Typo.monoCaption).foregroundStyle(Palette.text3).frame(width: 48, alignment: .leading)
                            Text("ref: \(rID)").font(Typo.monoCaption).frame(maxWidth: .infinity, alignment: .leading)
                            Text("srv: \(sID)").font(Typo.monoCaption).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 2)
                        .background(same ? Color.clear : Palette.Status.warn.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                    }
                }
            } else {
                StatusLine(kind: .ok, text: "Exact token ID parity: all \(ref.count) tokens match between reference encoder and oMLX /v1/tokenize.")
            }
        } else {
            VStack(alignment: .leading, spacing: Space.s) {
                Text("Server comparison requires the model to be loaded (calling /v1/tokenize on an unloaded model loads weights into RAM).")
                    .font(.callout).foregroundStyle(Palette.text2)
                Button("Load & Compare with /v1/tokenize") {
                    tm.inspectAndRender(app: app, compareServer: true)
                }
                .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                .disabled(!app.phase.isRunning)
            }
        }
    }
}

private struct ParityFooter: View {
    @Environment(AppModel.self) private var app
    let modelID: String

    var body: some View {
        let tm = app.templates
        HStack(spacing: Space.m) {
            if let ref = tm.referenceRender {
                Text("\(Fmt.grouped(ref.count)) tokens · \(ref.specialCount) special")
                    .font(Typo.monoCaption).foregroundStyle(Palette.text2)
            }
            Spacer()
            if let srv = tm.serverRender, let ref = tm.referenceRender {
                if let div = tm.firstDivergenceIndex {
                    Button {
                        tm.renderTab = .diff
                    } label: {
                        Badge(text: "⚠ differs at #\(div) (Δ\(srv.count - ref.count))", tint: Palette.Status.warn)
                    }
                    .buttonStyle(.plain)
                } else {
                    Badge(text: "✓ identical (\(ref.count)/\(srv.count))", tint: Palette.Status.ok)
                }
            } else if app.telemetry.model(modelID)?.loaded == false {
                Button("Load & compare server IDs") {
                    tm.inspectAndRender(app: app, compareServer: true)
                }
                .buttonStyle(.borderless).font(.caption)
                .disabled(!app.phase.isRunning)
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.s)
        .background(Palette.raised.opacity(0.6))
    }
}

// MARK: - NSTextView Code Viewer

struct CodeTextView: NSViewRepresentable {
    let text: String
    let language: CodeLanguage

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false
            tv.isSelectable = true
            tv.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            tv.backgroundColor = NSColor.textBackgroundColor
            tv.textContainerInset = NSSize(width: 10, height: 10)
            tv.usesFindBar = true
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView else { return }
        if tv.string != text {
            let attr = NSMutableAttributedString(string: text, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
                .foregroundColor: NSColor.labelColor,
            ])
            let pattern = language == .python
                ? "\\b(def|class|return|if|elif|else|for|in|import|from|True|False|None)\\b"
                : "(\\{\\%.*?%\\}|\\{\\{.*?\\}\\})"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                for match in regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
                    attr.addAttribute(.foregroundColor, value: NSColor.systemPurple, range: match.range)
                }
            }
            tv.textStorage?.setAttributedString(attr)
        }
    }
}

struct TemplatesInspector: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let tm = app.templates
        ScrollView {
            VStack(alignment: .leading, spacing: Space.m) {
                SectionHeader("Effective Kwargs")
                Text(JSONValue.object(tm.effectiveKwargs).prettyString)
                    .font(Typo.monoCaption)
                    .textSelection(.enabled)
                    .padding(Space.s)
                    .background(Palette.textBackground, in: RoundedRectangle(cornerRadius: Radius.control))

                if let idx = tm.selectedTokenIndex, let render = tm.referenceRender, render.ids.indices.contains(idx) {
                    Hairline()
                    SectionHeader("Selected Token #\(idx)")
                    KeyValueRow(key: "ID", value: "\(render.ids[idx])", mono: true, copyable: true)
                    KeyValueRow(key: "Text", value: render.tokenStrs[idx].debugDescription, mono: true)
                    KeyValueRow(key: "Special", value: render.isSpecial(idx) ? (render.category(idx) ?? "yes") : "no", mono: true)
                    if let seg = render.segment(for: idx) {
                        KeyValueRow(key: "Segment", value: "\(seg.tag) (allow_special=\(seg.allowSpecial))", mono: true)
                    }
                }
            }
            .padding(Space.l)
        }
    }
}

struct TemplateInspectorSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.m) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Inspect Rendered Prompt").font(.headline)
                    Text(app.selectedModel?.alias ?? "No model selected")
                        .font(Typo.monoCaption).foregroundStyle(Palette.text2)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(AlloySecondaryButtonStyle(compact: true))
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            .background(Palette.cardFill)
            Hairline()
            TemplatesView()
                .background(Palette.surface)
        }
        .background(Palette.surface)
        .frame(minWidth: 740, idealWidth: 860, maxWidth: 980, minHeight: 520, idealHeight: 600, maxHeight: 760)
    }
}
