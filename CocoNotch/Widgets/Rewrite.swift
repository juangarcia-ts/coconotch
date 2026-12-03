import ApplicationServices
import Carbon.HIToolbox
import CocoNotchCore
import FoundationModels
import SwiftUI

extension NotchWidget {
    static let rewrite = NotchWidget(
        id: "rewrite",
        title: String(localized: "Rewrite"),
        systemImage: "wand.and.stars",
        makeView: {
            // The check runs each time the tab opens, so turning Apple Intelligence on shows Rewrite right away.
            if RewriteStore.shared.isAvailable {
                AnyView(RewriteView())
            } else {
                AnyView(RewriteUnavailableView())
            }
        },
        makeSettings: { AnyView(RewriteSettings()) }
    )
}

private let hiddenPresetsKey = "rewrite.hiddenPresets"
private let customNameKey = "rewrite.customName"
private let customInstructionKey = "rewrite.customInstruction"
private let openRouterModelKey = "rewrite.openRouterModel"
private let shouldFixCapitalizationKey = "rewrite.fixesCapitalization"
private let openRouterKeyService = "CocoNotch OpenRouter Key"
private let transientPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

private func getRewriteUnavailableReason() -> RewriteUnavailableReason? {
    guard #available(macOS 26, *) else { return .olderSystem }
    switch SystemLanguageModel.default.availability {
    case .available: return nil
    case .unavailable(let reason):
        switch reason {
        case .deviceNotEligible: return .deviceNotEligible
        case .appleIntelligenceNotEnabled: return .appleIntelligenceOff
        case .modelNotReady: return .modelNotReady
        @unknown default: return .unknown
        }
    }
}

private func readSetting<Value>(_ key: String, default defaultValue: Value) -> Value {
    UserDefaults.standard.object(forKey: key) as? Value ?? defaultValue
}

private func getOpenRouterKey() -> String? {
    guard case .success(let data?) = readKeychainItem(service: openRouterKeyService) else { return nil }
    return String(data: data, encoding: .utf8)
}

private func getVisiblePresets() -> [RewritePreset] {
    getVisibleRewritePresets(
        hiddenIDs: decodeIDSet(readSetting(hiddenPresetsKey, default: "")),
        customInstruction: readSetting(customInstructionKey, default: ""))
}

/// A copy of everything on the clipboard, so borrowing it for ⌘C and ⌘V leaves the user's copy as it was.
private func savePasteboard() -> [NSPasteboardItem] {
    (NSPasteboard.general.pasteboardItems ?? []).map { item in
        let copy = NSPasteboardItem()
        for type in item.types {
            if let data = item.data(forType: type) { copy.setData(data, forType: type) }
        }
        return copy
    }
}

/// Marked transient, so the Clipboard widget and other clipboard managers don't record Rewrite's own writes.
private func writeTransient(_ items: [NSPasteboardItem]) {
    items.first?.setData(Data(), forType: transientPasteboardType)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.writeObjects(items)
}

/// True once the clipboard changes, checking every 20 ms up to `attempts` times.
private func waitForPasteboardChange(since changeCount: Int, attempts: Int) async -> Bool {
    for _ in 0..<attempts where NSPasteboard.general.changeCount == changeCount {
        try? await Task.sleep(for: .milliseconds(20))
    }
    return NSPasteboard.general.changeCount != changeCount
}

/// Hands the fix over only when the app pastes, so the user's clipboard goes back after that, however slow the app.
private final class PasteProvider: NSObject, NSPasteboardItemDataProvider {
    let text: String

    init(text: String) {
        self.text = text
    }

    nonisolated func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType
    ) {
        item.setString(text, forType: type)
        Task { @MainActor in RewriteStore.shared.finishPaste() }
    }
}

/// A structured reply stops preambles and answers; listing the mistakes first makes the model catch more of them.
@available(macOS 26, *)
@Generable private struct RewriteEdit {
    @Guide(description: "Each mistake or change, such as \"we was → we were\"; empty when there is none")
    var changes: [String]
    @Guide(description: "The whole text with the edit applied, and nothing else")
    var text: String
}

