import CryptoKit
import Darwin
import Foundation
import SherpaAppConnection
import Testing

@testable import SherpaAppChat

private let backupMark = "com.apple.metadata:com_apple_backup_excludeItem"
private let day: Int64 = 24 * 60 * 60 * 1_000

// MARK: what the tests stand the store on

/// The lines the store logged, in order.
final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String] = []

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return kept
    }

    var logger: SherpaLogger {
        SherpaLogger(threshold: .debug) { [self] _, line in
            lock.lock()
            defer { lock.unlock() }
            kept.append(line)
        }
    }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_796_000_000)

    var now: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return date
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            date = newValue
        }
    }
}

/// A secret store that counts its reads and runs a closure just before it deletes.
private final class WatchedSecretStore: SecretStore, @unchecked Sendable {
    let inner = InMemorySecretStore()
    private let lock = NSLock()
    private var counted = 0
    private var beforeDelete: (@Sendable () -> Void)?

    var reads: Int {
        lock.lock()
        defer { lock.unlock() }
        return counted
    }

    func onDelete(_ body: @escaping @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        beforeDelete = body
    }

    func read(_ name: SecretName) throws(SecretStoreError) -> Data? {
        lock.lock()
        counted += 1
        lock.unlock()
        return try inner.read(name)
    }

    func add(_ value: Data, as name: SecretName) throws(SecretStoreError) -> Bool { try inner.add(value, as: name) }
    func write(_ value: Data, as name: SecretName) throws(SecretStoreError) { try inner.write(value, as: name) }

    func delete(_ name: SecretName) throws(SecretStoreError) {
        lock.lock()
        let body = beforeDelete
        lock.unlock()
        body?()
        try inner.delete(name)
    }

    func accounts(of service: String) throws(SecretStoreError) -> [String] { try inner.accounts(of: service) }
}

private final class Names: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String]?

    var value: [String]? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return kept
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            kept = newValue
        }
    }
}

/// A home that holds no folder yet, a keychain in memory, a clock and the log.
struct History: Sendable {
    let root: String
    let folder: String
    let secrets = InMemorySecretStore()
    let lines = LogLines()
    let clock = TestClock()

    init() throws {
        var template = Array((NSTemporaryDirectory() + "sherpa-chats.XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else { throw POSIXError(.EIO) }
        root = String(cString: made)
        folder = root + "/Sherpa/chats"
    }

    /// The store as a new run of the app makes it: it has read no key yet.
    func store(secrets other: (any SecretStore)? = nil) -> ChatHistoryStore {
        ChatHistoryStore(
            folder: folder, keys: HistoryKeyStore(store: other ?? secrets), log: lines.logger,
            now: { [clock] in clock.now })
    }

    /// The folder as a run before this one left it, without a chat.
    func makeFolder(mode: Int = 0o700) throws {
        try FileManager.default.createDirectory(
            atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
    }

    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted() }
    var now: Int64 { ChatHistoryStore.timestamp(clock.now) }

    func path(_ id: ChatRecordID) -> String { folder + "/" + id.fileName }
    func bytes(_ id: ChatRecordID) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path(id))) }
    func put(_ bytes: Data, as name: String) throws { try bytes.write(to: URL(fileURLWithPath: folder + "/" + name)) }
    func put(_ bytes: Data, as id: ChatRecordID) throws { try put(bytes, as: id.fileName) }

    /// A file under a chat's name that is no saved chat, last changed that long before now.
    func putGarbage(as id: ChatRecordID, age: Int64) throws {
        try put(Data("not a saved chat".utf8), as: id)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: Double(now - age) / 1_000)], ofItemAtPath: path(id))
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }
}

private func status(_ path: String) -> stat? {
    var status = stat()
    return lstat(path, &status) == 0 ? status : nil
}

private func mode(_ path: String) -> mode_t? { status(path).map { $0.st_mode & 0o7777 } }

private func hasBackupMark(_ path: String) -> Bool { getxattr(path, backupMark, nil, 0, 0, XATTR_NOFOLLOW) > 0 }

private func sorted(_ entries: [(ChatRecordID, ChatRecordFailure)]) -> [ChatRecordEntry] {
    entries.sorted { $0.0.fileName < $1.0.fileName }.map { .unreadable($0.0, $0.1) }
}

// MARK: saving (ADR-0012 "위치와 쓰기", "백업 제외")

