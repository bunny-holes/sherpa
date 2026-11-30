import CryptoKit
import Darwin
import Foundation
import SherpaAppConnection

/// How long a saved chat stays after its last turn (ADR-0012 "보관 기한"; confirmed by the owner
/// on 2026-11-30).
public enum ChatRetention: Int, CaseIterable, Sendable {
    case oneDay = 1
    case sevenDays = 7
    case thirtyDays = 30
    case ninetyDays = 90

    public static let standard = ChatRetention.thirtyDays

    var milliseconds: Int64 { Int64(rawValue) * ChatHistoryStore.dayMilliseconds }
}

/// Why `chats/` is not used: the app saves nothing into a folder that is not its own.
public enum ChatFolderProblem: String, Sendable {
    case link
    case notFolder = "not_folder"
    case foreignOwner = "foreign_owner"
}

/// The step of a file operation that failed.
public enum ChatHistoryStep: String, Sendable {
    case folder, list, open, read, write, sync, rename, delete
}

/// Why the saved chats could not be read or written.
public enum ChatHistoryFailure: Error, Equatable, Sendable {
    /// The history key could not be read or made: a locked keychain, a build without the
    /// entitlement, or another failure of the keychain.
    case key(SecretStoreError)
    /// The keychain works and holds no history key, so no saved chat can be opened.
    case noKey
    case folder(ChatFolderProblem)
    case io(ChatHistoryStep, errno: Int32)
    case record(ChatRecordFailure)
    /// No chat is saved under that id.
    case notFound

    /// For a log line. Never a path, a file name or an id (ADR-0012 "로그").
    public var logFields: String {
        switch self {
        case let .key(error): "stage=key \(error.logFields)"
        case .noKey: "reason=no_key"
        case let .folder(problem): "reason=folder_\(problem.rawValue)"
        case let .io(step, code): "reason=io step=\(step.rawValue) errno=\(code)"
        case let .record(failure): "reason=record_\(failure.reason)"
        case .notFound: "reason=not_found"
        }
    }
}

/// One line of the list of saved chats.
public enum ChatRecordEntry: Equatable, Sendable {
    case chat(ChatRecordID, lastTurn: Int64, ChatRecordSummary)
    /// A file the app cannot open: changed, sealed with another key, or of a format this build
    /// does not read. It stays, shown as unreadable, until the person deletes it or its retention
    /// period ends (ADR-0012 "위치와 쓰기").
    case unreadable(ChatRecordID, ChatRecordFailure)

    public var id: ChatRecordID {
        switch self {
        case let .chat(id, _, _), let .unreadable(id, _): id
        }
    }
}

/// What `prepare` found and cleared.
public struct ChatHistoryStart: Equatable, Sendable {
    /// The saved chats that remain.
    public var records = 0
    /// Files an earlier run left half written.
    public var temporaryDeleted = 0
    /// Saved chats deleted because the keychain holds no key that could open them.
    public var orphanedDeleted = 0
}

/// The right to write one saved chat's file. A chat has one writer at a time, whoever asked for it
/// last. A state that reaches an earlier writer late (contract §7.3) is then not written over what
/// the later one continues from, and nothing is written for a chat the person has deleted.
public final class ChatRecordWriter: Sendable {
    public let id: ChatRecordID

    fileprivate init(id: ChatRecordID) {
        self.id = id
    }
}

/// The saved chats on disk (ADR-0012 "대화 기록"): one sealed file a chat in `chats/`, written
/// whole each time and kept out of backups. The app is the only writer of the folder. One call
/// runs at a time; a save waits for the device, so no call belongs on the main thread.
public final class ChatHistoryStore: @unchecked Sendable {
    static let dayMilliseconds: Int64 = 24 * 60 * 60 * 1_000
    static let temporaryEnding = ".tmp"
    private static let maximumFileBytes =
        ChatRecordFile.headerBytes + ChatRecordFile.maximumSummaryBox + ChatRecordFile.maximumConversationBox