/// Lives for the whole app run, so the fix survives the notch closing until it's used or replaced.
@Observable final class RewriteStore {
    static let shared = RewriteStore()
    /// The selection being fixed; nil until the shortcut copies one.
    private(set) var original: String?
    private(set) var answer = ""
    private(set) var failure: String?
    private(set) var isWorking = false
    private(set) var hasAccess = true
    private(set) var preset = getVisiblePresets()[0]
    private(set) var hasOpenRouterKey = getOpenRouterKey() != nil
    /// True while the clipboard holds the selection, so a second press is ignored.
    private var isCapturing = false
    private var lateCopyWatch: Task<Void, Never>?
    private var lateCopyMonitor: Any?
    /// False until ⌘V is posted, so an early read by another app doesn't count as the paste.
    private var isPasteKeySent = false
    /// The user's clipboard while a fix waits there for ⌘V, with the change count of that write.
    private var userClipboard: (items: [NSPasteboardItem], changeCount: Int)?
    private var pasteProvider: PasteProvider?
    /// Each style's finished result for the current selection, so switching back to one doesn't ask the model again.
    private var results: [RewritePreset: String] = [:]
    private var task: Task<Void, Never>?

    init() {
        // Rewrite replaced Ask, whose saved chats nothing reads any more.
        try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: "CocoNotch/Ask"))
    }

    /// True while Rewrite has the clipboard for its own ⌘C or ⌘V, so the Clipboard widget leaves it alone.
    var isUsingClipboard: Bool { isCapturing || lateCopyWatch != nil || userClipboard != nil }

    /// With an OpenRouter key, Rewrite works without Apple Intelligence, on any macOS.
    var isAvailable: Bool { hasOpenRouterKey || getRewriteUnavailableReason() == nil }

    /// False when the Keychain refused the key; an empty key is ignored.
    func saveOpenRouterKey(_ key: String) -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return true }
        hasOpenRouterKey = writeKeychainItem(Data(key.utf8), service: openRouterKeyService)
        return hasOpenRouterKey
    }

    /// False when the Keychain kept the key, so Rewrite still uses it.
    func removeOpenRouterKey() -> Bool {
        hasOpenRouterKey = !deleteKeychainItem(service: openRouterKeyService)
        return !hasOpenRouterKey
    }

    var replacement: String? {
        guard original != nil, !isWorking, failure == nil, !answer.isEmpty else { return nil }
        return answer
    }

    /// The user's own edit of the result, kept for this style like a model's answer.
    func edit(_ text: String) {
        guard !isWorking else { return }
        answer = text
        results[preset] = text
    }

    /// Copies the selection with ⌘C and puts the clipboard back; false while a capture runs, so the press is ignored.
    func capture() async -> Bool {
        guard !isCapturing else { return false }
        // A late copy from the last press now lands in this capture's wait, which puts the clipboard back itself.
        stopLateCopyWatch()
        task?.cancel()
        original = nil
        answer = ""
        failure = nil
        isWorking = false
        results = [:]
        hasAccess = AXIsProcessTrusted()
        guard hasAccess, isAvailable else { return true }
        let pasteboard = NSPasteboard.general
        // During a paste the clipboard holds the last fix; the user's own copy is the one held for it.
        let isPasteUnderWay = userClipboard?.changeCount == pasteboard.changeCount
        let saved = isPasteUnderWay ? userClipboard?.items ?? [] : savePasteboard()
        userClipboard = nil
        let changeCount = pasteboard.changeCount
        isCapturing = true
        await pressCommandKey(CGKeyCode(kVK_ANSI_C))
        // Apps copy on their own run loop, so the clipboard changes a moment later, or never with nothing selected.
        guard await waitForPasteboardChange(since: changeCount, attempts: 50) else {
            failure = getRewriteFailureMessage(.noSelection)
            if isPasteUnderWay { writeTransient(saved) }
            isCapturing = false
            watchForLateCopy(since: pasteboard.changeCount)
            return true
        }
        let text = pasteboard.string(forType: .string)
        writeTransient(saved)
        isCapturing = false
        if let problem = getRewriteSelectionProblem(text, usesOpenRouter: hasOpenRouterKey) {
            failure = getRewriteFailureMessage(problem)
            return true
        }
        original = text
        preset = getVisiblePresets()[0]
        run()
        return true
    }

    /// An app slower than the wait still copies the selection, so for 2 s more that copy is undone.
    private func watchForLateCopy(since changeCount: Int) {
        let held = savePasteboard()
        // After a key or click from the user, a new copy may be theirs, so it must stay.
        lateCopyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) {
            _ in
            MainActor.assumeIsolated { RewriteStore.shared.stopLateCopyWatch() }
        }
        lateCopyWatch = Task {
            let isCopied = await waitForPasteboardChange(since: changeCount, attempts: 100)
            guard !Task.isCancelled else { return }
            if isCopied { writeTransient(held) }
            stopLateCopyWatch()
        }
    }

    private func stopLateCopyWatch() {
        lateCopyWatch?.cancel()
        lateCopyWatch = nil
        if let lateCopyMonitor { NSEvent.removeMonitor(lateCopyMonitor) }
        lateCopyMonitor = nil
    }

    func select(_ preset: RewritePreset) {
        self.preset = preset
        run()
    }

    func selectNext() {
        select(getNextRewritePreset(after: preset, in: getVisiblePresets()))
    }

    /// Pastes the fix over the selection, or only copies it, then forgets it so the tab is ready for the next one.
    func apply(shouldPaste: Bool) {
        guard let replacement else { return }
        original = nil
        answer = ""
        results = [:]
        guard shouldPaste else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(replacement, forType: .string)
            close()
            return
        }
        let saved = savePasteboard()
        let provider = PasteProvider(text: replacement)
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        writeTransient([item])
        let changeCount = NSPasteboard.general.changeCount
        userClipboard = (saved, changeCount)
        pasteProvider = provider
        isPasteKeySent = false
        Task {
            await pressCommandKey(CGKeyCode(kVK_ANSI_V))
            isPasteKeySent = true
            // A ⌘V that never arrives or an app that never reads it still gets the user's clipboard back.
            try? await Task.sleep(for: .seconds(5))
            restoreUserClipboard(ifUnchangedSince: changeCount)
        }
    }

    /// The app read the fix; a moment more lets an app that reads the clipboard twice get it both times.
    fileprivate func finishPaste() {
        guard isPasteKeySent, let changeCount = userClipboard?.changeCount else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            restoreUserClipboard(ifUnchangedSince: changeCount)
        }
    }

    /// Anything copied since the fix was written is newer than the user's held copy, so it stays.
    private func restoreUserClipboard(ifUnchangedSince changeCount: Int) {
        guard let userClipboard, userClipboard.changeCount == changeCount else { return }
        self.userClipboard = nil
        pasteProvider = nil
        if NSPasteboard.general.changeCount == changeCount { writeTransient(userClipboard.items) }
    }

    /// Giving the keyboard back to the user's app closes the notch, as it does for any click elsewhere.
    func close() {
        (NSApp.keyWindow as? NotchPanel)?.returnKeyFocus()
    }

    private func run() {
        guard let original else { return }
        task?.cancel()
        failure = nil
        if let result = results[preset] {
            answer = result
            isWorking = false
            return
        }
        answer = ""
        isWorking = true
        let preset = preset
        let shouldFixCapitalization = readSetting(shouldFixCapitalizationKey, default: false)
        let instructions = makeRewriteInstructions(
            preset, customInstruction: readSetting(customInstructionKey, default: ""),
            shouldFixCapitalization: shouldFixCapitalization)
        // Read again rather than trusting the flag, as the Keychain can be locked or the item deleted since launch.
        let key = getOpenRouterKey()
        hasOpenRouterKey = key != nil
        task = Task {
            do {
                if let key {
                    let reply = try await askOpenRouter(original, instructions: instructions, key: key)
                    guard !Task.isCancelled else { return }
                    answer = getRewriteReplacement(reply, original: original)
                } else if #available(macOS 26, *), getRewriteUnavailableReason() == nil {
                    let fixed = try await askAppleIntelligence(original, instructions: instructions)
                    guard !Task.isCancelled else { return }
                    answer = fixed
                } else {
                    failure = getRewriteUnavailableMessage(getRewriteUnavailableReason() ?? .unknown)
                }
            } catch let failure as RewriteFailure {
                setFailure(failure)
            } catch {
                setFailure(.other(error.localizedDescription))
            }
            guard !Task.isCancelled else { return }
            if preset == .proofread, !shouldFixCapitalization { answer = keepRewriteCase(answer, original: original) }
            if failure == nil { results[preset] = answer }
            isWorking = false
        }
    }

    private func askOpenRouter(_ text: String, instructions: String, key: String) async throws -> String {
        let request = makeOpenRouterRequest(
            text: text, instructions: instructions,
            model: getOpenRouterModel(readSetting(openRouterModelKey, default: "")), key: key)
        let (data, response) = try await URLSession.shared.data(for: request)
        return try getOpenRouterReply(data, statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0).get()
    }

    /// One paragraph at a time, as the model drops line breaks; blank lines are kept as they are.
    @available(macOS 26, *)
    private func askAppleIntelligence(_ text: String, instructions: String) async throws -> String {
        do {
            return try await rewriteEachLine(text) { line, done in
                let session = LanguageModelSession(instructions: instructions)
                var fixed = ""
                // Temperature 0 repeats fixes; CI's SDK lacks `samplingMode:` and newer ones deprecate `sampling:`.
                for try await snapshot in session.streamResponse(
                    to: makeRewritePrompt(line), generating: RewriteEdit.self,
                    options: GenerationOptions(temperature: 0)
                ) {
                    try Task.checkCancellation()
                    fixed = snapshot.content.text ?? ""
                    answer = (done + [fixed]).joined(separator: "\n")
                }
                return fixed
            }
        } catch LanguageModelSession.GenerationError.exceededContextWindowSize {
            throw RewriteFailure.tooLong
        } catch LanguageModelSession.GenerationError.guardrailViolation {
            throw RewriteFailure.guardrail
        } catch LanguageModelSession.GenerationError.unsupportedLanguageOrLocale {
            throw RewriteFailure.unsupportedLanguage
        }
    }

    private func setFailure(_ failure: RewriteFailure) {
        guard !Task.isCancelled else { return }
        self.failure = getRewriteFailureMessage(failure)
    }
}