@Test func savesAChatAsOnePrivateSealedFileKeptOutOfBackups() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let record = sampleRecord()
    try store.save(record)

    #expect(history.names == [record.id.fileName])
    #expect(mode(history.root + "/Sherpa") == 0o700)
    #expect(mode(history.folder) == 0o700)
    #expect(mode(history.path(record.id)) == 0o600)
    #expect(hasBackupMark(history.folder))
    #expect(hasBackupMark(history.path(record.id)))
    #expect(history.secrets.names == [SecretName(service: "sherpa.chat-history", account: "key")])
    #expect(try store.record(record.id) == record)
    // A later run of the app opens it with the key the keychain holds.
    #expect(try history.store().record(record.id) == record)

    let onDisk = try history.bytes(record.id)
    #expect(try ChatRecordFile.header(onDisk).id == record.id)
    #expect(onDisk.range(of: Data("치과".utf8)) == nil)
    #expect(onDisk.range(of: Data(sampleState.utf8)) == nil)
    let line = try #require(history.lines.all.last)
    #expect(line.hasPrefix("debug [app:history:save] bytes=\(onDisk.count) ms="))
}

@Test func writesOverAChatWithAWholeNewFile() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    var record = sampleRecord()
    try store.save(record)
    let first = try #require(status(history.path(record.id)))
    let firstBytes = try history.bytes(record.id)

    record.transcript.items.append(.person("하나 더"))
    record.lastTurn += 60_000
    try store.save(record)
    let second = try #require(status(history.path(record.id)))
    #expect(history.names == [record.id.fileName])
    #expect(second.st_ino != first.st_ino)
    #expect(second.st_mode & 0o7777 == 0o600)
    // A new file is a new inode without the mark, so each save marks again.
    #expect(hasBackupMark(history.path(record.id)))
    #expect(try store.record(record.id) == record)
    #expect(try history.bytes(record.id) != firstBytes)

    // The same chat saved again is other bytes: each save seals with new nonces.
    let secondBytes = try history.bytes(record.id)
    try store.save(record)
    #expect(try history.bytes(record.id) != secondBytes)
    #expect(try history.bytes(record.id).count == secondBytes.count)
    #expect(history.secrets.names.count == 1)
}

@Test(arguments: [SecretStoreError.locked, .unavailable, .failed(-50)])
func savesNoChatWhileTheKeychainCannotAnswer(failure: SecretStoreError) throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    history.secrets.failure = failure
    #expect(throws: ChatHistoryFailure.key(failure)) { try store.save(sampleRecord()) }
    // Nothing is written in the clear instead, and no folder is made for nothing.
    #expect(status(history.root + "/Sherpa") == nil)
    #expect(history.lines.all == ["error [app:history:save] failure stage=key \(failure.logFields)"])

    // The next save, when the keychain answers again, writes the chat.
    history.secrets.failure = nil
    let record = sampleRecord()
    try store.save(record)
    #expect(try store.record(record.id) == record)
}

@Test func leavesNoHalfWrittenFileWhenASaveFails() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let kept = sampleRecord()
    try store.save(kept)
    // A folder stands under the chat's name, so the new file cannot take the name.
    let record = sampleRecord()
    try FileManager.default.createDirectory(atPath: history.path(record.id), withIntermediateDirectories: false)
    #expect(throws: ChatHistoryFailure.io(.rename, errno: EISDIR)) { try store.save(record) }
    #expect(history.names == [kept.id.fileName, record.id.fileName].sorted())
    #expect(history.lines.all.last == "error [app:history:save] failure reason=io step=rename errno=\(EISDIR)")
    #expect(try store.record(kept.id) == kept)
}

@Test func savesFromManyThreadsEndAsWholeFilesUnderOneKey() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let records = (0..<8).map { _ in sampleRecord() }
    DispatchQueue.concurrentPerform(iterations: records.count * 2) { index in
        try? store.save(records[index % records.count])
    }
    #expect(history.names == records.map(\.id.fileName).sorted())
    for record in records {
        #expect(try store.record(record.id) == record)
    }
    #expect(history.secrets.names.count == 1)
}

// MARK: the list (ADR-0012 "암호화와 키", "위치와 쓰기")

