import SherpaAppChat
import SwiftUI

/// The chat settings: the provider and its key, the server of an OpenAI-compatible provider, and
/// how long saved chats stay (ADR-0012 "키", "대화 기록").
struct ChatSettingsView: View {
    let model: ChatScreenModel
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var keyRefused = false
    @State private var baseURL = ""
    @State private var baseURLRefused = false
    @State private var removesKey = false
    @State private var deletesAll = false
    @State private var retentionAsk: ChatRetentionChange?
    @State private var showsDetails = false

    var body: some View {
        let shot = model.shot
        VStack(spacing: 0) {
            Form {
                if let notice = shot.notice {
                    Section {
                        ChatNoticeRow(symbol: "exclamationmark.triangle", text: notice.sentence) {
                            Button("Dismiss") { model.desk.dismissNotice() }
                        }
                    }
                }
                Section("AI provider") {
                    Picker(
                        "Provider",
                        selection: Binding(
                            get: { model.shot.provider }, set: { if let chosen = $0 { model.desk.choose(chosen) } })
                    ) {
                        if shot.provider == nil {
                            Text("Choose…").tag(ChatProvider?.none)
                        }
                        ForEach(ChatProvider.allCases, id: \.self) { provider in
                            Text(provider.title).tag(ChatProvider?.some(provider))
                        }
                    }
                    if let provider = shot.provider {
                        if provider == .openAICompatible { serverRows(shot) }
                        keyRows(shot, provider)
                    }
                }
                Section("Saved chats") {
                    Picker(
                        "Keep each chat for",
                        selection: Binding(get: { model.shot.retention }, set: { model.desk.changeRetention(to: $0) })
                    ) {
                        ForEach(ChatRetention.allCases, id: \.self) { retention in
                            Text(retention.title).tag(retention)
                        }
                    }
                    LabeledContent(shot.entries.count == 1 ? "1 chat saved" : "\(shot.entries.count) chats saved") {
                        Button("Delete All Chats…", role: .destructive) { deletesAll = true }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                HelpLink { showsDetails = true }
                    .help("What is sent, what it costs and what is kept")
                    .popover(isPresented: $showsDetails, arrowEdge: .top) {
                        ChatPrivacyDetails(destination: shot.address?.destination, retention: shot.retention)
                    }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 540, height: 470)
        .onAppear { baseURL = model.shot.baseURL }
        .onChange(of: shot.baseURL) { _, saved in baseURL = saved }
        .onChange(of: shot.provider) {
            key = ""
            keyRefused = false
        }
        .onChange(of: shot.pendingRetention, initial: true) { _, pending in retentionAsk = pending }
        .confirmationDialog("Remove the API key?", isPresented: $removesKey) {
            Button("Remove", role: .destructive) {
                if let provider = model.shot.provider { model.desk.removeKey(for: provider) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The saved chats of this provider stay and can be read. They go on once a key is entered again.")
        }
        .confirmationDialog("Delete all saved chats?", isPresented: $deletesAll) {
            Button("Delete All", role: .destructive) { model.desk.deleteAll() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every chat saved on this Mac is deleted, the open one too. This cannot be undone.")
        }
        // A shorter period says how many chats it deletes before it changes anything
        // (ADR-0012 "보관 기한").
        .alert(
            "Keep each chat for \(retentionAsk?.retention.title ?? "")?",
            isPresented: Binding(get: { retentionAsk != nil }, set: { if !$0 { retentionAsk = nil } }),
            presenting: retentionAsk
        ) { ask in
            Button(ask.expired == 1 ? "Delete 1 Chat" : "Delete \(ask.expired) Chats", role: .destructive) {
                model.desk.confirmRetention()
            }
            Button("Cancel", role: .cancel) { model.desk.cancelRetention() }
        } message: { ask in
            Text(
                ask.expired == 1
                    ? "1 saved chat is older than that and is deleted now. This cannot be undone."
                    : "\(ask.expired) saved chats are older than that and are deleted now. This cannot be undone.")
        }
    }

    @ViewBuilder
    private func serverRows(_ shot: ChatDeskSnapshot) -> some View {
        TextField("Base URL", text: $baseURL, prompt: Text("https://models.example/v1"))
            .onSubmit { saveBaseURL() }
        HStack(alignment: .firstTextBaseline) {
            Text(
                baseURLRefused
                    ? "Enter an https address with no user name, query or fragment."
                    : "Changing the server removes the key stored for the server before."
            )
            .font(.footnote)
            .foregroundStyle(baseURLRefused ? Color.red : Color.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Save") { saveBaseURL() }
                .disabled(baseURL.trimmingCharacters(in: .whitespacesAndNewlines) == shot.baseURL)
        }
    }

    /// The screen shows whether a key is stored and never the key (ADR-0012 "바꾸기와 지우기").
    @ViewBuilder
    private func keyRows(_ shot: ChatDeskSnapshot, _ provider: ChatProvider) -> some View {
        if let status = shot.keys[provider] {
            LabeledContent("API key") {
                Text(status.title).foregroundStyle(.secondary)
            }
            HStack {
                SecureField(
                    "New key", text: $key,
                    prompt: Text(status == .saved ? "A new key replaces the stored one" : "Paste your key")
                )
                .labelsHidden()
                .onSubmit { saveKey(provider) }
                Button(status == .saved ? "Replace" : "Save") { saveKey(provider) }
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Remove", role: .destructive) { removesKey = true }
                    .disabled(status != .saved)
            }
            if keyRefused {
                Text("An API key is up to 512 characters, with no spaces.").font(.footnote).foregroundStyle(.red)
            } else if provider == .openAICompatible {
                Text("A server that needs no key works without one.").font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            LabeledContent("API key") {
                Text(provider == .openAICompatible ? "Save the server's address first" : "Checking…")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func saveBaseURL() {
        baseURLRefused = !model.desk.setBaseURL(baseURL)
    }

    private func saveKey(_ provider: ChatProvider) {
        // Return in an empty field saves nothing, and refuses nothing.
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        keyRefused = !model.desk.saveKey(key, for: provider)
        if !keyRefused { key = "" }
    }
}

/// The models of the open chat's provider, as it lists them, and a field for a model it does
/// not list (ADR-0012 "비용과 모델 선택").
struct ChatModelPicker: View {
    let model: ChatScreenModel
    let done: () -> Void
    @State private var filter = ""
    @State private var typed = ""

    var body: some View {
        let chat = model.shot.chat
        let list = chat?.models ?? .notAsked
        VStack(alignment: .leading, spacing: 10) {
            Text("Model").font(.headline)
            if case .asking = list {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Asking the provider…").foregroundStyle(.secondary)
                }
            }
            if case let .listed(models, truncated) = list, !models.isEmpty {
                TextField("Filter", text: $filter)
                let shown = models.filter { filter.isEmpty || $0.id.localizedCaseInsensitiveContains(filter) }
                List(shown, id: \.id) { listed in
                    Button {
                        choose(listed)
                    } label: {
                        HStack {
                            Text(listed.id).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            if listed == chat?.model { Image(systemName: "checkmark") }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .frame(height: 220)
                if truncated {
                    note("The provider has more models than this list holds. Type the id of one that is missing.")
                }
            }
            if let sentence = list.sentence { note(sentence) }
            HStack {
                TextField("Model id", text: $typed).onSubmit { useTyped() }
                Button("Use") { useTyped() }.disabled(typedModel == nil)
            }
            HStack {
                Button("Ask the Provider Again") { model.desk.listModels() }.disabled(list == .asking)
                Spacer()
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    private var typedModel: ChatModel? {
        ChatModel(typed.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func choose(_ chosen: ChatModel) {
        model.desk.choose(chosen)
        done()
    }

    private func useTyped() {
        if let typedModel { choose(typedModel) }
    }
}

/// Asked once for each provider, and for each server of the person's own, before the first
/// turn goes there (ADR-0012 "개인정보", "동의와 안내"). Continue is not the default button: the
/// Return that sent the message must not also answer this.
struct ChatConsentView: View {
    let consent: ChatScreenModel.Consent
    let retention: ChatRetention
    let agree: () -> Void
    let decline: () -> Void
    @State private var showsDetails = false

    var body: some View {
        let destination = consent.address.destination
        VStack(alignment: .leading, spacing: 12) {
            Text("Send this conversation to \(destination)?").font(.headline)
            Text("This conversation, and what Sherpa reads of your mail and messages for it, goes to \(destination).")
                .fixedSize(horizontal: false, vertical: true)
            Text("Chats are kept encrypted on this Mac for \(retention.title) after their last turn.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                HelpLink { showsDetails = true }
                    .help("What is sent, what it costs and what is kept")
                    .popover(isPresented: $showsDetails, arrowEdge: .top) {
                        ChatPrivacyDetails(destination: destination, retention: retention)
                    }
                Spacer()
                Button("Cancel", role: .cancel) { decline() }.keyboardShortcut(.cancelAction)
                Button("Continue") { agree() }
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// Shown before a link of an answer opens: the whole address, as the browser will get it
/// (ADR-0012 "위험" 2).
struct ChatLinkView: View {
    let link: ChatScreenModel.Link
    let open: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Open this link in your browser?").font(.headline)
            Text("The model wrote this address. Open it only if you know where it leads.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(link.url.absoluteString)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(maxHeight: 130)
            .fixedSize(horizontal: false, vertical: true)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { cancel() }.keyboardShortcut(.cancelAction)
                Button("Open Link") { open() }
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

/// What a person may want to know before a conversation leaves this Mac, and what stays on it.
/// It sits behind a help button, so that no window is covered with explanation (ADR-0012
/// 결정 6).
struct ChatPrivacyDetails: View {
    let destination: String?
    let retention: ChatRetention

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            detail(
                "What is sent",
                "Your messages, Sherpa's instructions and tool definitions, and the results of the tools the model "
                    + "calls go to \(destination ?? "the provider you choose"). Tool results can hold the text of "
                    + "your mail, iMessage and KakaoTalk messages, what others wrote included, and your events and "
                    + "reminders.")
            detail(
                "What the provider keeps",
                "Sherpa asks OpenAI and Google not to store the conversation. A provider may still keep requests "
                    + "for a time, for example to watch for abuse. Sherpa cannot change that; the provider's terms "
                    + "say what it does.")
            detail(
                "Cost",
                "The chat uses your own API key, and the provider bills your account. Sherpa shows the tokens of "
                    + "each turn, not a price.")
            detail(
                "What stays on this Mac",
                "Each chat is saved encrypted in Library/Application Support/Sherpa/chats of your home folder, "
                    + "and its key is in the keychain of this Mac only. The files are marked to stay out of Time "
                    + "Machine backups; a local snapshot can hold a deleted chat for up to a day, still encrypted. "
                    + "A chat is deleted \(retention.title) after its last turn. You can delete one chat in the "
                    + "list, or all of them in the settings.")
        }
        .padding(16)
        .frame(width: 440, alignment: .leading)
    }

    private func detail(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline).fontWeight(.semibold)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What "Connect an AI" means: the help of the first screen's chat tile.
struct ChatGuide: View {
    static let unavailable =
        "Sherpa keeps an API key only in the keychain of this Mac, and this build is signed without the "
        + "provisioning profile that lets it use that keychain. It keeps a key nowhere else. MCP is not affected."

    let shot: ChatDeskSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Chat with an AI").font(.headline)
                Text(
                    shot.availability == .unavailable
                        ? Self.unavailable
                        : "Choose a provider and enter your own API key. The AI answers in Sherpa's chat window "
                            + "and uses Sherpa's tools for your calendar, reminders, mail and messages. A change "
                            + "waits until you allow it, and nothing is sent to a provider before you agree."
                )
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding([.horizontal, .top], 16)
            .frame(width: 440, alignment: .leading)
            if shot.availability != .unavailable {
                ChatPrivacyDetails(destination: shot.address?.destination, retention: shot.retention)
            } else {
                Spacer().frame(height: 16)
            }
        }
    }
}