private struct RewriteView: View {
    private var store = RewriteStore.shared
    @AppStorage(hiddenPresetsKey) private var storedHiddenPresets = ""
    @AppStorage(customNameKey) private var customName = ""
    @AppStorage(customInstructionKey) private var customInstruction = ""
    @FocusState private var isFocused: Bool
    @State private var isEditing = false

    var body: some View {
        if !store.hasAccess {
            WidgetPrompt(
                systemImage: "hand.raised",
                message: String(
                    localized:
                        "Rewrite copies your selection and pastes the result for you, which needs Accessibility access. Allow CocoNotch, then press the shortcut again."
                )
            ) {
                Button("Open Accessibility Settings", action: openAccessibilitySettings)
            }
        } else if let original = store.original {
            makeResult(original)
        } else {
            WidgetPrompt(
                systemImage: NotchWidget.rewrite.systemImage,
                message: store.failure
                    ?? String(
                        localized:
                            "Select text in any app, then press your Rewrite shortcut to proofread or rewrite it here.")
            ) {
                HotKeyRecorder(storageKey: getWidgetHotKeyKey(widgetID: NotchWidget.rewrite.id))
            }
        }
    }

    private func makeResult(_ original: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(
                    getVisibleRewritePresets(
                        hiddenIDs: decodeIDSet(storedHiddenPresets), customInstruction: customInstruction),
                    id: \.self
                ) { preset in
                    Button(getRewritePresetTitle(preset, customName: customName)) { store.select(preset) }
                        .buttonStyle(.plain)
                        .modifier(RewritePill(isSelected: preset == store.preset))
                }
                Spacer()
                if store.isWorking { ProgressView().controlSize(.small) }
            }
            if isEditing {
                // A closure, not `store.edit`: Swift 6.3's compiler crashes passing a method as this setter.
                TextEditor(text: Binding(get: { store.answer }, set: { store.edit($0) }))
                    .scrollContentBackground(.hidden)
                    .frame(height: 160)
            } else {
                ScrollView {
                    makeAnswer(original)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.never)
                .frame(height: 160)
            }
            HStack {
                Text(isEditing ? "Esc stops editing" : "Return replaces · Tab switches style · Esc cancels")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                // Not `replacement`, which an emptied edit turns nil, leaving no way out of or back into the editor.
                Button(isEditing ? "Done" : "Edit") { isEditing.toggle() }
                    .disabled(store.isWorking || store.failure != nil)
                Button("Copy") { store.apply(shouldPaste: false) }
                    .disabled(store.replacement == nil)
                // Off while editing, so Return adds a line instead of replacing.
                Button("Replace") { store.apply(shouldPaste: true) }
                    .keyboardShortcut(isEditing ? nil : .defaultAction)
                    .disabled(store.replacement == nil)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.tab) {
            guard !isEditing else { return .ignored }
            store.selectNext()
            return .handled
        }
        .onKeyPress(.escape) {
            if isEditing {
                isEditing = false
            } else {
                store.close()
            }
            return .handled
        }
        .onAppear { isFocused = true }
        // A new selection or style starts from the model's result, not the editor.
        .onChange(of: store.original) { isEditing = false }
        .onChange(of: store.preset) { isEditing = false }
    }

    @ViewBuilder private func makeAnswer(_ original: String) -> some View {
        if let failure = store.failure {
            Text(failure).foregroundStyle(.orange)
        } else if store.isWorking, store.answer.isEmpty {
            Text("Rewriting…").foregroundStyle(.secondary)
        } else if store.preset.shouldShowChanges, let replacement = store.replacement {
            Text(makeChangesText(separateRewriteReplacements(getRewriteChanges(from: original, to: replacement))))
        } else {
            Text(store.answer)
        }
    }
}