@Test func listsTheLatestTurnFirstAndTheFilesItCannotOpenLast() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let old = sampleRecord(lastTurn: 1_000, transcript: sampleTranscript(first: "오래된 대화"))
    let new = sampleRecord(lastTurn: 3_000, address: .google, transcript: sampleTranscript(first: "새 대화"))
    let middle = sampleRecord(lastTurn: 2_000)
    for record in [old, new, middle] {
        try store.save(record)
    }
    let chats: [ChatRecordEntry] = [
        .chat(new.id, lastTurn: 3_000, new.summary), .chat(middle.id, lastTurn: 2_000, middle.summary),
        .chat(old.id, lastTurn: 1_000, old.summary),
    ]
    #expect(try store.entries() == chats)
    #expect(
        new.summary
            == ChatRecordSummary(title: "새 대화", address: .google, model: try #require(ChatModel("claude-sonnet-5-5"))))
    #expect(chats.map(\.id) == [new.id, middle.id, old.id])
    #expect(!history.lines.all.contains { $0.contains("app:history:list") })

    // A file that was changed, one of a later format, and another chat's file under this name.
    let changed = sampleRecord()
    try store.save(changed)
    var changedBytes = try history.bytes(changed.id)
    changedBytes[50] ^= 0x01
    try history.put(changedBytes, as: changed.id)
    let later = sampleRecord()
    try store.save(later)
    var laterBytes = try history.bytes(later.id)
    laterBytes[10] = 9
    try history.put(laterBytes, as: later.id)
    let stray = ChatRecordID()
    try history.put(try history.bytes(old.id), as: stray)
    let cut = sampleRecord()
    try store.save(cut)
    try history.put(try history.bytes(cut.id).dropLast(), as: cut.id)
    // What is not named as a chat is not listed.
    try history.put(Data("x".utf8), as: "notes.txt")
    try history.put(try history.bytes(old.id), as: old.id.fileName + ".bak")

    let unreadable = sorted([
        (changed.id, .authentication), (later.id, .version(9)), (stray, .format), (cut.id, .format),
    ])
    #expect(try store.entries() == chats + unreadable)
    #expect(history.lines.all.last == "warn [app:history:list] records=3 unreadable=4")
}

@Test func listsTheChatsOfOneMomentInOneOrder() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let records = (0..<5).map { _ in sampleRecord(lastTurn: 7_000) }
    for record in records {
        try store.save(record)
    }
    #expect(try store.entries().map(\.id.fileName) == records.map(\.id.fileName).sorted())
}

/// Drawing the list opens the summary of each chat and no conversation.
@Test func opensNoConversationToListAChat() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let record = sampleRecord()
    try store.save(record)
    var bytes = try history.bytes(record.id)
    bytes[bytes.count - 1] ^= 0x01
    try history.put(bytes, as: record.id)

    #expect(try store.entries() == [.chat(record.id, lastTurn: record.lastTurn, record.summary)])
    #expect(throws: ChatHistoryFailure.record(.authentication)) { try store.record(record.id) }
    #expect(history.lines.all.last == "warn [app:history:open] failure reason=record_authentication")
}

@Test func opensNoChatUnderAnotherChatsName() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let record = sampleRecord()
    try store.save(record)
    let stray = ChatRecordID()
    try history.put(try history.bytes(record.id), as: stray)
    #expect(throws: ChatHistoryFailure.record(.format)) { try store.record(stray) }
    #expect(throws: ChatHistoryFailure.notFound) { try store.record(ChatRecordID()) }
    #expect(history.lines.all.last == "warn [app:history:open] failure reason=not_found")
}

/// A saved chat is a regular file the app wrote.
@Test func followsNoLinkAndWaitsForNoPipeUnderAChatsName() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let record = sampleRecord()
    try store.save(record)
    let elsewhere = history.root + "/elsewhere.sherpachat"
    try FileManager.default.moveItem(atPath: history.path(record.id), toPath: elsewhere)
    #expect(symlink(elsewhere, history.path(record.id)) == 0)
    let pipe = ChatRecordID()
    #expect(mkfifo(history.path(pipe), 0o600) == 0)

    #expect(try store.entries() == sorted([(record.id, .format), (pipe, .format)]))
    #expect(throws: ChatHistoryFailure.io(.open, errno: ELOOP)) { try store.record(record.id) }
    #expect(throws: ChatHistoryFailure.record(.format)) { try store.record(pipe) }
    // Deleting the chat deletes the link, and what it points at stays.
    try store.delete(record.id)
    #expect(history.names == [pipe.fileName])
    #expect(status(elsewhere) != nil)
}

@Test func showsChatsAsUnreadableWhenTheirKeyIsGone() throws {
    let history = try History()
    defer { history.remove() }
    let record = sampleRecord()
    try history.store().save(record)
    try history.secrets.delete(HistoryKeyStore.name)

    let store = history.store()
    #expect(try store.entries() == [.unreadable(record.id, .authentication)])
    #expect(throws: ChatHistoryFailure.noKey) { try store.record(record.id) }
    // Reading makes no key.
    #expect(history.secrets.names.isEmpty)
}

// MARK: starting (ADR-0012 "위치와 쓰기", "백업 제외", "지우기")

