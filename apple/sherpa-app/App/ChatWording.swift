import Foundation
import SherpaAppChat
import SherpaAppServer

// What the chat window says. A code of the core, of the provider or of the keychain is never
// shown alone: each has a sentence, and a number follows only where it helps to look it up.

extension ChatProvider {
    var title: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openai: "OpenAI"
        case .google: "Google"
        case .openAICompatible: "OpenAI-compatible server"
        }
    }
}

extension ChatAddress {
    /// Where a conversation goes, as the person is asked about it: the provider, or the origin of
    /// their own server (ADR-0012 "개인정보").
    var destination: String {
        if case let .openAICompatible(origin) = keySlot { return origin.value }
        return provider.title
    }
}

extension ChatRetention {
    var title: String {
        switch self {
        case .oneDay: "1 day"
        case .sevenDays: "7 days"
        case .thirtyDays: "30 days"
        case .ninetyDays: "90 days"
        }
    }
}

extension SecretStoreError {
    var sentence: String {
        switch self {
        case .locked: "The keychain is locked."
        case .unavailable: "This build cannot use the keychain."
        case .malformed: "The keychain holds something Sherpa did not write."
        case let .failed(status): "The keychain failed (status \(status))."
        }
    }
}

extension ChatRecordFailure {
    var sentence: String {
        switch self {
        case .format, .contents, .tooLarge: "It is not a chat Sherpa can read."
        case .version: "It was saved by a newer version of Sherpa."
        case .authentication: "It was sealed with another key, or it was changed."
        }
    }
}

extension ChatHistoryFailure {
    var sentence: String {
        switch self {
        case let .key(error): error.sentence
        case .noKey: "The key of the saved chats is gone, so they cannot be opened."
        case .folder: "The chats folder is not one Sherpa made, so Sherpa does not use it."
        case let .io(_, code): "The chats folder could not be used (error \(code))."
        case let .record(failure): failure.sentence
        case .notFound: "That chat is no longer saved."
        }
    }
}

extension ChatErrorCode {
    var sentence: String {
        switch self {
        case .invalidMessage: "The Sherpa core did not accept the request."
        case .busy: "The chat is still busy with a turn."
        case .egressDenied: "Sherpa blocked a request to an address the chat may not reach."
        case .network: "The provider could not be reached. Check the network connection."
        case .timeout: "The provider did not answer in time."
        case .providerCertificate: "The server's certificate is not trusted."
        case .providerAuth: "The provider rejected the API key."
        case .providerRateLimited: "The provider is limiting requests. Try again later."
        case .providerUnavailable: "The provider is unavailable right now."
        case .providerRejected: "The provider rejected the request."
        case .providerInvalidResponse: "The provider's answer could not be read."
        case .conversationLimit: "The conversation has reached its size limit."
        case .chatStateInvalid: "What was saved of this chat cannot be continued."
        case .chatStateMismatch: "This chat was saved for another provider, server or model."
        case .internal: "Something went wrong inside Sherpa."
        }
    }

    /// The sentence, with the provider's HTTP status when it gave one.
    func sentence(status: Int?) -> String {
        guard let status else { return sentence }
        return "\(sentence) (HTTP \(status))"
    }
}

extension ChatSendProblem {
    var sentence: String {
        switch self {
        case .noKey: "No API key is stored for this provider."
        case let .keychain(error): error.sentence
        case .text: "The message is empty or longer than 64 KiB."
        case .noModel: "Choose a model first."
        case .noChannel(.coreNotReady): "The Sherpa core is not ready."
        case .noChannel(.shuttingDown): "Sherpa is shutting down."
        case .channelEnded: "The Sherpa core closed the chat before the message went. Send it again."
        case let .record(failure): "The saved chat could not be read again. \(failure.sentence)"
        case .stateTooLarge: "What was saved of this chat is too large to continue."
        case .nothingToResend: "There is nothing to send again."
        case .stopped: "This chat takes no more messages."
        }
    }
}