private func makeChangesText(_ changes: [RewriteChange]) -> AttributedString {
    changes.reduce(into: AttributedString()) { text, change in
        var piece = AttributedString(change.text)
        switch change.kind {
        case .same: break
        case .removed:
            piece.strikethroughStyle = .single
            piece.foregroundColor = .red.opacity(0.8)
        case .added: piece.foregroundColor = .green
        }
        text += piece
    }
}

private struct RewritePill: ViewModifier {
    let isSelected: Bool

    func body(content: Content) -> some View {
        content
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(isSelected ? AnyShapeStyle(.background) : AnyShapeStyle(.primary))
            .background(isSelected ? Color.primary : Color.primary.opacity(0.07), in: Capsule())
            .contentShape(Capsule())
    }
}

private let appleIntelligenceSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension")

private struct RewriteUnavailableView: View {
    var body: some View {
        let reason = getRewriteUnavailableReason() ?? .unknown
        WidgetPrompt(systemImage: NotchWidget.rewrite.systemImage, message: getRewriteUnavailableMessage(reason)) {
            if canEnableRewriteInSettings(reason), let appleIntelligenceSettingsURL {
                Button("Open System Settings") { NSWorkspace.shared.open(appleIntelligenceSettingsURL) }
            }
            Text("Or add an OpenRouter key in Settings → Widgets → Rewrite to use it without Apple Intelligence.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }
}

private struct RewriteSettings: View {
    private var store = RewriteStore.shared
    @AppStorage(hiddenPresetsKey) private var storedHiddenPresets = ""
    @AppStorage(customNameKey) private var customName = ""
    @AppStorage(customInstructionKey) private var customInstruction = ""
    @AppStorage(openRouterModelKey) private var openRouterModel = ""
    @AppStorage(shouldFixCapitalizationKey) private var shouldFixCapitalization = false
    @State private var draftKey = ""
    @State private var hasRemoveFailed = false
    @State private var hasSaveFailed = false

    var body: some View {
        Form {
            if !store.isAvailable, let reason = getRewriteUnavailableReason() {
                Section("Unavailable") {
                    Text(getRewriteUnavailableMessage(reason))
                    Text("Add an OpenRouter key below to use Rewrite without Apple Intelligence.")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                LabeledContent("Shortcut") {
                    HotKeyRecorder(storageKey: getWidgetHotKeyKey(widgetID: NotchWidget.rewrite.id))
                }
                // Access can change in System Settings at any time, so the status re-checks while shown.
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if AXIsProcessTrusted() {
                        Label("Accessibility access is on.", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("Rewrite sends ⌘C and ⌘V to the app you're in, which needs Accessibility access.")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Open Accessibility Settings", action: openAccessibilitySettings)
                        }
                    }
                }
                .font(.caption)
            } footer: {
                Text(
                    """
                    Select text in any app and press the shortcut. Rewrite proofreads or restyles it, and Return pastes the result \
                    over your selection. Your clipboard is put back afterwards.
                    """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("API key") {
                    if store.hasOpenRouterKey {
                        Button("Remove Key", role: .destructive) { hasRemoveFailed = !store.removeOpenRouterKey() }
                    } else {
                        HStack {
                            SecureField("API key", text: $draftKey, prompt: Text("sk-or-…"))
                                .labelsHidden()
                                .onSubmit(saveKey)
                            Button("Save", action: saveKey)
                                .disabled(draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
                if store.hasOpenRouterKey, hasRemoveFailed {
                    Text("Couldn't remove the key from your Keychain, so Rewrite still uses it.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if !store.hasOpenRouterKey, hasSaveFailed {
                    Text("Couldn't save the key to your Keychain. Unlock it and try again.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                TextField("Model", text: $openRouterModel, prompt: Text(defaultOpenRouterModel))
            } header: {
                Text("OpenRouter")
            } footer: {
                Text(
                    """
                    Optional. Without a key, Rewrite uses Apple Intelligence on this Mac and nothing is sent online. With \
                    one, the text you rewrite goes to OpenRouter and the model you name, which corrects grammar far more \
                    reliably. The key is kept in your Keychain. [Get a key](https://openrouter.ai/keys) · \
                    [Browse models](https://openrouter.ai/models)
                    """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Section("Styles") {
                ForEach(RewritePreset.allCases.filter { $0 != .custom }, id: \.self) { preset in
                    Toggle(getRewritePresetTitle(preset, customName: ""), isOn: makeVisibilityBinding(for: preset))
                }
                Toggle("Fix capitalization when proofreading", isOn: $shouldFixCapitalization)
            }
            Section {
                TextField("Name", text: $customName, prompt: Text("Pirate"))
                TextField(
                    "Instruction", text: $customInstruction, prompt: Text("Rewrite it the way a pirate would say it."),
                    axis: .vertical)
            } header: {
                Text("Your own style")
            } footer: {
                Text("Shown after the others once it has an instruction.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func saveKey() {
        // The draft stays after a failure, so the user can retry without pasting again.
        hasSaveFailed = !store.saveOpenRouterKey(draftKey)
        guard !hasSaveFailed else { return }
        draftKey = ""
    }

    private func makeVisibilityBinding(for preset: RewritePreset) -> Binding<Bool> {
        Binding(
            get: { !decodeIDSet(storedHiddenPresets).contains(preset.rawValue) },
            set: { isVisible in
                var hiddenIDs = decodeIDSet(storedHiddenPresets)
                if isVisible {
                    hiddenIDs.remove(preset.rawValue)
                } else {
                    hiddenIDs.insert(preset.rawValue)
                }
                storedHiddenPresets = encodeIDSet(hiddenIDs)
            })
    }
}