@Test func makesNoFolderUntilAChatIsSaved() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    #expect(try store.prepare() == ChatHistoryStart())
    #expect(try store.entries() == [])
    #expect(try store.expired(under: .oneDay) == 0)
    let pruned = try store.prune(.oneDay)
    #expect(pruned.deleted == 0)
    #expect(pruned.kept == 0)
    try store.delete(ChatRecordID())
    #expect(throws: ChatHistoryFailure.notFound) { try store.record(ChatRecordID()) }
    #expect(try store.deleteAll() == 0)
    #expect(status(history.root + "/Sherpa") == nil)
    #expect(history.secrets.names.isEmpty)
    #expect(
        history.lines.all.first
            == "info [app:history:prepare] records=0 temporary_deleted=0 orphaned_deleted=0 key=unchecked")
}

@Test func clearsWhatAnEarlierRunLeftHalfWrittenWhenItStarts() throws {
    let history = try History()
    defer { history.remove() }
    let record = sampleRecord()
    try history.store().save(record)
    try history.put(Data("half".utf8), as: record.id.fileName + "." + UUID().uuidString.lowercased() + ".tmp")
    try history.put(Data("half".utf8), as: ChatRecordID().fileName + "." + UUID().uuidString.lowercased() + ".tmp")
    try history.put(Data("x".utf8), as: "notes.txt")
    // The folder was opened to others and lost its mark since.
    #expect(chmod(history.folder, 0o755) == 0)
    #expect(removexattr(history.folder, backupMark, XATTR_NOFOLLOW) == 0)

    let store = history.store()
    #expect(try store.prepare() == ChatHistoryStart(records: 1, temporaryDeleted: 2, orphanedDeleted: 0))
    #expect(history.names == [record.id.fileName, "notes.txt"].sorted())
    #expect(mode(history.folder) == 0o700)
    #expect(hasBackupMark(history.folder))
    #expect(
        history.lines.all.last
            == "info [app:history:prepare] records=1 temporary_deleted=2 orphaned_deleted=0 key=present")
    #expect(try store.record(record.id) == record)
}

/// The keychain works and holds no history key, so nobody can open the saved chats: after the
/// key was deleted, or on a Mac restored from another one's backup (ADR-0012 "암호화와 키").
@Test func deletesTheChatsNoKeyCanOpenWhenItStarts() throws {
    let history = try History()
    defer { history.remove() }
    let first = history.store()
    for _ in 0..<2 {
        try first.save(sampleRecord())
    }
    try history.put(Data("x".utf8), as: "notes.txt")
    try history.secrets.delete(HistoryKeyStore.name)

    #expect(try history.store().prepare() == ChatHistoryStart(records: 0, temporaryDeleted: 0, orphanedDeleted: 2))
    #expect(history.names == ["notes.txt"])
    // It makes no key to find that out.
    #expect(history.secrets.names.isEmpty)
    #expect(
        history.lines.all.last
            == "info [app:history:prepare] records=0 temporary_deleted=0 orphaned_deleted=2 key=absent")
}

/// A keychain that cannot answer says nothing about the key, so nothing is deleted on it.
@Test(arguments: [SecretStoreError.locked, .unavailable, .failed(-50), .malformed])
func deletesNothingWhenItStartsWhileTheKeychainCannotAnswer(failure: SecretStoreError) throws {
    let history = try History()
    defer { history.remove() }
    let record = sampleRecord()
    try history.store().save(record)
    history.secrets.failure = failure

    let store = history.store()
    #expect(try store.prepare() == ChatHistoryStart(records: 1, temporaryDeleted: 0, orphanedDeleted: 0))
    #expect(history.names == [record.id.fileName])
    #expect(
        history.lines.all.last
            == "info [app:history:prepare] records=1 temporary_deleted=0 orphaned_deleted=0 key=unreadable")
    #expect(throws: ChatHistoryFailure.key(failure)) { try store.entries() }
    #expect(throws: ChatHistoryFailure.key(failure)) { try store.record(record.id) }
    // The keychain answers again, and the chat is there.
    history.secrets.failure = nil
    #expect(try store.record(record.id) == record)
}

@Test func deletesNoChatOverAStoredKeyThatIsNoKey() throws {
    let history = try History()
    defer { history.remove() }
    let record = sampleRecord()
    try history.store().save(record)
    try history.secrets.write(Data(repeating: 1, count: 16), as: HistoryKeyStore.name)

    let store = history.store()
    #expect(try store.prepare().records == 1)
    #expect(history.names == [record.id.fileName])
    #expect(throws: ChatHistoryFailure.key(.malformed)) { try store.save(sampleRecord()) }
    #expect(history.names == [record.id.fileName])
}