    private let folder: String
    private let keys: HistoryKeyStore
    private let log: SherpaLogger
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// The history key, read once and kept until the app ends or every chat is deleted.
    private var key: SymmetricKey?
    /// Each chat's writer while it lives. A chat that is not here has none.
    private var writers: [ChatRecordID: WeakWriter] = [:]

    private struct WeakWriter {
        weak var writer: ChatRecordWriter?
    }

    public init(
        folder: String, keys: HistoryKeyStore, log: SherpaLogger, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.folder = folder
        self.keys = keys
        self.log = log
        self.now = now
    }

    /// `~/Library/Application Support/Sherpa/chats`.
    public static func folder(home: String) -> String {
        home + "/Library/Application Support/Sherpa/chats"
    }

    /// A moment as a record keeps it: milliseconds since 1970 UTC.
    public static func timestamp(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded(.down))
    }

    /// What the app does with the folder when it starts: makes it private again, marks it out of
    /// backups, and deletes what an earlier run left half written. When the keychain works and
    /// holds no history key, the saved chats cannot be opened by anyone and are deleted. A
    /// keychain that cannot answer deletes nothing (ADR-0012 "지우기"). It makes no folder: the
    /// first save does, so that an app nobody chats in leaves none behind.
    @discardableResult
    public func prepare() throws(ChatHistoryFailure) -> ChatHistoryStart {
        lock.lock()
        defer { lock.unlock() }
        do {
            var start = ChatHistoryStart()
            guard try folderExists() else {
                log.info("app:history:prepare", "records=0 temporary_deleted=0 orphaned_deleted=0 key=unchecked")
                return start
            }
            _ = try makeFolder()
            markOutOfBackups(folder, target: "folder")
            var records: [String] = []
            for name in try names() {
                if name.hasSuffix(Self.temporaryEnding) {
                    if unlink(path(name)) == 0 { start.temporaryDeleted += 1 }
                } else if ChatRecordID(fileName: name) != nil {
                    records.append(name)
                }
            }
            var keyState = "present"
            if key == nil {
                do {
                    if let found = try keys.existing() {
                        key = found
                    } else {
                        keyState = "absent"
                        records.removeAll { name in
                            guard unlink(path(name)) == 0 else { return false }
                            start.orphanedDeleted += 1
                            return true
                        }
                    }
                } catch {
                    keyState = "unreadable"
                }
            }
            start.records = records.count
            log.info(
                "app:history:prepare",
                "records=\(start.records) temporary_deleted=\(start.temporaryDeleted) "
                    + "orphaned_deleted=\(start.orphanedDeleted) key=\(keyState)"
            )
            return start
        } catch {
            log.error("app:history:prepare", "failure \(error.logFields)")
            throw error
        }
    }

    /// Makes the caller the chat's writer in place of whoever was: for a chat that has no file
    /// yet, and for one whose conversation the caller holds already.
    public func writer(of id: ChatRecordID) -> ChatRecordWriter {
        lock.lock()
        defer { lock.unlock() }
        return claim(id)
    }

    /// One saved chat, whole, with the caller as its writer from this moment. What an earlier
    /// writer still holds is no longer written, so the caller continues from what it reads here.
    /// A chat that cannot be read keeps the writer it had.
    public func reopened(
        _ id: ChatRecordID
    ) throws(ChatHistoryFailure) -> (record: ChatRecord, writer: ChatRecordWriter) {
        lock.lock()
        defer { lock.unlock() }
        let record = try read(id)
        return (record, claim(id))
    }

    private func claim(_ id: ChatRecordID) -> ChatRecordWriter {
        writers = writers.filter { $0.value.writer != nil }
        let writer = ChatRecordWriter(id: id)
        writers[id] = WeakWriter(writer: writer)
        return writer
    }

    /// Writes the chat's file in place of the one there (ADR-0012 "위치와 쓰기"): a new file of
    /// mode 0600 beside it, pushed to the device, then renamed over it. So a crash at any moment
    /// leaves the earlier file or the new one whole. Nothing is written, and the answer is false,
    /// when `writer` is no longer the chat's writer: another has continued the chat since, or
    /// the chat was deleted.
    public func save(_ record: ChatRecord, as writer: ChatRecordWriter) throws(ChatHistoryFailure) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard writer.id == record.id, writers[record.id]?.writer === writer else {
            log.info("app:history:save", "status=skipped reason=not_writer")
            return false
        }
        try write(record)
        return true
    }

    /// The write itself, whoever asks. The app saves as a chat's writer; the tests of the file
    /// and of the folder need none.
    func save(_ record: ChatRecord) throws(ChatHistoryFailure) {
        lock.lock()
        defer { lock.unlock() }
        try write(record)
    }

    private func write(_ record: ChatRecord) throws(ChatHistoryFailure) {
        let started = ContinuousClock.now
        do {
            // Before a key is made: nothing is made for a folder that is not the app's own.
            _ = try folderExists()
            let file = try sealed(record, with: try keyForSaving())
            if try makeFolder() { markOutOfBackups(folder, target: "folder") }
            try store(file, as: record.id)
            let elapsed = started.duration(to: .now).components
            let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
            log.debug("app:history:save", "bytes=\(file.count) ms=\(milliseconds)")
        } catch {
            log.error("app:history:save", "failure \(error.logFields)")
            throw error
        }
    }

    /// The saved chats, the latest turn first, then the files that cannot be opened. It opens the
    /// summary of each and no conversation.
    public func entries() throws(ChatHistoryFailure) -> [ChatRecordEntry] {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try listed()
        } catch {
            log.error("app:history:list", "failure \(error.logFields)")
            throw error
        }
    }

    private func listed() throws(ChatHistoryFailure) -> [ChatRecordEntry] {
        guard try folderExists() else { return [] }
        let ids = try names().compactMap(ChatRecordID.init(fileName:))
        guard !ids.isEmpty else { return [] }
        let key: SymmetricKey?
        do {
            key = try keyForOpening()
        } catch .noKey {
            key = nil
        }
        var chats: [(id: ChatRecordID, lastTurn: Int64, summary: ChatRecordSummary)] = []
        var unreadable: [(id: ChatRecordID, failure: ChatRecordFailure)] = []
        for id in ids {
            do throws(ChatHistoryFailure) {
                let read = try contents(
                    of: id.fileName, first: ChatRecordFile.headerBytes + ChatRecordFile.maximumSummaryBox)
                let header = try parsedHeader(read.bytes)
                guard header.id == id, header.fileBytes == read.size else { throw .record(.format) }
                guard let key else { throw .record(.authentication) }
                chats.append((id, header.lastTurn, try summary(of: header, in: read.bytes, with: key)))
            } catch .notFound {
                continue
            } catch let .record(failure) {
                unreadable.append((id, failure))
            } catch {
                unreadable.append((id, .format))
            }
        }
        if !unreadable.isEmpty {
            log.warn("app:history:list", "records=\(chats.count) unreadable=\(unreadable.count)")
        }
        chats.sort { ($0.lastTurn, $1.id.fileName) > ($1.lastTurn, $0.id.fileName) }
        unreadable.sort { $0.id.fileName < $1.id.fileName }
        return chats.map { .chat($0.id, lastTurn: $0.lastTurn, $0.summary) }
            + unreadable.map { .unreadable($0.id, $0.failure) }
    }

    /// One saved chat, whole.
    public func record(_ id: ChatRecordID) throws(ChatHistoryFailure) -> ChatRecord {
        lock.lock()
        defer { lock.unlock() }
        return try read(id)
    }

    private func read(_ id: ChatRecordID) throws(ChatHistoryFailure) -> ChatRecord {
        do throws(ChatHistoryFailure) {
            guard try folderExists() else { throw .notFound }
            // The file before the key: a chat that is not there is not found, whatever the
            // keychain would answer.
            let read = try contents(of: id.fileName, first: nil)
            guard read.bytes.count == read.size else { throw .io(.read, errno: EIO) }
            let record = try opened(read.bytes, with: try keyForOpening())
            guard record.id == id else { throw .record(.format) }
            return record
        } catch {
            log.warn("app:history:open", "failure \(error.logFields)")
            throw error
        }
    }

    /// Deletes one saved chat. Deleting one that is not there succeeds. The chat has no writer
    /// afterwards, so a state that is still on its way does not bring the file back.
    public func delete(_ id: ChatRecordID) throws(ChatHistoryFailure) {
        lock.lock()
        defer { lock.unlock() }
        do throws(ChatHistoryFailure) {
            writers[id] = nil
            var deleted = 0
            if try folderExists() {
                if unlink(path(id.fileName)) == 0 {
                    deleted = 1
                } else if errno != ENOENT {
                    throw .io(.delete, errno: errno)
                }
            }
            log.info("app:history:delete", "deleted=\(deleted)")
        } catch {
            log.error("app:history:delete", "failure \(error.logFields)")
            throw error
        }
    }

    /// Deletes every saved chat: the key first, then the files. A file it does not reach can no
    /// longer be opened (ADR-0012 "지우기"). When the key cannot be deleted, no file is. No chat
    /// has a writer afterwards.
    @discardableResult
    public func deleteAll() throws(ChatHistoryFailure) -> Int {
        lock.lock()
        defer { lock.unlock() }
        do throws(ChatHistoryFailure) {
            do {
                try keys.delete()
            } catch {
                throw .key(error)
            }
            key = nil
            writers.removeAll()
            var deleted = 0
            var failed: Int32?
            if try folderExists() {
                for name in try names() {
                    let isRecord = ChatRecordID(fileName: name) != nil
                    guard isRecord || name.hasSuffix(Self.temporaryEnding) else { continue }
                    if unlink(path(name)) == 0 {
                        if isRecord { deleted += 1 }
                    } else if errno != ENOENT, failed == nil {
                        failed = errno
                    }
                }
            }
            log.info("app:history:delete-all", "deleted=\(deleted)")
            if let failed { throw .io(.delete, errno: failed) }
            return deleted
        } catch {
            log.error("app:history:delete-all", "failure \(error.logFields)")
            throw error
        }
    }

    /// Deletes the saved chats whose retention period has ended (ADR-0012 "보관 기한"). It reads
    /// the time each file shows without its key and opens nothing.
    @discardableResult
    public func prune(_ retention: ChatRetention) throws(ChatHistoryFailure) -> (deleted: Int, kept: Int) {
        lock.lock()
        defer { lock.unlock() }
        do {
            var deleted = 0
            var kept = 0
            for file in try expiry(under: retention) {
                if file.expired, unlink(path(file.id.fileName)) == 0 {
                    deleted += 1
                } else {
                    kept += 1
                }
            }
            log.info("app:history:prune", "deleted=\(deleted) kept=\(kept)")
            return (deleted, kept)
        } catch {
            log.error("app:history:prune", "failure \(error.logFields)")
            throw error
        }
    }

    /// How many saved chats that retention period would delete now. The settings screen shows it
    /// before the person shortens the period.
    public func expired(under retention: ChatRetention) throws(ChatHistoryFailure) -> Int {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try expiry(under: retention).count(where: \.expired)
        } catch {
            log.error("app:history:expired", "failure \(error.logFields)")
            throw error
        }
    }

    // MARK: the key

    private func keyForSaving() throws(ChatHistoryFailure) -> SymmetricKey {
        if let key { return key }
        do {
            let made = try keys.existingOrNew()
            key = made
            return made
        } catch {
            throw .key(error)
        }
    }

    private func keyForOpening() throws(ChatHistoryFailure) -> SymmetricKey {
        if let key { return key }
        let found: SymmetricKey?
        do {
            found = try keys.existing()
        } catch {
            throw .key(error)
        }
        guard let found else { throw .noKey }
        key = found
        return found
    }

    // MARK: the format, with this store's failure

    private func sealed(_ record: ChatRecord, with key: SymmetricKey) throws(ChatHistoryFailure) -> Data {
        do {
            return try ChatRecordFile.sealed(record, with: key)
        } catch {
            throw .record(error)
        }
    }

    private func opened(_ file: Data, with key: SymmetricKey) throws(ChatHistoryFailure) -> ChatRecord {
        do {
            return try ChatRecordFile.opened(file, with: key)
        } catch {
            throw .record(error)
        }
    }

    private func parsedHeader(_ file: Data) throws(ChatHistoryFailure) -> ChatRecordFile.Header {
        do {
            return try ChatRecordFile.header(file)
        } catch {
            throw .record(error)
        }
    }

    private func summary(
        of header: ChatRecordFile.Header, in file: Data, with key: SymmetricKey
    ) throws(ChatHistoryFailure) -> ChatRecordSummary {
        do {
            return try ChatRecordFile.summary(of: header, in: file, with: key)
        } catch {
            throw .record(error)
        }
    }

    // MARK: the retention period

    /// Whether each saved chat's period has ended. The period counts from the time in the file's
    /// header, and from the file's modification time when the header cannot be read. A time more
    /// than a day ahead of the clock was written while the clock was wrong and counts as ended:
    /// left alone, its period would not end until the clock passed it.
    private func expiry(under retention: ChatRetention) throws(ChatHistoryFailure) -> [(
        id: ChatRecordID, expired: Bool
    )] {
        guard try folderExists() else { return [] }
        let now = Self.timestamp(self.now())
        var files: [(id: ChatRecordID, expired: Bool)] = []
        for name in try names() {
            guard let id = ChatRecordID(fileName: name), let time = lastTurn(of: id) else { continue }
            // The time is whatever the file says, so nothing is added to it or taken from it.
            files.append((id, time < now - retention.milliseconds || time > now + Self.dayMilliseconds))
        }
        return files
    }

    private func lastTurn(of id: ChatRecordID) -> Int64? {
        if let read = try? contents(of: id.fileName, first: ChatRecordFile.headerBytes),
            let header = try? ChatRecordFile.header(read.bytes), header.id == id
        {
            return header.lastTurn
        }
        var status = stat()
        guard lstat(path(id.fileName), &status) == 0 else { return nil }
        return Int64(status.st_mtimespec.tv_sec) * 1_000 + Int64(status.st_mtimespec.tv_nsec) / 1_000_000
    }

    // MARK: the folder

    private func path(_ name: String) -> String { folder + "/" + name }

    private func names() throws(ChatHistoryFailure) -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: folder)
        } catch {
            throw .io(.list, errno: Self.posixCode(error))
        }
    }

    /// Whether `chats/` is there. Something else under its name is a failure: a link, a file, or
    /// a folder of another user (ADR-0012 "위치와 쓰기", contract §3).
    private func folderExists() throws(ChatHistoryFailure) -> Bool {
        var status = stat()
        guard lstat(folder, &status) == 0 else {
            if errno == ENOENT { return false }
            throw .io(.folder, errno: errno)
        }
        try check(status)
        return true
    }

    /// Makes `chats/` with mode 0700 when it is not there, and sets that mode when it differs.
    /// True when it made the folder.
    private func makeFolder() throws(ChatHistoryFailure) -> Bool {
        var made = mkdir(folder, 0o700) == 0
        if !made, errno == ENOENT {
            do {
                try FileManager.default.createDirectory(
                    atPath: (folder as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            } catch {
                throw .io(.folder, errno: Self.posixCode(error))
            }
            made = mkdir(folder, 0o700) == 0
        }
        if !made, errno != EEXIST { throw .io(.folder, errno: errno) }
        var status = stat()
        guard lstat(folder, &status) == 0 else { throw .io(.folder, errno: errno) }
        try check(status)
        if status.st_mode & 0o777 != 0o700, chmod(folder, 0o700) != 0 { throw .io(.folder, errno: errno) }
        return made
    }

    private func check(_ status: stat) throws(ChatHistoryFailure) {
        switch status.st_mode & S_IFMT {
        case S_IFLNK: throw .folder(.link)
        case S_IFDIR: break
        default: throw .folder(.notFolder)
        }
        guard status.st_uid == getuid() else { throw .folder(.foreignOwner) }
    }

    /// Marks a file or the folder as left out of backups (ADR-0012 "백업 제외"). A new file is a
    /// new inode without the mark, so every save marks again. A failure is logged and the save
    /// goes on: what it writes is sealed either way.
    private func markOutOfBackups(_ path: String, target: String) {
        var url = URL(fileURLWithPath: path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try url.setResourceValues(values)
        } catch {
            log.warn("app:history:backup-mark", "failure target=\(target) code=\((error as NSError).code)")
        }
    }

    // MARK: files

    /// Writes `file` under the chat's name: a new file beside it, never `Data.write(options:
    /// .atomic)`, which made its file 0644 and dropped the backup mark (ADR-0012 "위치와 쓰기").
    private func store(_ file: Data, as id: ChatRecordID) throws(ChatHistoryFailure) {
        let final = path(id.fileName)
        let temporary = final + "." + UUID().uuidString.lowercased() + Self.temporaryEnding
        let descriptor = open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .io(.open, errno: errno) }
        var failure = writeAll(file, to: descriptor)
        if failure == nil {
            // Before the flush, so that the flush has the mark to carry.
            markOutOfBackups(temporary, target: "file")
            // fsync alone leaves the bytes in the drive's cache; F_FULLFSYNC asks the drive to
            // write them. A volume that does not take it gets fsync.
            if fcntl(descriptor, F_FULLFSYNC) != 0, fsync(descriptor) != 0 { failure = .io(.sync, errno: errno) }
        }
        if close(descriptor) != 0, failure == nil { failure = .io(.write, errno: errno) }
        if failure == nil, rename(temporary, final) != 0 { failure = .io(.rename, errno: errno) }
        if let failure {
            unlink(temporary)
            throw failure
        }
    }

    private func writeAll(_ file: Data, to descriptor: Int32) -> ChatHistoryFailure? {
        file.withUnsafeBytes { buffer -> ChatHistoryFailure? in
            guard let base = buffer.baseAddress else { return nil }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, base + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return .io(.write, errno: errno)
                }
                offset += written
            }
            return nil
        }
    }

    /// The first `limit` bytes of a file, or all of it, and its size. A saved chat is a regular
    /// file the app wrote, so it follows no link, and it does not wait for the other end of a
    /// pipe someone put under a chat's name.
    private func contents(of name: String, first limit: Int?) throws(ChatHistoryFailure) -> (bytes: Data, size: Int) {
        let descriptor = open(path(name), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { throw .notFound }
            throw .io(.open, errno: errno)
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw .io(.read, errno: errno) }
        guard status.st_mode & S_IFMT == S_IFREG else { throw .record(.format) }
        let size = Int(status.st_size)
        guard limit != nil || size <= Self.maximumFileBytes else { throw .record(.tooLarge) }
        let wanted = min(size, limit ?? size)
        var bytes = Data(count: wanted)
        var offset = 0
        var failed: Int32?
        bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            while offset < wanted {
                let count = Darwin.read(descriptor, base + offset, wanted - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    failed = errno
                    return
                }
                if count == 0 { return }
                offset += count
            }
        }
        if let failed { throw .io(.read, errno: failed) }
        return (bytes.prefix(offset), size)
    }

    private static func posixCode(_ error: any Error) -> Int32 {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return Int32(error.code) }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return Int32(underlying.code)
        }
        return 0
    }
}
