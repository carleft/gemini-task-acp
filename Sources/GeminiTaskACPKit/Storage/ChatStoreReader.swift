import Foundation

/// Read-only view of Gemini's `ChatInfo2.store`.
/// Most methods avoid `ZENCRYPTEDPROTOBYTES`; `encryptedChatInfo(matching:)` reads
/// that column strictly read-only through `ReadOnlySQLite`.
final class ChatStoreReader {
    let path: String
    private let sqlite: ReadOnlySQLite
    private let sidebarQuery: ChatStoreSidebarQuery
    private let bindingQuery: ChatStoreBindingQuery
    private let messageQuery: ChatStoreMessageQuery

    struct SidebarChatMeta: Equatable {
        var chatUUID: String
        var rowID: Int64
        var messageCount: Int
    }

    init(path: String) throws {
        self.path = path
        do {
            let sqlite = try ReadOnlySQLite(path: path)
            self.sqlite = sqlite
            self.sidebarQuery = ChatStoreSidebarQuery(sqlite: sqlite)
            self.bindingQuery = ChatStoreBindingQuery(sqlite: sqlite)
            self.messageQuery = ChatStoreMessageQuery(sqlite: sqlite)
        } catch let failure as SQLiteFailure {
            throw StoreError.open(failure.message, code: failure.code)
        }
    }

    // MARK: - Sidebar & ChatInfo Queries

    /// Sidebar rank for a chat or Robin conversation id. Returns `nil` only when no
    /// `ZCHATINFOSTOREDMODEL` row matches. Placeholder `Z_OPT = 1` rows return `rank == nil`.
    func sidebarRank(matching chatUUID: String) throws -> SidebarRankInfo? {
        try sidebarQuery.sidebarRank(matching: chatUUID)
    }

    /// True when `ZCHATINFOSTOREDMODEL` still contains a row with `ZCHATUUID = chatUUID`.
    func chatExists(chatUUID: String) throws -> Bool {
        try sidebarQuery.chatExists(chatUUID: chatUUID)
    }

    /// True when any `ZCHATINFOSTOREDMODEL` row matches a candidate `ZCHATUUID` or Robin id.
    /// Placeholder `Z_OPT = 1` rows still count as present. Missing rows return `false`.
    func chatExists(matching candidateIDs: Set<String>) throws -> Bool {
        try sidebarQuery.chatExists(matching: candidateIDs)
    }

    /// Encrypted ChatInfo blob for title fallback. Read-only; never writes the store.
    func encryptedChatInfo(matching chatUUID: String) throws -> EncryptedChatInfoRow? {
        try sidebarQuery.encryptedChatInfo(matching: chatUUID)
    }

    /// Resolves sidebar button identifiers (`ZCHATUUID` or `ZROBINCONVERSATIONID`) in one or few queries.
    func sidebarChatMetas(matching identifiers: [String]) throws -> [String: SidebarChatMeta] {
        try sidebarQuery.sidebarChatMetas(matching: identifiers)
    }

    func chats(matching suffix: String) throws -> [ChatIDRow] {
        try sidebarQuery.chats(matching: suffix)
    }

    func corpus() throws -> IDCorpus {
        try sidebarQuery.corpus()
    }

    func recentChats(limit: Int) throws -> [ChatIDRow] {
        try sidebarQuery.recentChats(limit: limit)
    }

    // MARK: - New-Chat Binding & Snapshot Queries

    /// Every non-empty `ZCHATUUID` currently in `ZCHATINFOSTOREDMODEL`. No row-count cutoff.
    func allChatUUIDs() throws -> Set<String> {
        try bindingQuery.allChatUUIDs()
    }

    /// Highest message `Z_PK`, or `nil` when `ZCHATMESSAGESTOREDMODEL` is empty.
    func maxMessagePK() throws -> Int64? {
        try bindingQuery.maxMessagePK()
    }

    /// Chat UUIDs that currently have zero rows in `ZCHATMESSAGESTOREDMODEL`.
    func emptyChatUUIDs() throws -> Set<String> {
        try bindingQuery.emptyChatUUIDs()
    }

    /// Every chat UUID with no message rows, regardless of `Z_OPT`.
    func zeroMessageChatUUIDs() throws -> Set<String> {
        try bindingQuery.zeroMessageChatUUIDs()
    }

    func chatRowID(for chatUUID: String) throws -> Int64? {
        try bindingQuery.chatRowID(for: chatUUID)
    }