/// ADR-0012 "암호화와 키": the app reads the key when it first uses it and keeps it in memory.
@Test func readsTheHistoryKeyOnceARun() throws {
    let history = try History()
    defer { history.remove() }
    let watched = WatchedSecretStore()
    let store = history.store(secrets: watched)
    try store.prepare()
    #expect(watched.reads == 0)
    let record = sampleRecord()
    try store.save(record)
    #expect(watched.reads == 1)
    try store.save(record)
    _ = try store.entries()
    _ = try store.record(record.id)
    try store.prepare()
    _ = try store.prune(.ninetyDays)
    #expect(watched.reads == 1)

    let later = history.store(secrets: watched)
    try later.prepare()
    _ = try later.entries()
    _ = try later.record(record.id)
    try later.save(record)
    #expect(watched.reads == 2)
}

// MARK: deleting (ADR-0012 "지우기")

@Test func deletesOneChatAndLeavesTheOthers() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let gone = sampleRecord()
    let kept = sampleRecord()
    try store.save(gone)
    try store.save(kept)
    try store.delete(gone.id)
    #expect(history.names == [kept.id.fileName])
    #expect(history.lines.all.last == "info [app:history:delete] deleted=1")
    #expect(throws: ChatHistoryFailure.notFound) { try store.record(gone.id) }
    // Deleting a chat that is not there succeeds.
    try store.delete(gone.id)
    #expect(history.lines.all.last == "info [app:history:delete] deleted=0")
    #expect(try store.entries() == [.chat(kept.id, lastTurn: kept.lastTurn, kept.summary)])
}

/// "Delete every chat" deletes the key first, so that a file it does not reach can no longer be
/// opened.
@Test func deletesTheKeyBeforeTheFilesOfEveryChat() throws {
    let history = try History()
    defer { history.remove() }
    let watched = WatchedSecretStore()
    let store = history.store(secrets: watched)
    let records = [sampleRecord(), sampleRecord(), sampleRecord()]
    for record in records {
        try store.save(record)
    }
    try history.put(Data("half".utf8), as: records[0].id.fileName + "." + UUID().uuidString.lowercased() + ".tmp")
    try history.put(Data("x".utf8), as: "notes.txt")
    let notReached = try history.bytes(records[0].id)
    let oldKey = try #require(try watched.inner.read(HistoryKeyStore.name))
    let before = history.names
    #expect(before.count == 5)
    let whenTheKeyWent = Names()
    watched.onDelete { whenTheKeyWent.value = history.names }

    #expect(try store.deleteAll() == 3)
    #expect(whenTheKeyWent.value == before)
    #expect(history.names == ["notes.txt"])
    #expect(watched.inner.names.isEmpty)
    #expect(history.lines.all.last == "info [app:history:delete-all] deleted=3")

    // A file it did not reach is opened by no key: not by none, and not by the next one.
    try history.put(notReached, as: records[0].id)
    #expect(throws: ChatHistoryFailure.noKey) { try store.record(records[0].id) }
    let record = sampleRecord()
    try store.save(record)
    #expect(try #require(try watched.inner.read(HistoryKeyStore.name)) != oldKey)
    #expect(throws: ChatHistoryFailure.record(.authentication)) { try store.record(records[0].id) }
    #expect(
        try store.entries() == [
            .chat(record.id, lastTurn: record.lastTurn, record.summary), .unreadable(records[0].id, .authentication),
        ])
    #expect(try history.store(secrets: watched).record(record.id) == record)
}

@Test(arguments: [SecretStoreError.locked, .unavailable, .failed(-50)])
func deletesNoFileWhenTheKeyCannotBeDeleted(failure: SecretStoreError) throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let record = sampleRecord()
    try store.save(record)
    history.secrets.failure = failure
    #expect(throws: ChatHistoryFailure.key(failure)) { try store.deleteAll() }
    #expect(history.names == [record.id.fileName])
    #expect(history.lines.all.last == "error [app:history:delete-all] failure stage=key \(failure.logFields)")
    history.secrets.failure = nil
    #expect(try store.record(record.id) == record)
}

// MARK: the retention period (ADR-0012 "보관 기한")

@Test func offersTheRetentionPeriodsTheOwnerChose() {
    #expect(ChatRetention.allCases.map(\.rawValue) == [1, 7, 30, 90])
    #expect(ChatRetention.standard == .thirtyDays)
    #expect(ChatRetention(rawValue: 14) == nil)
}