extension ChatChannelEnd {
    var sentence: String {
        switch self {
        case .closedByCore(reason: "chat_limit"): "Too many chats are running. Wait for one to end and send again."
        case .closedByCore: "The Sherpa core closed the chat. It continues from what was saved when you send again."
        case .coreEnded: "The Sherpa core stopped. The chat continues from what was saved when you send again."
        case .shuttingDown: "Sherpa is shutting down."
        case .slowConsumer: "The chat received more than Sherpa holds. It continues from what was saved."
        }
    }
}

extension ChatNotice {
    var sentence: String {
        switch self {
        case let .failed(failure): failure.code.sentence(status: failure.status)
        case let .notSent(problem): problem.sentence
        case let .channelEnded(end): end.sentence
        case .defect: "Sherpa could not read what its core wrote. The chat continues from what was saved."
        }
    }

    /// Whether the settings are where the person puts this right: a key is missing or was rejected.
    var pointsToSettings: Bool {
        switch self {
        case let .failed(failure): failure.code == .providerAuth
        case .notSent(.noKey): true
        default: false
        }
    }
}

extension ChatTurnEnding {
    var sentence: String {
        switch self {
        case .done(.stop): "The turn ended."
        case .done(.length): "The answer was cut at the model's output limit."
        case .done(.contentFilter): "The provider withheld the answer."
        case .done(.stepLimit): "The turn stopped at its limit of steps."
        case .done(.aborted): "Stopped."
        case .done(.other): "The turn ended early."
        case let .failed(code, status): code.sentence(status: status)
        case .interrupted: "Interrupted before the answer was complete."
        }
    }
}

extension ChatToolStatus {
    var title: String {
        switch self {
        case .started: "Running"
        case .succeeded: "Done"
        case .failed: "Failed"
        case .partial: "Partly done"
        case .uncertain: "May have happened"
        case .declined: "Declined"
        case .withdrawn: "Cancelled"
        }
    }

    var symbol: String {
        switch self {
        case .started: "circle.dotted"
        case .succeeded: "checkmark.circle"
        case .failed: "xmark.circle"
        case .partial, .uncertain: "exclamationmark.circle"
        case .declined, .withdrawn: "minus.circle"
        }
    }
}

extension ChatSessionStop {
    var sentence: String {
        switch self {
        case .full: "This chat is full. Start a new chat to go on."
        case let .stateRefused(code): "This chat can be read, but not continued. \(code.sentence)"
        case .closed: "This chat is closed."
        }
    }
}

extension ChatReadOnly {
    var sentence: String {
        switch self {
        case .movedOrigin: "This chat went to a server the settings no longer name. It can be read, not continued."
        case .noKey: "No API key is stored for this chat's provider. Enter one in the settings to go on."
        }
    }
}

extension ChatKeyStatus {
    /// The screen never shows a key, only whether one is stored (ADR-0012 "바꾸기와 지우기").
    var title: String {
        switch self {
        case .saved: "Saved"
        case .missing: "None"
        case let .unreadable(error): error.sentence
        }
    }
}

extension ChatDeskNotice {
    var sentence: String {
        switch self {
        case let .keyNotSaved(error): "The key was not saved. \(error.sentence)"
        case let .keyNotRemoved(error): "The key was not removed. \(error.sentence)"
        case let .chatNotOpened(failure): "The chat could not be opened. \(failure.sentence)"
        case let .chatNotDeleted(failure): "The chat was not deleted. \(failure.sentence)"
        case let .chatsNotDeleted(failure): "The chats were not deleted. \(failure.sentence)"
        case let .retentionNotChanged(failure): "The period was not changed. \(failure.sentence)"
        }
    }
}

extension ChatModelList {
    /// What the model list says when it shows no models.
    var sentence: String? {
        switch self {
        case .notAsked: "The provider has not been asked for its models yet."
        case .asking: nil
        case let .listed(models, _): models.isEmpty ? "The provider lists no models." : nil
        case let .failed(failure):
            failure.status == 404
                ? "This server does not list its models. Type the id of the model to use."
                : failure.code.sentence(status: failure.status)
        case let .notSent(problem): problem.sentence
        }
    }
}