    func chatZOpt(for chatUUID: String) throws -> Int? {
        try bindingQuery.chatZOpt(for: chatUUID)
    }

    /// Chat rows created after `afterRowID`, newest first.
    func chats(afterRowID: Int64) throws -> [NewChatRowCandidate] {
        try bindingQuery.chats(afterRowID: afterRowID)
    }

    /// New user turns after `afterMessagePK`, newest first. Historical backfills with
    /// `ZCREATEDTIME > 0` older than `minCreatedTimestamp` are excluded.
    func newUserMessageChats(
        afterMessagePK: Int64,
        minCreatedTimestamp: Double?,
        requireCiphertext: Bool = true
    ) throws -> [NewUserMessageCandidate] {
        try bindingQuery.newUserMessageChats(
            afterMessagePK: afterMessagePK,
            minCreatedTimestamp: minCreatedTimestamp,
            requireCiphertext: requireCiphertext
        )
    }

    func newChatStoreSnapshot() throws -> NewChatStoreSnapshot {
        try bindingQuery.newChatStoreSnapshot()
    }

    func latestActiveAssistantChatUUID() throws -> String? {
        try bindingQuery.latestActiveAssistantChatUUID()
    }

    func latestChatUUID() throws -> String? {
        try bindingQuery.latestChatUUID()
    }

    func maxChatRowID() throws -> Int64 {
        try bindingQuery.maxChatRowID()
    }

    func latestChatUUID(afterRowID: Int64) throws -> String? {
        try bindingQuery.latestChatUUID(afterRowID: afterRowID)
    }

    // MARK: - Message & Encrypted Row Queries

    func messageCount(chatUUID: String) throws -> Int {
        try messageQuery.messageCount(chatUUID: chatUUID)
    }

    func latestTurns(chatUUID: String) throws -> (assistant: TurnMeta?, user: TurnMeta?) {
        try messageQuery.latestTurns(chatUUID: chatUUID)
    }

    func latestUserMeta(chatUUID: String) throws -> MessageMeta? {
        try messageQuery.latestUserMeta(chatUUID: chatUUID)
    }

    func userRowsMeta(
        chatUUID: String,
        afterIndex: Int?,
        excludingPK: Int64? = nil,
        limit: Int = 32
    ) throws -> [MessageMeta] {
        try messageQuery.userRowsMeta(
            chatUUID: chatUUID,
            afterIndex: afterIndex,
            excludingPK: excludingPK,
            limit: limit
        )
    }

    func rawUserPKs(chatUUID: String, afterPK: Int64) throws -> [Int64] {
        try messageQuery.rawUserPKs(chatUUID: chatUUID, afterPK: afterPK)
    }

    func latestAssistantMeta(chatUUID: String) throws -> AssistantMessageMeta? {
        try messageQuery.latestAssistantMeta(chatUUID: chatUUID)
    }

    func assistantRowsMeta(
        chatUUID: String,
        afterIndex: Int?,
        excludingPK: Int64? = nil,
        limit: Int = 128
    ) throws -> [AssistantMessageMeta] {
        try messageQuery.assistantRowsMeta(
            chatUUID: chatUUID,
            afterIndex: afterIndex,
            excludingPK: excludingPK,
            limit: limit
        )
    }

    func allMessageMetas(chatUUID: String) throws -> [MessageMeta] {
        try messageQuery.allMessageMetas(chatUUID: chatUUID)
    }

    func encryptedRow(pk: Int64) throws -> EncryptedAssistantRow? {
        try messageQuery.encryptedRow(pk: pk)
    }

    func encryptedAssistantRow(pk: Int64) throws -> EncryptedAssistantRow? {
        try messageQuery.encryptedAssistantRow(pk: pk)
    }

    func latestEncryptedAssistantRow(chatUUID: String? = nil) throws -> EncryptedAssistantRow? {
        try messageQuery.latestEncryptedAssistantRow(chatUUID: chatUUID)
    }

    func recentEncryptedAssistantRows(chatUUID: String? = nil, limit: Int) throws -> [EncryptedAssistantRow] {
        try messageQuery.recentEncryptedAssistantRows(chatUUID: chatUUID, limit: limit)
    }

    func withReadSnapshot<T>(_ body: () throws -> T) throws -> T {
        do {
            return try sqlite.withReadTransaction(body)
        } catch let failure as SQLiteFailure {
            throw StoreError.query(failure.message, code: failure.code)
        }
    }
}