@Test func deletesTheChatsWhoseLastTurnIsOlderThanThePeriod() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let now = history.now
    #expect(now == 1_796_000_000_000)
    let thirtyDays = sampleRecord(lastTurn: now - 30 * day)
    let overThirtyDays = sampleRecord(lastTurn: now - 30 * day - 1)
    let overAWeek = sampleRecord(lastTurn: now - 7 * day - 1)
    let anHour = sampleRecord(lastTurn: now - 3_600_000)
    for record in [thirtyDays, overThirtyDays, overAWeek, anHour] {
        try store.save(record)
    }
    #expect(try store.expired(under: .ninetyDays) == 0)
    #expect(try store.expired(under: .thirtyDays) == 1)
    #expect(try store.expired(under: .sevenDays) == 3)
    #expect(try store.expired(under: .oneDay) == 3)
    // Counting deletes nothing.
    #expect(history.names.count == 4)

    let first = try store.prune(.thirtyDays)
    #expect(first.deleted == 1)
    #expect(first.kept == 3)
    #expect(history.names == [thirtyDays, overAWeek, anHour].map(\.id.fileName).sorted())
    #expect(history.lines.all.last == "info [app:history:prune] deleted=1 kept=3")

    // The period counts from the last turn, so a chat that was used again stays.
    var used = thirtyDays
    used.lastTurn = now
    try store.save(used)
    history.clock.now += 24 * 60 * 60
    let second = try store.prune(.thirtyDays)
    #expect(second.deleted == 0)
    #expect(second.kept == 3)
    let third = try store.prune(.sevenDays)
    #expect(third.deleted == 1)
    #expect(third.kept == 2)
    #expect(history.names == [thirtyDays, anHour].map(\.id.fileName).sorted())
}

/// A time more than a day ahead of the clock was written while the clock was wrong. Left alone,
/// its period would not end until the clock passed it.
@Test func countsThePeriodOfAChatFromTheFutureAsEnded() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let now = history.now
    let aDayAhead = sampleRecord(lastTurn: now + day)
    let records = [
        aDayAhead, sampleRecord(lastTurn: now + day + 1), sampleRecord(lastTurn: .max), sampleRecord(lastTurn: .min),
    ]
    for record in records {
        try store.save(record)
    }
    #expect(try store.expired(under: .ninetyDays) == 3)
    let pruned = try store.prune(.ninetyDays)
    #expect(pruned.deleted == 3)
    #expect(pruned.kept == 1)
    #expect(history.names == [aDayAhead.id.fileName])
}

/// The period is kept without the key and without opening a chat, and a file whose header
/// cannot be read counts from the time it was last changed.
@Test func keepsThePeriodOfTheFilesItCannotOpen() throws {
    let history = try History()
    defer { history.remove() }
    let now = history.now
    let old = sampleRecord(lastTurn: now - 8 * day)
    let fresh = sampleRecord(lastTurn: now - day / 2)
    try history.store().save(old)
    try history.store().save(fresh)
    let oldGarbage = ChatRecordID()
    let freshGarbage = ChatRecordID()
    try history.putGarbage(as: oldGarbage, age: 8 * day)
    try history.putGarbage(as: freshGarbage, age: day / 2)
    // Another chat's file under this name is not that chat's: its own time counts too.
    let stray = ChatRecordID()
    try history.put(try history.bytes(old.id), as: stray)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: Double(now - day / 2) / 1_000)],
        ofItemAtPath: history.path(stray))
    history.secrets.failure = .locked

    let store = history.store()
    #expect(try store.expired(under: .thirtyDays) == 0)
    #expect(try store.expired(under: .sevenDays) == 2)
    let pruned = try store.prune(.sevenDays)
    #expect(pruned.deleted == 2)
    #expect(pruned.kept == 3)
    #expect(history.names == [fresh.id.fileName, freshGarbage.fileName, stray.fileName].sorted())
}

// MARK: the folder (ADR-0012 "위치와 쓰기"; contract §3)

@Test func touchesNothingThroughAFolderThatIsALink() throws {
    let history = try History()
    defer { history.remove() }
    let record = sampleRecord()
    try history.store().save(record)
    // The folder is moved away and a link stands in its place.
    let elsewhere = history.root + "/elsewhere"
    try FileManager.default.moveItem(atPath: history.folder, toPath: elsewhere)
    #expect(symlink(elsewhere, history.folder) == 0)

    let store = history.store()
    let link = ChatHistoryFailure.folder(.link)
    #expect(throws: link) { try store.prepare() }
    #expect(throws: link) { try store.save(sampleRecord()) }
    #expect(throws: link) { try store.entries() }
    #expect(throws: link) { try store.record(record.id) }
    #expect(throws: link) { try store.delete(record.id) }
    #expect(throws: link) { try store.prune(.oneDay) }
    #expect(throws: link) { try store.expired(under: .oneDay) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere) == [record.id.fileName])
    #expect(history.lines.all.contains("error [app:history:save] failure reason=folder_link"))
    #expect(history.lines.all.contains("error [app:history:prepare] failure reason=folder_link"))
    // Each call that was refused says so, under its own name.
    let refused = history.lines.all.compactMap {
        $0.firstMatch(of: #/\[app:history:([a-z-]+)\] failure reason=folder_link/#)
    }
    #expect(refused.map { String($0.1) } == ["prepare", "save", "list", "open", "delete", "prune", "expired"])

    // "Delete every chat" still deletes the key, and says that it deleted no file.
    #expect(throws: link) { try store.deleteAll() }
    #expect(history.secrets.names.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere) == [record.id.fileName])
}

@Test func savesNothingWhereAFileStandsUnderTheFoldersName() throws {
    let history = try History()
    defer { history.remove() }
    try FileManager.default.createDirectory(atPath: history.root + "/Sherpa", withIntermediateDirectories: false)
    try Data("x".utf8).write(to: URL(fileURLWithPath: history.folder))
    let store = history.store()
    let notFolder = ChatHistoryFailure.folder(.notFolder)
    #expect(throws: notFolder) { try store.save(sampleRecord()) }
    #expect(throws: notFolder) { try store.prepare() }
    #expect(throws: notFolder) { try store.entries() }
    #expect(try Data(contentsOf: URL(fileURLWithPath: history.folder)) == Data("x".utf8))
    // No key is made for a chat that is not saved.
    #expect(history.secrets.names.isEmpty)
}

@Test func makesTheFolderPrivateAgainBeforeItSaves() throws {
    let history = try History()
    defer { history.remove() }
    try history.makeFolder(mode: 0o755)
    #expect(mode(history.folder) == 0o755)
    let record = sampleRecord()
    try history.store().save(record)
    #expect(mode(history.folder) == 0o700)
    #expect(mode(history.path(record.id)) == 0o600)
}

// MARK: the log (ADR-0012 "로그"; contract §12)

@Test func writesAFailureAsLogFields() {
    #expect(ChatHistoryFailure.key(.locked).logFields == "stage=key reason=locked")
    #expect(ChatHistoryFailure.key(.unavailable).logFields == "stage=key reason=missing_entitlement")
    #expect(ChatHistoryFailure.key(.failed(-50)).logFields == "stage=key reason=keychain os_status=-50")
    #expect(ChatHistoryFailure.noKey.logFields == "reason=no_key")
    #expect(ChatHistoryFailure.folder(.link).logFields == "reason=folder_link")
    #expect(ChatHistoryFailure.folder(.notFolder).logFields == "reason=folder_not_folder")
    #expect(ChatHistoryFailure.folder(.foreignOwner).logFields == "reason=folder_foreign_owner")
    #expect(ChatHistoryFailure.io(.sync, errno: ENOSPC).logFields == "reason=io step=sync errno=28")
    #expect(ChatHistoryFailure.record(.format).logFields == "reason=record_format")
    #expect(ChatHistoryFailure.record(.version(2)).logFields == "reason=record_version")
    #expect(ChatHistoryFailure.record(.authentication).logFields == "reason=record_authentication")
    #expect(ChatHistoryFailure.record(.contents).logFields == "reason=record_contents")
    #expect(ChatHistoryFailure.record(.tooLarge).logFields == "reason=record_too_large")
    #expect(ChatHistoryFailure.notFound.logFields == "reason=not_found")
}

/// The log holds counts, bytes, times and the names of errors. Never a chat, its title, its id,
/// the name of its file or the folder.
@Test func logsCountsAndNothingOfAChat() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let server = try #require(ChatAddress(openAICompatible: "https://models.example/v1"))
    let record = sampleRecord(lastTurn: history.now - 2 * day, address: server)
    try store.prepare()
    try store.save(record)
    try store.prepare()
    _ = try store.entries()
    _ = try store.record(record.id)
    var bytes = try history.bytes(record.id)
    bytes[50] ^= 0x01
    try history.put(bytes, as: record.id)
    _ = try store.entries()
    #expect(throws: ChatHistoryFailure.record(.authentication)) { try store.record(record.id) }
    #expect(throws: ChatHistoryFailure.notFound) { try store.record(ChatRecordID()) }
    try FileManager.default.createDirectory(atPath: history.path(ChatRecordID()), withIntermediateDirectories: false)
    _ = try store.prune(.oneDay)
    try store.delete(record.id)
    history.secrets.failure = .failed(-50)
    #expect(throws: ChatHistoryFailure.key(.failed(-50))) { try store.deleteAll() }
    history.secrets.failure = nil
    #expect(throws: ChatHistoryFailure.self) { try store.deleteAll() }

    let lines = history.lines.all
    let scopes = Set(lines.compactMap { $0.firstMatch(of: #/\[app:history:([a-z-]+)\]/#).map { String($0.1) } })
    #expect(scopes == ["prepare", "save", "list", "open", "prune", "delete", "delete-all"])
    let hidden = [
        record.id.uuid.uuidString, record.id.uuid.uuidString.lowercased(), "치과", "넣었습니다", "claude-sonnet",
        "models.example", sampleState, history.root, "sherpachat", "chats", "/",
    ]
    for line in lines {
        for text in hidden {
            #expect(!line.contains(text), "\(line)")
        }
        #expect(
            line.wholeMatch(
                of: #/(debug|info|warn|error) \[app:history:[a-z-]+\]( failure)?( [a-z_]+=[A-Za-z0-9_-]+)+/#)
                != nil, "\(line)")
    }
}

@Test func keepsAMomentAsWholeMillisecondsSince1970() {
    #expect(ChatHistoryStore.timestamp(Date(timeIntervalSince1970: 0)) == 0)
    #expect(ChatHistoryStore.timestamp(Date(timeIntervalSince1970: 1.9996)) == 1_999)
    #expect(ChatHistoryStore.timestamp(Date(timeIntervalSince1970: -0.0004)) == -1)
    #expect(ChatHistoryStore.timestamp(Date(timeIntervalSince1970: 1_796_000_000)) == 1_796_000_000_000)
    #expect(
        ChatHistoryStore.folder(home: "/Users/someone") == "/Users/someone/Library/Application Support/Sherpa/chats")
}

// MARK: one writer a chat (contract §3, §7.3)

@Test func writesAChatForItsLastWriterOnly() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let record = sampleRecord()
    let first = store.writer(of: record.id)
    #expect(try store.save(record, as: first))
    // Whoever asks later is the chat's writer from there.
    let second = store.writer(of: record.id)
    var later = record
    later.transcript.items.append(.person("이어서"))
    #expect(try !store.save(later, as: first))
    #expect(try store.record(record.id) == record)
    #expect(try store.save(later, as: second))
    #expect(try store.record(record.id) == later)
    // A writer writes its own chat and no other.
    let other = sampleRecord()
    #expect(try !store.save(other, as: second))
    #expect(history.names == [record.id.fileName])
    let skipped = history.lines.all.filter { $0 == "info [app:history:save] status=skipped reason=not_writer" }
    #expect(skipped.count == 2)
}

@Test func givesAChatToWhoeverReadsItToContinueIt() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let record = sampleRecord()
    let first = store.writer(of: record.id)
    #expect(try store.save(record, as: first))
    let (read, second) = try store.reopened(record.id)
    #expect(read == record)
    #expect(second.id == record.id)
    #expect(try !store.save(record, as: first))
    #expect(try store.save(record, as: second))

    // A chat that cannot be read changes hands to no one.
    let sealed = try history.bytes(record.id)
    var broken = sealed
    broken[50] ^= 0x01
    try history.put(broken, as: record.id)
    #expect(throws: ChatHistoryFailure.record(.authentication)) { try store.reopened(record.id) }
    #expect(throws: ChatHistoryFailure.notFound) { try store.reopened(ChatRecordID()) }
    #expect(try store.save(record, as: second))
    #expect(try store.record(record.id) == record)
}

@Test func writesNothingForAChatThatWasDeleted() throws {
    let history = try History()
    defer { history.remove() }
    let store = history.store()
    let record = sampleRecord()
    let writer = store.writer(of: record.id)
    #expect(try store.save(record, as: writer))
    try store.delete(record.id)
    #expect(try !store.save(record, as: writer))
    #expect(history.names.isEmpty)

    // Every chat deleted: the writer of each writes no more, that of a chat that was never saved
    // too, and no key is made for them.
    let saved = sampleRecord()
    let unsaved = sampleRecord()
    let one = store.writer(of: saved.id)
    let two = store.writer(of: unsaved.id)
    #expect(try store.save(saved, as: one))
    try store.deleteAll()
    #expect(try !store.save(saved, as: one))
    #expect(try !store.save(unsaved, as: two))
    #expect(history.names.isEmpty)
    #expect(history.secrets.names.isEmpty)
    // A writer asked for after that writes the chat under a new key.
    let again = store.writer(of: unsaved.id)
    #expect(try store.save(unsaved, as: again))
    #expect(history.names == [unsaved.id.fileName])
}
