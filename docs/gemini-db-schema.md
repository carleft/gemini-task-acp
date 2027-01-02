# Gemini.app Local Database & Protobuf Reference

Encyclopedia-grade, read-only reference for the local storage of the macOS `Gemini.app` client (bundle id `com.google.GeminiMacOS`). Every value in this document is schema, aggregate statistics, field numbers, wire types, or enum labels. No chat text, titles, account identifiers, keys, ciphertext, or real IDs appear here.

## Scope and method

| Item | Value |
| --- | --- |
| Target | `Gemini.app` `1.159.4.1815` – `1.159.5.1849` (verified baseline in `GeminiCompatibilityBaseline.swift`; launcher `1.159.04.0`) |
| Primary store | `~/Library/Caches/com.google.GeminiMacOS/Gemini/<alias>/ChatInfo2.store` |
| Access mode | SQLite opened read-only (`mode=ro`, `PRAGMA query_only=ON`); no writes, no `VACUUM`, no plist writes |
| Protobuf access | Rows decrypted in memory through the repository's own `ArgoKeystore` + `ArgoCrypt` (`SecItemCopyMatching`, non-interactive) and walked structurally (e.g. `probe-db --pk <N> --dump-proto`); plaintext was never persisted |
| Redaction | All paths use `~` and `<alias>`; all identifiers are described by shape/length/equality only |
| Snapshot time | 2026-12-20 (UTC+8), while Gemini.app was running |

## Table of contents

1. [Local Storage Directory Panorama](#1-local-storage-directory-panorama)
   - [1.1 Data roots and path layout](#11-data-roots-and-path-layout)
   - [1.2 Account alias resolution algorithm](#12-account-alias-resolution-algorithm)
   - [1.3 File inventory](#13-file-inventory)
   - [1.4 ChatInfo2.store, WAL mechanics, and file watching](#14-chatinfo2store-wal-mechanics-and-file-watching)
   - [1.5 Other Core Data / SwiftData stores](#15-other-core-data--swiftdata-stores)
   - [1.6 Preferences, plists, and config files](#16-preferences-plists-and-config-files)
   - [1.7 Encryption envelope: ArgoCrypt / ArgoKeystore](#17-encryption-envelope-argocrypt--argokeystore)
2. [Complete SQLite Schema (ChatInfo2.store)](#2-complete-sqlite-schema-chatinfo2store)
   - [2.1 Database pragmas](#21-database-pragmas)
   - [2.2 ZCHATINFOSTOREDMODEL](#22-zchatinfostoredmodel)
   - [2.3 ZCHATMESSAGESTOREDMODEL](#23-zchatmessagestoredmodel)
   - [2.4 ZCLIENTINFOSTOREDMODEL](#24-zclientinfostoredmodel)
   - [2.5 Core Data shadow tables](#25-core-data-shadow-tables)
   - [2.6 Indexes, views, and triggers](#26-indexes-views-and-triggers)
   - [2.7 ID model: ZCHATUUID vs ZROBINCONVERSATIONID](#27-id-model-zchatuuid-vs-zrobinconversationid)
   - [2.8 Sidebar ordering: verified rule](#28-sidebar-ordering-verified-rule)
   - [2.9 Mutation patterns and ACHANGE column masks](#29-mutation-patterns-and-achange-column-masks)
3. [Complete Protobuf Field Manual](#3-complete-protobuf-field-manual)
   - [3.1 Wire conventions observed](#31-wire-conventions-observed)
   - [3.2 ChatInfo proto (ZCHATINFOSTOREDMODEL)](#32-chatinfo-proto-zchatinfostoredmodel)
   - [3.3 User message proto (ZISUSERTURN = 1)](#33-user-message-proto-zisuserturn--1)
   - [3.4 Assistant message proto (ZISUSERTURN = 0)](#34-assistant-message-proto-zisuserturn--0)
   - [3.5 MessageTree f19 block taxonomy](#35-messagetree-f19-block-taxonomy)
   - [3.6 ThinkingState f21](#36-thinkingstate-f21)
   - [3.7 RemyProcessingState f31](#37-remyprocessingstate-f31)
   - [3.8 Model, agent, and request metadata (f22, f27, f28, f46, f47)](#38-model-agent-and-request-metadata-f22-f27-f28-f46-f47)
   - [3.9 Turn state machine quick reference](#39-turn-state-machine-quick-reference)
   - [3.10 Decoded vs. undecoded mapping](#310-decoded-vs-undecoded-mapping)
   - [3.11 Generated image storage, attachments, and local cache verdict](#311-generated-image-storage-attachments-and-local-cache-verdict)
4. [Verification and redaction notes](#4-verification-and-redaction-notes)

---

## 1. Local Storage Directory Panorama

### 1.1 Data roots and path layout

| Purpose | Path | Notes |
| --- | --- | --- |
| Chat store root | `~/Library/Caches/com.google.GeminiMacOS/Gemini/` | One subdirectory per account alias |
| Active chat store | `~/Library/Caches/com.google.GeminiMacOS/Gemini/<alias>/ChatInfo2.store` | SQLite WAL database |
| WAL sidecars | `.../ChatInfo2.store-wal`, `.../ChatInfo2.store-shm` | SQLite WAL and shared-memory index |
| Account config | `~/Library/Application Support/com.google.GeminiMacOS/account_config` | Protobuf; field 4 = active alias |
| Service stores | `~/Library/Application Support/com.google.GeminiMacOS/Data/` | Settings, MCP, avatar, onboarding, TOS |
| Per-user service stores | `~/Library/Application Support/com.google.GeminiMacOS/Data/<alias>/` | `auth`, `AvatarService.store`, `TOSConsent.store`, ... |
| Preferences | `~/Library/Preferences/com.google.GeminiMacOS.plist` | Sidebar, connected-folder bookmarks, feature flags |
| Group container | `~/Library/Group Containers/group.com.google.gemini/` | Key-value persistence (`KeyValuePersistenceStore/...`) |

### 1.2 Account alias resolution algorithm

Implemented in `Sources/GeminiTaskACPKit/Storage/AccountResolver.swift`:

1. If `GEMINI_TASK_ACP_CHAT_STORE` is set (non-empty after trimming), use that path verbatim as the store path.
2. Resolve the account alias, first match wins:
   - Environment: `GEMINI_TASK_ACP_USER_ALIAS`.
   - Config file: `GEMINI_TASK_ACP_ACCOUNT_CONFIG`, else `~/Library/Application Support/com.google.GeminiMacOS/account_config`.
   - Parse `account_config` as protobuf and read field 4 as UTF-8. It must be non-empty, have no leading/trailing whitespace, and consist only of printable ASCII `0x21...0x7E`; otherwise the alias is unresolved.
3. Build `<root>` = `~/Library/Caches/com.google.GeminiMacOS/Gemini` (default `HOME` honors `environment["HOME"]` when callers omit `home`).
   - If an alias is known: `<root>/<alias>/ChatInfo2.store`.
   - Otherwise list `<root>` children sorted lexicographically, keep those that contain `ChatInfo2.store`:
     - Exactly one store directory: use it with `only-cache-directory`.
     - Multiple store directories without a resolved alias: fail closed — `alias == nil`, `path == ""`, `aliasSource = ambiguous-multiple-stores`, `candidateAliases` lists every directory (no `user1` or lexicographic guessing).
   - If none exist: `<root>/user1/ChatInfo2.store` with `fallback-user1-missing` and `alias == nil`.

`account_config` is 18 bytes in the observed install: field 4 (length-delimited, 5 bytes) and field 6 (length-delimited, 9 bytes).

### 1.3 File inventory

| Path (relative to `~`) | Kind | Role / structure (redacted) |
| --- | --- | --- |
| `Library/Caches/com.google.GeminiMacOS/Gemini/<alias>/ChatInfo2.store` | SQLite WAL DB | Chats, messages, client info (see §2) |
| `.../ChatInfo2.store-wal`, `...-shm` | SQLite WAL / SHM | Live commit journal; watcher target |
| `Library/Caches/com.google.GeminiMacOS/Gemini/<alias>/AvatarCache/` | Directory | Avatar image cache (not a database) |
| `Library/Caches/com.google.GeminiMacOS/Cache.db` (+ `-wal`, `-shm`) | SQLite | WebKit network/HTTP cache |
| `Library/Caches/com.google.GeminiMacOS/WebKit/AlternativeServices/AlternativeService.sqlite` | SQLite | WebKit alternative-services cache |
| `Library/Caches/com.google.GeminiMacOS/ZeroStateTakeoverImageCache/Cache.db` | SQLite | Image cache index |
| `Library/Caches/com.google.GeminiMacOS/PerformanceLogs/*.json` | JSON logs | Metric/diagnostic snapshots |
| `Library/Caches/com.google.GeminiMacOS/Logs/*.log` | Text logs | Launcher/diagnostic logs |
| `Library/Application Support/com.google.GeminiMacOS/account_config` | Protobuf | Active alias (field 4) |
| `.../Data/app-settings.store` (+ WAL/SHM) | Core Data SQLite | `ZPERSISTENTSETTINGS` (2 rows) |
| `.../Data/minichat-settings.store` (+ WAL/SHM) | Core Data SQLite | `ZMINICHATSETTINGS` (1 row) |
| `.../Data/custom-local-mcp-servers.store` (+ WAL/SHM) | Core Data SQLite | `ZPERSISTENTCUSTOMLOCALMCPSERVER` (9 rows) |
| `.../Data/file-backed-mcp-operations-cache.json` | JSON | Top-level keys `servers`, `version` |
| `.../Data/<alias>/auth` | Argo container | Auth blob, keyID 1, 2,065 bytes |
| `.../Data/<alias>/LastKnownUserStatus/snapshot.bin` | Argo container | Presence snapshot, keyID 2, 570 bytes |
| `.../Data/<alias>/AvatarService.store` (+ WAL/SHM) | Core Data SQLite | 3 tables, 0 rows |
| `.../Data/<alias>/OnboardingService_OTHER.store` (+ WAL/SHM) | Core Data SQLite | 1 table, 0 rows |
| `.../Data/<alias>/TOSConsent.store` (+ WAL/SHM) | Core Data SQLite | 1 table, 1 row |
| `.../Antigravity/client_storage.enc` | Argo container | KeyID 2, 6,806 bytes |
| `.../Crashpad/settings.dat`, `startup_state.plist` | Binary / plist | Crash reporter state (3 plist keys) |
| `Library/Preferences/com.google.GeminiMacOS.plist` | Binary plist | 347 keys: UI, feature flags, connected folders, sidebar state |
| `Library/Preferences/com.google.GeminiMacOS.launcher.plist` | Binary plist | 6 keys: launcher/status item |
| `Library/Preferences/com.google.GeminiMacOS.shareddata.plist` | Binary plist | 24 keys: updater, login item, shortcuts, status bar |
| `Library/Group Containers/group.com.google.gemini/Library/Preferences/group.com.google.gemini.plist` | Binary plist | Group preferences |
| `Library/Group Containers/group.com.google.gemini/.../KeyValuePersistenceStore/vega_remy_dm/conversation_id.bin` | Binary | Last Remy conversation id |
| `.../KeyValuePersistenceStore/vega_app_experience/vega_onboarding_nux_state.bin` | Binary | Onboarding NUX state |

### 1.4 ChatInfo2.store, WAL mechanics, and file watching

- **Journal mode:** `wal`; `page_size` 4096; encoding UTF-8; `user_version` 0; `application_id` 0; `foreign_keys` 0.
- **Size at scan:** main store 4,640,768 bytes (1,133 pages, 2 free pages); `-wal` churned between ~4.0 MB and ~239 KB as Gemini checkpointed; `-shm` 32,768 bytes.
- **Read-only access:** `SQLiteSupport.swift` opens `file://<encoded>?mode=ro` with `SQLITE_OPEN_READONLY | SQLITE_OPEN_URI`, then sets `PRAGMA query_only = ON` and `PRAGMA busy_timeout = 1000`. `SQLITE_BUSY`/`SQLITE_LOCKED` are treated as transient.
- **File watching (`SQLiteFileWatcher` / `WALWatcher` / `WALEventSignal`):**
  - `open(path, O_EVTONLY)` + `DispatchSource.makeFileSystemObjectSource` with mask `[.write, .extend, .attrib, .rename, .delete]`.
  - Watches `<db>` and `<db>-wal`; if either cannot be opened, watches the parent directory and rearms when the file appears.
  - Rearms on `.delete`/`.rename` or when a missing WAL/DB file reappears.
  - `WALWatcher` uses zero debounce; `WALEventSignal` is an `NSCondition` generation counter with `wait(after:timeout:coalesce:)` (default coalesce 25 ms).
- **Persistent handle (`PersistentChatStore`):** default `pathRefreshInterval = 0` (re-resolve path every access); caches one `ChatStoreReader` while `(path, st_dev, st_ino)` unchanged. `withReader(expectedPath:)` / `withReaderWithGeneration` fail closed on account ambiguity or mid-operation path change (`StoreError.storeChanged`). Transient `SQLITE_BUSY`/`SQLITE_LOCKED` retries once on the same path (20 ms backoff); non-transient errors never re-run the callback on another DB.
- **Read snapshots (`ReadOnlySQLite.withReadTransaction` / `ChatStoreReader.withReadSnapshot`):** `BEGIN DEFERRED` pins one WAL snapshot across consecutive `SELECT`s inside a read.
- **Decode cache (`ChatDecryptRowCache` / `ChatMessageDecryptor`):** keyed by `Z_PK` + `Z_OPT`, FIFO eviction, invalidated when the store handle generation changes; optional generation-checked get/store during a single read generation. When both sides are non-empty, decrypted `f5` must equal SQL `ZCHATUUID` and `f1` must equal SQL `ZMESSAGEUUID`; otherwise the row is rejected.

### 1.5 Other Core Data / SwiftData stores

All are Core Data SQLite stores with the same shadow tables (`ACHANGE`, `ATRANSACTION`, `ATRANSACTIONSTRING`, `Z_METADATA`, `Z_MODELCACHE`, `Z_PRIMARYKEY`). Only entity tables are listed.

| Store | Entity table | Columns (besides `Z_PK`, `Z_ENT`, `Z_OPT`) | Rows |
| --- | --- | --- | --- |
| `app-settings.store` | `ZPERSISTENTSETTINGS` | `ZENABLEADVANCEDBACKUPS`, `ZPREVENTSSLEEPDURINGTASKS`, `ZSHOWINMENUBAR`, `ZUSEPRECISELOCATION`, `ZACCOUNTIDENTIFIER`, `ZDARKCODETHEME`, `ZLIGHTCODETHEME`, `ZSTATUSBARICONSTYLE`, `ZTHEME` | 2 |
| `minichat-settings.store` | `ZMINICHATSETTINGS` | `ZOPENNEWCHATSIN`, `ZPOSITION`, `ZRESETINTERVAL` | 1 |
| `custom-local-mcp-servers.store` | `ZPERSISTENTCUSTOMLOCALMCPSERVER` | `ZISBUNDLED`, `ZCOMMAND`, `ZID`, `ZNAME`, `ZSERVERDESCRIPTION`, `ZARGUMENTS` (BLOB), `ZENVIRONMENTVARIABLES` (BLOB), `ZSANDBOXCONFIGDATA` (BLOB), `ZSUPPORTEDOPERATIONSDATA` (BLOB) | 9 |
| `AvatarService.store` | `ZSTOREDAVATARSERVICESTATE` | `ZHASFETCHEDSHAREDAVATARS`, `ZHASFETCHEDUSERAVATAR`, `ZKEY` | 0 |
| `AvatarService.store` | `ZSTOREDSHAREDAVATAR` | `ZDISPLAYNAME`, `ZEMAIL`, `ZIMAGEPATH`, `ZUUID` | 0 |
| `AvatarService.store` | `ZSTOREDUSERAVATAR` | `ZCREATIONTIME`, `ZID`, `ZIMAGEPATH` | 0 |
| `OnboardingService_OTHER.store` | `ZONBOARDINGSERVICESTOREDMODEL` | `ZHASSETDESKTOPAPPLICATIONS`, `ZRECORDID` | 0 |
| `TOSConsent.store` | `ZTOSCONSENTSTOREDMODEL` | `ZRECORDID`, `ZPROTOBYTES` (BLOB) | 1 |

### 1.6 Preferences, plists, and config files

`com.google.GeminiMacOS.plist` (347 keys) contains, among others:

- **Connected folders (authorized-folder bookmarks):** `<alias>_connected_folders_bookmarks` is a dictionary of 5 entries; keys are opaque folder identifiers and values are security-scoped bookmark blobs of 856–968 bytes. `<alias>_connected_folders_last_used` maps the same 5 keys to float timestamps.
- **Sidebar state:** `<alias>_sidebarWidth` (float), `<alias>_isSidebarVisible` (bool), `<alias>_gemini.sidebar.taskFilter.selected` (string), section-expanded booleans (notebooks, superprojects), `<alias>_isSidebarVisible`.
- **Feature flags:** ~200 `<alias>_enable*` / `<alias>_disable*` keys, most stored as 28–29 byte `bytes` values (encoded protobuf/feature values), plus `<alias>_enable_smart_model_selection` (bool) and a few `<alias>_enable*` bools.
- **Model/mode selection:** `<alias>_com.google.Gemini.selectedBardModeID`, `<alias>_com.google.Gemini.selectedModeCategory`, `<alias>_remy_com.google.Gemini.selectedBardModeID`, `<alias>_remy_com.google.Gemini.selectedModeCategory`, `<alias>_remy_com.google.Gemini.selectedThinkingLevel`, `<alias>_stcUseReasoning`, `<alias>_appMode`.
- **Computer control / CUA:** `<alias>_computerControlEnabled`, `<alias>_computerControlEverEnabled`, `<alias>_cuaAllowedURLs` (bytes, 1,753 B).
- **Onboarding / UI:** `<alias>_FirstRunChecklistProgress` (bytes, 156 B), `<alias>_shouldSendCrashesAndUsageData`, window frames, `NSNavPanelExpandedSizeForOpenMode`.
- **App-level:** `com.google.Gemini.appLanguage`, `com.google.Gemini.deviceID` (36-char UUID string), `com.google.GeminiMacOS.hasRegisteredAccessibilityTCC`, `com.google.GeminiMacOS.wasPreviouslyTrustedAccessibility`, `gemini.install.*`.

`com.google.GeminiMacOS.shareddata.plist` (24 keys): updater (`updater.driveUpdaterEnabled`, `updater.omahaV4DeltaUpdatesEnabled`, `updater.pendingUpdateBundleVersion`, `updater.pendingUpdateFirstSeenAt`), Omaha metrics, `loginItemEnabled`/`loginItemStatus`, `shortcutRegistrationStatuses`, `statusBar_*` (`statusBar_iconStyle`, `statusBar_showInMenuBar`, `statusBar_pastOnboardingUserAliases`), `hasCompletedInitialLoginItemRegistration`, `com.google.Gemini.screenshotFullChatShortcutMode`.

`com.google.GeminiMacOS.launcher.plist` (6 keys): `AppleLanguages`, status-item position, 4 feature-flag byte values.

### 1.7 Encryption envelope: ArgoCrypt / ArgoKeystore

Implemented in `Sources/GeminiTaskACPKit/Storage/ArgoCrypt.swift` and `ArgoKeystore.swift`.

**Container layout**

| Offset | Size | Content |
| --- | --- | --- |
| 0 | 8 | Magic `2E BA FE CA 2E BA FE CA` |
| 8 | 4 | Little-endian `uint32` preamble length (22–24 bytes observed) |
| 12 | N | Preamble protobuf |
| 12+N | rest | AES-GCM ciphertext followed by 16-byte tag |

**Preamble protobuf fields**

| Field | Wire | Type | Meaning |
| --- | --- | --- | --- |
| 1 | 0 | varint | `keyID` — observed 2 for chat rows and `ZENCRYPTEDOWNERGAIAID`; 1 for `auth`; 2 for `snapshot.bin` and `client_storage.enc` |
| 2 | 0 | varint | `keyVersion` — observed 1 everywhere |
| 3 | 0 | varint | `dataFormat` — observed 1 (only supported value) |
| 4 | 2 | bytes | 12-byte GCM nonce |
| 5 | 0 | varint | Declared ciphertext length — equals plaintext length + 16 (includes tag); matches payload length in 295/295 chat rows |

**Crypto:** AES-256-GCM via CryptoKit (`AES.GCM.Nonce` from field 4, 16-byte tag from the tail, ciphertext in the middle). `ArgoCrypt` enforces: keyID must be 2, dataFormat must be 1, nonce length 12, max preamble 64 KiB, max ciphertext 32 MiB.

**Keystore blob:** fetched from the generic-password Keychain item `service = "Gemini Safe Storage"`, `account = "Gemini Keys"` with `SecItemCopyMatching` and `LAContext.interactionNotAllowed = true` for non-interactive probes. Blob protobuf:

| Field | Wire | Meaning |
| --- | --- | --- |
| 1 | 0 | Magic `0xDEADBEEE` (required) |
| 2 | 2 | Repeated key entry (max 32) |

Key entry: field 1 = keyID (only 2 accepted), field 2 = key version, field 3 = creation timestamp (ignored), field 4 = 32-byte key payload (only keyID 2 with 32 bytes is used).

---

## 2. Complete SQLite Schema (ChatInfo2.store)

> The store is live while Gemini.app runs. All counts below are from the read-only snapshot taken during this scan (182 chats, 113 messages, 30,900 `ACHANGE` rows, 20,742 `ATRANSACTION` rows). A final re-read minutes later showed 183 chats / 31,051 `ACHANGE` rows, confirming the app had created one more chat during the scan.

### 2.1 Database pragmas

| Pragma | Value |
| --- | --- |
| `page_size` | 4096 |
| `journal_mode` | `wal` |
| `encoding` | `UTF-8` |
| `user_version` / `application_id` | 0 / 0 |
| `foreign_keys` | 0 |
| `page_count` / `freelist_count` | 1,133 / 2 (at scan) |

### 2.2 ZCHATINFOSTOREDMODEL

`CREATE TABLE ZCHATINFOSTOREDMODEL (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZLASTUPDATEDTIME TIMESTAMP, ZCHATUUID VARCHAR, ZROBINCONVERSATIONID VARCHAR, ZENCRYPTEDPROTOBYTES BLOB);`

**Rows: 182** (Z_PK 1–223, gaps from deleted rows).

| Column | Type | Null | Default | Observed characteristics | Inferred meaning |
| --- | --- | --- | --- | --- | --- |
| `Z_PK` | INTEGER | PK | — | 1–223, unique; equals `rowid` | Core Data primary key |
| `Z_ENT` | INTEGER | yes | NULL | Always 1 | Core Data entity id (`ChatInfoStoredModel`) |
| `Z_OPT` | INTEGER | yes | NULL | 1–1,718; median 1; 128 rows (70%) = 1; p75 180 | Optimistic-lock / update counter; equals 1 + number of update rows in `ACHANGE` (verified 182/182) |
| `ZLASTUPDATEDTIME` | TIMESTAMP | yes | NULL | 0 nulls; 812,986,108–819,416,595 (Core Data epoch: 2026-10-06 13:28 → 2026-12-19 23:43 UTC) | Last update time; proto `f3` seconds = `floor(value + 978307200)` |
| `ZCHATUUID` | VARCHAR | yes | NULL | 182 distinct, all 18 chars, prefix `c_` | Local chat UUID; unique index; equals proto `f1`; referenced by `ZCHATMESSAGESTOREDMODEL.ZCHATUUID` |
| `ZROBINCONVERSATIONID` | VARCHAR | yes | NULL | 0 nulls; 30 empty; 147 equal `ZCHATUUID`; 5 different (all 18 chars) | Server-side Robin conversation id; equals proto `f11` |
| `ZENCRYPTEDPROTOBYTES` | BLOB | yes | NULL | 0 null/empty; 88–2,590 bytes; median 147; mean 155.9 | Argo-encrypted `ChatInfo` protobuf (§3.2) |

### 2.3 ZCHATMESSAGESTOREDMODEL

`CREATE TABLE ZCHATMESSAGESTOREDMODEL (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZBYTESIZE INTEGER, ZHASTASKARTIFACTS INTEGER, ZISUSERTURN INTEGER, ZMESSAGEINDEX INTEGER, ZCREATEDTIME TIMESTAMP, ZCHATUUID VARCHAR, ZMESSAGEUUID VARCHAR, ZENCRYPTEDPROTOBYTES BLOB);`

**Rows: 113** — 57 assistant (`ZISUSERTURN = 0`), 56 user (`ZISUSERTURN = 1`); 13 chats have messages (8 same-robin, 5 differing-robin); 169 chats have none.

| Column | Type | Null | Default | Observed characteristics | Inferred meaning |
| --- | --- | --- | --- | --- | --- |
| `Z_PK` | INTEGER | PK | — | 1–358; equals `rowid` | Core Data primary key |
| `Z_ENT` | INTEGER | yes | NULL | Always 2 | Entity id (`ChatMessageStoredModel`) |
| `Z_OPT` | INTEGER | yes | NULL | 1–196; median 4; assistant mean 36.4, user mean 34.8; equals 1 + `ACHANGE` update count (verified 113/113) | Optimistic-lock / update counter |
| `ZBYTESIZE` | INTEGER | yes | NULL | Equals `length(ZENCRYPTEDPROTOBYTES)` in 113/113 rows; assistant 1,128–365,263 (median 9,051), user 202–21,085 (median 311) | Ciphertext byte length (same as proto container length) |
| `ZHASTASKARTIFACTS` | INTEGER | yes | NULL | 0 in all 113 observed rows | Flag: message carries task artifacts (not observed in this snapshot) |
| `ZISUSERTURN` | INTEGER | yes | NULL | 0 = assistant (57), 1 = user (56) | Role discriminator; matches proto `f2`/`f10` (1 = user, 2 = agent) |
| `ZMESSAGEINDEX` | INTEGER | yes | NULL | −10…24; 1 chat has 9 negative rows; per-chat contiguous except one gap | Per-chat turn index; matches proto `f9.f2.f1` as signed int |
| `ZCREATEDTIME` | TIMESTAMP | yes | NULL | 0 nulls; 2026-12-18 16:00:37 → 2026-12-19 23:42:46 UTC | DB write time; later than proto `f13` (send time) |
| `ZCHATUUID` | VARCHAR | yes | NULL | Matches a `ZCHATINFOSTOREDMODEL.ZCHATUUID` in 113/113 rows; indexed | Parent chat |
| `ZMESSAGEUUID` | VARCHAR | yes | NULL | 56 user (18 chars, prefix `r_`), 57 assistant (19 chars, prefix `rc`); unique index | Message UUID; equals proto `f1` |
| `ZENCRYPTEDPROTOBYTES` | BLOB | yes | NULL | 0 null/empty; 202–365,263 bytes | Argo-encrypted `ChatMessage` protobuf (§3.3–3.4) |

### 2.4 ZCLIENTINFOSTOREDMODEL

`CREATE TABLE ZCLIENTINFOSTOREDMODEL (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, Z_OPT INTEGER, ZINSTALLATIONCLIENTUUID VARCHAR, ZRECORDID VARCHAR, ZENCRYPTEDOWNERGAIAID BLOB);`

**Rows: 1.**

| Column | Type | Observed | Inferred meaning |
| --- | --- | --- | --- |
| `Z_PK` | INTEGER | 1 | PK |
| `Z_ENT` | INTEGER | 3 | Entity id (`ClientInfoStoredModel`) |
| `Z_OPT` | INTEGER | 1 | Update counter |
| `ZINSTALLATIONCLIENTUUID` | VARCHAR | 36 chars (UUID shape) | Installation/client identifier |
| `ZRECORDID` | VARCHAR | 25 chars | Record identifier (unique index) |
| `ZENCRYPTEDOWNERGAIAID` | BLOB | 71 bytes: Argo container, keyID 2, version 1, format 1, plaintext 21 bytes | Encrypted owner GAIA id |

### 2.5 Core Data shadow tables

**Z_PRIMARYKEY** (6 rows)

| `Z_ENT` | `Z_NAME` | `Z_SUPER` | `Z_MAX` |
| --- | --- | --- | --- |
| 1 | `ChatInfoStoredModel` | 0 | 223 |
| 2 | `ChatMessageStoredModel` | 0 | 358 |
| 3 | `ClientInfoStoredModel` | 0 | 1 |
| 16001 | `CHANGE` | 0 | 31,050 |
| 16002 | `TRANSACTION` | 0 | 20,745 |
| 16003 | `TRANSACTIONSTRING` | 0 | 8 |

**Z_METADATA** (1 row): `Z_VERSION = 1`, `Z_UUID` 36 chars, `Z_PLIST` 719 bytes. Plist keys: `NSPersistenceFrameworkVersion`, `NSPersistenceMaximumFrameworkVersion`, `NSStoreModelVersionChecksumKey`, `NSStoreModelVersionHashes`, `NSStoreModelVersionHashesDigest`, `NSStoreModelVersionHashesVersion`, `NSStoreModelVersionIdentifiers`, `NSStoreType`, `_NSAutoVacuumLevel`.

**Z_MODELCACHE** (1 row): `Z_CONTENT` 3,127 bytes.

**ATRANSACTION** (20,742–20,745 rows): `Z_PK`, `Z_ENT`, `Z_OPT`, `ZAUTHORTS`, `ZBUNDLEIDTS`, `ZCONTEXTNAMETS`, `ZPROCESSIDTS`, `ZTIMESTAMP` (FLOAT), `ZAUTHOR`, `ZBUNDLEID`, `ZCONTEXTNAME`, `ZPROCESSID`, `ZQUERYGEN` (BLOB). `ZAUTHOR`/`ZBUNDLEID`/`ZCONTEXTNAME`/`ZPROCESSID` are NULL in all rows; `ZTIMESTAMP` spans 819,302,434.75–819,417,118.57 (Core Data epoch).

**ATRANSACTIONSTRING** (2 rows): `ZNAME` = `com.google.GeminiMacOS`, `Gemini`.

**ACHANGE** (30,900 rows): `Z_PK`, `Z_ENT`, `Z_OPT`, `ZCHANGETYPE` (0 = insert: 582; 1 = update: 30,032; 2 = delete: 286), `ZENTITY` (1: 18,386; 2: 12,513; 3: 1), `ZENTITYPK`, `ZTRANSACTIONID`, `ZCOLUMNS` (BLOB, 1 byte). See §2.9.

### 2.6 Indexes, views, and triggers

No views and no triggers exist.

| Index | Table | Definition |
| --- | --- | --- |
| `Z_ChatInfoStoredModel_UNIQUE_chatUuid` | `ZCHATINFOSTOREDMODEL` | UNIQUE (`ZCHATUUID` COLLATE BINARY ASC) |
| `Z_ChatMessageStoredModel_UNIQUE_messageUuid` | `ZCHATMESSAGESTOREDMODEL` | UNIQUE (`ZMESSAGEUUID` COLLATE BINARY ASC) |
| `Z_ChatMessageStoredModel_SwiftDataIndexOnBinarychatUuid` | `ZCHATMESSAGESTOREDMODEL` | (`ZCHATUUID` COLLATE BINARY ASC) |
| `Z_ChatMessageStoredModel_SwiftDataIndexOnBinarymessageIndex` | `ZCHATMESSAGESTOREDMODEL` | (`ZMESSAGEINDEX` COLLATE BINARY ASC) |
| `Z_ClientInfoStoredModel_UNIQUE_recordID` | `ZCLIENTINFOSTOREDMODEL` | UNIQUE (`ZRECORDID` COLLATE BINARY ASC) |
| `ACHANGE_ZTRANSACTIONID_INDEX` | `ACHANGE` | (`ZTRANSACTIONID`) |
| `ATRANSACTION_ZAUTHORTS_INDEX` | `ATRANSACTION` | (`ZAUTHORTS`) |
| `ATRANSACTION_ZBUNDLEIDTS_INDEX` | `ATRANSACTION` | (`ZBUNDLEIDTS`) |
| `ATRANSACTION_ZCONTEXTNAMETS_INDEX` | `ATRANSACTION` | (`ZCONTEXTNAMETS`) |
| `ATRANSACTION_ZPROCESSIDTS_INDEX` | `ATRANSACTION` | (`ZPROCESSIDTS`) |
| `Z_TRANSACTION_TransactionAuthorIndex` | `ATRANSACTION` | (`ZAUTHOR` COLLATE BINARY ASC) |
| `Z_TRANSACTION_TransactionTimestampIndex` | `ATRANSACTION` | (`ZTIMESTAMP` COLLATE BINARY ASC) |
| `Z_TRANSACTIONSTRING_UNIQUE_NAME` | `ATRANSACTIONSTRING` | UNIQUE (`ZNAME` COLLATE BINARY ASC) |

### 2.7 ID model: ZCHATUUID vs ZROBINCONVERSATIONID
Deletion and closed-session recovery use a stricter rule than sidebar ranking. Within a read snapshot, query both columns for each bare and `c_` form, including placeholders, then repeat for the matched row’s Robin ID. Require a single physical row with matching local UUID throughout. Robin-only matches and collisions are unverifiable. To prove disappearance, check the entire saved alias set against both columns within one read transaction, even after the original UUID vanishes. Combining separate empty snapshots can miss a row whose identifier changed. Driver polling, GC finalization and restart recovery share this check. Compare the store instance, path, open generation and file identity during each operation. Recovery also requires the original persisted device and inode.


| Relationship | Rows | Share | Notes |
| --- | --- | --- | --- |
| `ZROBINCONVERSATIONID` NULL | 0 | 0% | Never NULL |
| `ZROBINCONVERSATIONID = ''` | 30 | 16.5% | All have `Z_OPT = 1`, no title (`f10`), no messages; cipher length 88–89 B |
| `ZROBINCONVERSATIONID = ZCHATUUID` | 147 | 80.8% | 8 of these have messages |
| `ZROBINCONVERSATIONID <> ZCHATUUID` | 5 | 2.7% | All 5 have messages; 0 messages reference the Robin id as `ZCHATUUID` |

- **`ZCHATUUID`** is the primary local identity: unique, 18 chars, used by the message table's `ZCHATUUID`, by proto `f1` (chat info) and `f5` (messages), and by `f31.f5.f2` (goal/chat ref).
- **`ZROBINCONVERSATIONID`** is the server-side Robin conversation id: empty until the chat is first synced/used, equals `ZCHATUUID` for most chats, differs for 5 chats (the locally-created conversations). Proto `f11` always equals it.
- **Joining rule:** messages always join through `ZCHATUUID`; to resolve an external id, match either column (as `ChatStoreReader.chats(matching:)` does: `WHERE ZCHATUUID = ?1 OR ZROBINCONVERSATIONID = ?1`). In the observed DB, no message row carries a Robin id that differs from the chat's `ZCHATUUID`.
- **Mismatch ratios:** 71 of 113 messages (62.8%) live in chats where Robin id equals chat UUID; 42 messages (37.2%) live in the 5 differing chats.

### 2.8 Sidebar ordering: verified rule

Live read-only AX scan of the running Gemini window yielded 52 sidebar rows (`AXButton` with `AXIdentifier = sidebar.conversation.<ZCHATUUID>`). Comparing that sequence with SQL candidates over all 182 rows:

| Candidate SQL order | Positional match against live AX list | Consecutive positions |
| --- | --- | --- |
| `WHERE Z_OPT > 1 ORDER BY ZLASTUPDATEDTIME DESC` | **52 / 52** | 52 / 52 |
| `ORDER BY ZLASTUPDATEDTIME DESC` (all rows) | 52 mapped, 46 consecutive | 51 / 51 increasing |
| `ORDER BY Z_PK DESC` (all rows) | 1 / 52 consecutive | — |
| `ORDER BY Z_OPT DESC` | 13 / 52 consecutive | — |
| `ORDER BY ZLASTUPDATEDTIME ASC` | 0 / 52 | — |

**Conclusions**

1. **Sort key:** `ZLASTUPDATEDTIME DESC` (equivalently proto `f3` timestamp descending). `Z_PK`/`rowid` is only a tie-breaker/insert order; it is not the sidebar sort.
2. **Membership predicate:** rows with `Z_OPT = 1` (128 rows: 30 empty Robin-less placeholders + 98 titled chats that were never updated locally) are **not** in the sidebar. All 54 rows with `Z_OPT > 1` are the sidebar's recent chats; 52 were exposed in the AX tree, and the 2 remaining are the two oldest by `ZLASTUPDATEDTIME` (ranks 53–54), beyond the loaded window.
3. **Title alone is not sufficient:** 98 rows with a proto title (`f10`) and `Z_OPT = 1` are absent from the sidebar. `Z_OPT > 1` (at least one update transaction beyond insert) is the observed discriminator.
4. **No pin/archive/delete columns exist** in the schema; sidebar grouping/ordering is entirely derived from `Z_OPT` and `ZLASTUPDATEDTIME`.

### 2.9 Mutation patterns and ACHANGE column masks

`ACHANGE.ZCOLUMNS` is a 1-byte Core Data column bitmask. Observed values per entity:

| Entity | Mask | Count | Correlates with |
| --- | --- | --- | --- |
| 1 (`ChatInfo`) | `0x40` | 18,010 | `ZLASTUPDATEDTIME` / proto refresh on chat row |
| 1 (`ChatInfo`) | `0x50` | 40 | Occurs once on 5 of the 13 chats with messages (first streaming update) |
| 1 (`ChatInfo`) | `0x60` | 222 | Repeated chat refresh during active streaming (e.g. 22 updates on the 24-message chat) |
| 2 (`ChatMessage`) | `0x10` | 6,824 | Message row update (predominantly user messages; 1,882 user-row updates vs 740 assistant-row updates) |
| 2 (`ChatMessage`) | `0x90` | 5,060 | Streaming assistant update: `ZBYTESIZE` + `ZENCRYPTEDPROTOBYTES` grow together (1,275 assistant-row updates) |
| 2 (`ChatMessage`) | `0x12` / `0x92` | 13 / 13 | Paired user/assistant rewrite events (same transaction timestamp; e.g. turn edit/regeneration) |
| 3 (`ClientInfo`) | — | 0 updates | Only the initial insert |

**`Z_OPT = 1 + update-count`** holds exactly for all 182 chat rows and all 113 message rows.

**Lifecycle evidence from the latest assistant message (`Z_OPT = 99`):**

- Insert (`ZCHANGETYPE = 0`), then 96 updates with mask `0x90` (median inter-update gap 0.10 s, p75 0.28 s, p95 4.29 s) and 2 updates with mask `0x10`.
- `ZCREATEDTIME` and `ZMESSAGEINDEX` never change after insert; `ZBYTESIZE` and `ZENCRYPTEDPROTOBYTES` change on every `0x90` update; `Z_OPT` increments on every update.
- The chat row (`ZCHATINFOSTOREDMODEL`) updates with mask `0x40` / `0x60` throughout the same window, refreshing `ZLASTUPDATEDTIME` and its encrypted proto (`f3`, `f5`, `f12`, `f13`).

**Per-column summary**

| Column | Changes during streaming? | Changes on follow-up turn? | Changes on tool consent / artifacts? |
| --- | --- | --- | --- |
| `Z_PK`, `Z_ENT`, `ZCHATUUID`, `ZMESSAGEUUID`, `ZISUSERTURN`, `ZMESSAGEINDEX`, `ZCREATEDTIME` | No | New row for each turn | No |
| `ZBYTESIZE` | Yes (grows each flush) | New row | Yes (proto grows) |
| `Z_OPT` | Yes (every flush) | New row starts at 1 | Yes |
| `ZENCRYPTEDPROTOBYTES` | Yes (full re-encrypt each flush) | New row | Yes (`f19` block `f24` action card, `f31.f5` goal status, `f31` updates) |
| `ZHASTASKARTIFACTS` | 0 in all observed rows | 0 in all observed rows | Would flip to 1 when artifacts attach (not observed) |

---

## 3. Complete Protobuf Field Manual

All rows decrypted in memory with the repository's `ArgoCrypt`/`ArgoKeystore` (keyID 2, keyVersion 1, dataFormat 1). The baseline scan covered 295 encrypted rows: 182 chat-info + 56 user messages + 57 assistant messages. Block, image, and Remy counts in §3.5, §3.7, and §3.11 were re-verified on a later snapshot of 71 assistant + 70 user rows (141 messages); other sections retain baseline-scan counts unless noted. Wire types observed: `0` (varint) and `2` (length-delimited); no fixed32/fixed64 at top level (one fixed64 appears at `f4.f13.f12.f13`).

### 3.1 Wire conventions observed

- Strings are UTF-8; UUID-shaped tokens are 18 chars (`c_` chat, `r_` user message) or 19 chars (`rc` assistant message).
- Timestamps are nested messages `{f1: seconds since Unix epoch, f2: nanoseconds}`.
- Repeated sub-messages (e.g. `f31`, `f19.f1`) are emitted as repeated top-level fields with the same field number.
- Negative `ZMESSAGEINDEX` values are encoded as 64-bit two's-complement varints (e.g. −10 → `18446744073709551606`).

### 3.2 ChatInfo proto (ZCHATINFOSTOREDMODEL)

One per chat row. Plaintext 39–~2,550 bytes. 182/182 rows decoded.

| Field | Wire | Freq (of 182) | Shape / nested structure | Inferred meaning |
| --- | --- | --- | --- | --- |
| `f1` | 2 | 182 | 18-char string | Chat UUID; equals `ZCHATUUID` (182/182) |
| `f3` | 2 | 182 | `{f1: varint seconds, f2: varint nanos}` | Last-updated timestamp; `f1 = floor(ZLASTUPDATEDTIME + 978307200)` |
| `f5` | 0 | 13 | varint 1–24 | Message-count / last-index hint; equals `MAX(ZMESSAGEINDEX)` in 10 of 13 chats with messages, equals `COUNT(*)` in 3 (the 3 chats with differing Robin id) |
| `f9` | 0 | 182 | always 1 | Status flag (active / synced) |
| `f10` | 2 | 152 | text, 10–2,464 chars | Chat title (absent in 30 Robin-less `Z_OPT=1` placeholders) |
| `f11` | 2 | 152 | 18-char string | Robin conversation id; equals `ZROBINCONVERSATIONID` (152/152) |
| `f12` | 2 | 13 | 18-char string | First/parent message UUID: equals first message UUID in the 4 two-message chats, not in the 9 multi-turn chats; never the last message UUID |
| `f13` | 2 | 13 | 19-char string | Last message UUID (assistant); equals the chat's last `ZMESSAGEUUID` (13/13) |
| `f16` | 2 | 152 | `{f1: varint 0, f2: bytes}`; `f2` empty in 150, 18-char token in 2 | Per-chat metadata/branch hint |
| `f17` | 2 | 152 | always empty bytes | Placeholder |
| `f18` | 0 | 152 | 0 (151), 1 (1) | Per-chat flag; 1 only on the largest chat |
| `f19` | 0 | 182 | 0 (154), 1 (28) | Per-chat flag (e.g. has activity/artifacts) |
| `f20` | 2 | 2 | 36-char UUID | External/group UUID (e.g. superproject); present on the two largest chats |
| `f22` | 0 | 13 | always 0 | Flag on chats with messages |

Fields absent from all 182 rows: `f2`, `f4`, `f6`–`f8`, `f14`, `f15`, `f21`, `f23+`.

### 3.3 User message proto (ZISUSERTURN = 1)

56/56 rows decoded. Plaintext 154–~20,920 bytes.

| Field | Wire | Freq | Shape / nested structure | Inferred meaning |
| --- | --- | --- | --- | --- |
| `f1` | 2 | 56 | 18-char string | Message UUID; equals `ZMESSAGEUUID` (56/56) |
| `f2` | 0 | 56 | always 1 | Sender = user |
| `f3` | 2 | 56 | text, 15–20,895 chars | User prompt / message text |
| `f4` | 2 | 3 (image variant; 70-user snapshot) | Attachment/context envelope (see §3.11) | Attachments / connected-folder context; image variant carries MIME + dimensions |
| `f5` | 2 | 56 | 18-char string | Chat UUID; equals `ZCHATUUID` (56/56) |
| `f9` | 2 | 56 | `{f2: {f1: varint messageIndex}}` | Delivery status = delivered(index); index equals `ZMESSAGEINDEX` as signed int |
| `f10` | 0 | 56 | always 1 | Role = user |
| `f13` | 2 | 56 | `{f1: seconds, f2: nanos}` | Send timestamp; identical to the paired assistant message's `f13` (47/47 pairs) |
| `f25` | 2 | 56 | `{f1: str(18 or empty), f2: str(19 or empty)}` | Conversation context pointers: `f25.1` = message at `idx−2`, `f25.2` = message at `idx−1`; both empty on the first user message (9 rows) |
| `f26` | 2 | 56 | `{f1: 18-char string}` | Self reference; equals own `ZMESSAGEUUID` (56/56) |
| `f39` | 0 | 56 | always 0 | Flag |

**`f4` structure:** the envelope is `{ f1: text, f13 { f2, f3, f4, f6, f9, f10, f12, f16 } }` with two observed variants:

- **Image attachment (3 rows, 70-user snapshot):** `f13.f4` = `https://<lh3-host>/<2 segments>`, `f12` = `"image/png"`, `f16 { f1: width, f2: height }`; full redacted shape in §3.11.
- **File/folder reference (baseline scan, 1 row, 1,073 bytes):** `f1` text 325 chars; `f13` with `f2=1`, `f3` token 40 chars, `f4` text 331 chars, `f6` text 325 chars, `f9=1`, `f10` timestamp `{f1: sec, f2: nanos}`, `f12 {f13: fixed64}`, `f16 {f1: 1151, f2: 412}`.

Fields absent: `f6`–`f8`, `f11`, `f12`, `f14`–`f24`, `f27`–`f38`, `f40+`.

### 3.4 Assistant message proto (ZISUSERTURN = 0)

57/57 rows decoded. Plaintext 1,056–~365,200 bytes.

| Field | Wire | Freq | Shape / nested structure | Inferred meaning |
| --- | --- | --- | --- | --- |
| `f1` | 2 | 57 | 19-char string | Message UUID; equals `ZMESSAGEUUID` (57/57) |
| `f2` | 0 | 57 | always 2 | Sender = agent |
| `f3` | 2 | 57 | text, 56 non-empty (113–8,666 chars), 1 empty | Markdown answer |
| `f5` | 2 | 57 | 18-char string | Chat UUID; equals `ZCHATUUID` (57/57) |
| `f9` | 2 | 57 | `{f2: {f1: varint messageIndex}}` | Delivery status = delivered(index) |
| `f10` | 0 | 57 | always 2 | Role = agent |
| `f13` | 2 | 57 | `{f1: seconds, f2: nanos}` | Turn timestamp; identical to paired user message |
| `f19` | 2 | 57 | MessageTree (§3.5), 264–359,170 bytes | Ordered activity/tool/consent blocks |
| `f21` | 2 | 53 | ThinkingState (§3.6), 102–2,532 bytes | Reasoning/thinking steps |
| `f22` | 2 | 55 | Agent/model metadata (§3.8), 865–1,038 bytes; image-context refs on 1 row (§3.11) | Model & server config snapshot; context image attachment references |
| `f25` | 2 | 57 | `{f1: str(18/empty), f2: str(19/empty)}` | Context pointers: `f25.2` = message at `idx−2` (previous assistant message, 44/48 non-empty rows); `f25.1` matches none of `idx±1/±2` (unverified; 18 chars); both empty on the first assistant turn (9 rows) |
| `f26` | 2 | 57 | `{f1: 18-char string, f2: 19-char string}` | `f26.1` = paired user message `ZMESSAGEUUID` (`r_...`, 56/56 normal turns; server-generated orphan `r_...` on backfilled error rows such as `pk=473`), `f26.2` = own `ZMESSAGEUUID` (57/57) |
| `f27` | 2 | 57 | Flags + tool-capability list (§3.8), 46–903 bytes | Capability/feature flags |
| `f28` | 2 | 57 | text, 15–21 chars | Model attribution name |
| `f29` | 0 | 57 | `0` normally, `1` on stopped/aborted backfill (`pk=473`) | `wasStopped` flag |
| `f31` | 2 | 632 (0–13/msg) | RemyProcessingState (§3.7), 30–679 bytes each; 810 blocks / 59 rows in the 71-assistant snapshot | Tool calls, goal status, progress, task-complete |
| `f32` | 0 | 57 | always 2 | Completeness state (`2 = complete`) |
| `f41` | 0 | 52 | `0` normally, `3` observed on stopped error backfill (`pk=473`) | Abort reason (`0 = unspecified`, `1 = user_stopped`, `2..5 = known failure abort`, `>= 6 = unknown`; absent in 5 rows). Unknown values are classified as `resultEvidence = .unknown` rather than folded into known failure aborts |
| `f38` | 2 | 1 (96-assistant scan, `pk=508`) | Repeated Canvas artifact payload (`18,243 B`): `f1` metadata (`f1` artifact ID/filename, `f2=1`, `f13` language/extension hint), `f3.f1.f5` raw source (`f1` payload, `f2` lang), `f4`/`f15` fenced Markdown copies, `f6` title, `f7` Canvas URL, `f8` flags | Full Canvas / SVG / code artifact paired with `f19.f1.f62` stub |
| `f46` | 2 | 51 | `{f1: 41, f2: 41, f3: 41}` | Constant metadata triple |
| `f47` | 2 | 57 | text/token, 4–10 chars | Model display name (e.g. the UI label shown in the composer) |

**Historical server backfill & turn-binding rule (live verified `pk=469`/`pk=470`/`pk=472`/`pk=473` in `c_<example_chat_id>`):**
When switching back into a chat whose previous turn was cancelled, Gemini's history refresh can insert an older server-side assistant row (e.g. `pk=469`, `"Gemini can't respond right now. Try again later.\n"`, `f13.f1` from 57 minutes earlier, `f26.f1 = r_<example_msg_id>`) **after** `armBaseline` and **before** the new user prompt row (`pk=470`, `ZISUSERTURN=1`) is persisted; later syncs can even re-insert it (`pk=473`, `idx=11 < 12`). Readers must bind assistant rows to the current turn with three DB-only guards: (1) wait for a new `ZISUSERTURN=1` row after `(baselineUserIndex, baselineUserPK)` and require assistant `(ZMESSAGEINDEX, Z_PK) > (user.ZMESSAGEINDEX, user.Z_PK)`; (2) when both `user.ZMESSAGEUUID` and assistant `f26.f1` are non-empty, require `f26.f1 == user.ZMESSAGEUUID`; (3) reject candidate user or assistant rows whose proto `f13.f1` timestamp is older than `turnStartedAt - 60s`.

**Send and Stop verification.** The bridge checks raw user PKs even when the encrypted payload is NULL or empty. A later update to such a row cannot establish a new Send. Follow-ups recheck both cursors before pressing Send. For new tasks the bridge retains the initial chat set and refreshes the message PK immediately before the press. Without a pinned target, all eligible chats share the same uniqueness check. A provisional user row in another eligible chat prevents binding even if only one row has ciphertext. A cancellation after the press uses the same check. Stop and isolation clearance apply the same timestamp and user pairing rules as reply delivery. They decode only the verified user row, including its exact PK and OPT, so rejecting a stale timestamp cannot fall back to an earlier user. The bridge checks the pinned database identity before accepting decrypted output, including when a file is replaced at the same path. The provisional-row and file replacement scenarios use synthetic fixtures.

Fields absent from all 57 rows in the 71-assistant snapshot: `f4`, `f6`–`f8`, `f11`, `f12`, `f14`–`f18`, `f20`, `f23`, `f24`, `f30`, `f33`–`f37`, `f39`–`f40`, `f42`–`f45`, `f48+`. Top-level **`f38` (Canvas payload)** was not in that 57-row set but appears in the 96-assistant scan (`pk=508`; see §3.5 / Canvas table). In particular, **`f16` (segment type) was never present** on assistant rows in this snapshot; streaming state was carried by `f32` and `f31`.

### 3.5 MessageTree f19 block taxonomy

`f19` is `Assistant_Mobile_Robin_MessageTree` (`{f1: repeated Assistant_Mobile_Robin_BlockNode}`). Re-verified across a 102-row assistant snapshot (superseding earlier tentative labels from the 71-row scan). Each block is a oneof wrapper: exactly one of the following sub-fields is present. Counts are `occurrences / messages`; `—` marks schema-known fields not observed in that snapshot.

| Block field | Occ / Msgs | Sub-structure / official message | Meaning |
| --- | --- | --- | --- |
| `f1` | 356 / 68 | `{f1: {f1: {f1: text 6–532, f2: {f1: varint code, f2: varint code, f3: {f1: {f5: 2/3}, f8, f9, ...}}}}, f2: 2/3/4}` | Status / progress line block |
| `f2` | 1 / 1 | `images` (`Images`), 401 B — see below | Image reference block (`Images.Image`) |
| `f3` | 84 / 46 | `{f1: {f1: {f1: {f1: {f1: text, f2: ...}}}, f2: 1}}` | **Formatted rich paragraph with inline style spans** (NOT a tool-call block) |
| `f4` | 48 / 33 | `{f1: {f1: {f1: {f1: ..., f2: ...}, f3: {f1: ..., f2: 2}, f4: ...}}, f2: 1/3/5, f3: 1-char token, f4: 1}` | Markdown bullet-list block (checked live rows `pk=459, 456, 453, 450` are lists, NOT consent cards) |
| `f5` | 17 / 14 | `{f1: code string (69–8,370 chars), f2: lang token (4–8 chars)}` | **Fenced code block mirror** `{f1: code, f2: lang}` (NOT web/source results) |
| `f6` | 16 / 15 | `{f1: {f1: {f1: {f1: {f1: ...}}}, f2: 1}}` | Nested prose/result mirror block |
| `f10` | 1 / 1 | `{f1: {f1: {f1: {f1: text 246, f2: ...}}}}` | **Cited/callout prose paragraph mirror** (`SELECTED_SOURCE` span referencing top-level `f22.f1`) |
| `f18` | 3 / 3 | `{f1: {f5: {f2: ..., f3: ..., f4: ...}}, f2: 32-char token}`, 25–173 KB | **Opaque YouTube Elements UI widget** (`questionnaire.eml` / `elicitations.eml`; NOT a vector drawing or raster bitmap) |
| `f21` | — | `image_generation_block` (`ImageGenerationBlock`) | Generated image block (`f21.f1` carries `f10` `im_...` ID and `f11.f1` `image_generation_content/...` URL; see below) |
| `f24` | 1 / 1 | `action_card_content` (`{f1: {f2: {f1: url}, f154: {f2, f3, f7, f9, f10=1, f11, f12, f16}, f166: {f1: 2|5, f2: {f1: path}}}}`), 1,357 B | **Blocking action / consent card** (folder access, command execution; see below) — NOT an image payload |
| `f31` | 9 / 9 | `{f1: {f32: {f1: {f18: ...}, f2: {f7}, f3: big, f4: 2}}, f3: 2}` | **Opaque `robin_button.eml` UI chrome** ("Sources" button paired 1:1 with top-level `f22`) |
| `f33` | 62 / 62 | `{f1: {f10: {f1: repeated steps, f2: 1, f3: 247,832}}, f2: {f1: {f6: {f1: {f1: token, f2: token}}}}}` | Thinking-summary mirror block |
| `f38` | — | `video_generation_block` | Video generation block (schema-known, not counted in snapshot) |
| `f52` | 5 / 5 | `{f1: repeated {f1: {f1: label}, f2: prompt}, f3: {f1: header}}` | **Follow-up suggestion chips** (`f3.f1` header + repeated `f1 {f1.f1 label, f2 prompt}`) on completed responses (`pk=400, 374, 370`); **non-blocking** on completed turns, NOT consent cards |
| `f61` | 3 / 3 | `{f1: title, f2: {f1: HTML, f2: big, f3: 200, f5: 0, f6: 0, f7: 1, f8: artifact_id}, f3: JSON, f4: {f1: category}}`, 181,795 B | **Interactive HTML document/canvas artifact** (`f1` title, `f2.f1` HTML, `f2.f8` artifact_id, `f3` JSON, `f4.f1` category; not raster bytes) |
| `f62` | 1 / 1 (96-assistant scan, `pk=508`) | `{f1: artifact_id_or_filename (43 chars), f2: title, f3: 1}`, 60 B | **Canvas artifact stub** paired 1:1 with top-level `f38` payload (`f1` matches `f38.f1.f1`) |

#### Top-level `f22` grounding sources & `f21.f7.f3.f6` search-step fallback

- **Top-level `f22`** (12 rows / 150 occurrences in the 102-row empirical check): primary web/grounding sources (paired 1:1 with `f19.f1.f31` "Sources" button chrome). Includes both web-source entries and `f10` attachment variants, deduplicated via `f21` dedupeid.
- **`f21.f7.f3.f6`** fallback: Google Search step detail inside completed `ThinkingState` steps (`f21.f7.f3`) serves as a secondary fallback when top-level `f22` sources are absent.

#### Explicit `f19.f1` block guard classification

| Category | Fields | Handling |
| --- | --- | --- |
| `handledMessageTreeFields` | `2, 13, 21, 24, 52, 61, 62` | Explicitly decoded (`2` Images, `13` legacy tool consent, `21` ImageGenerationBlock, `24` action/consent card, `52` follow-up suggestion chips, `61` HTML document artifact, `62` Canvas artifact stub merged with top-level `f38`) |
| `knownIgnoredMessageTreeFields` | `1, 3, 4, 5, 6, 10, 31, 33` | Empirically verified mirrors or UI chrome safe to ignore without warning (`1` status line, `3` rich paragraph, `4` bullet list, `5` code block mirror, `6` nested mirror, `10` cited prose mirror, `31` `robin_button.eml` Sources chrome, `33` thinking mirror) |
| `unhandledMessageTreeFields` | any other field number (e.g. **`f18`** YouTube Elements / questionnaire widget, `f38` video block) | Recorded as unknown-block guard metadata (field number only, never raw body) and surfaced in trace tokens (`unkF19`; `none` when empty) |

#### `BlockNode.f2` — `images` (`Images`)

Newly observed live in `ChatInfo2.store` (1 occurrence / 1 message, 401 B).

`Images` fields:

| Field | Name | Notes |
| --- | --- | --- |
| 1 | `images` | repeated `Image` |
| 2 | `component_feedback` | message |
| 3 | `miro_telemetry_metadata` | message |

`Images.Image` fields:

| Field | Name | Notes |
| --- | --- | --- |
| 1 | `url` | string; remote HTTPS URL |
| 2 | `description` | string; alt text |
| 4 | `attribution_spec` | message: `1 text`, `2 link_action`, `3 favicon_url` |
| 5 | `error_code` | varint |
| 6 | `style` | message: `1 use_real_image_size`, `2 original_aspect_ratio { 1 scale_to_full_width, 2 scale_to_fixed_height, 3 fixed_height }` |
| 7 | `image_type` | enum: `0 UNSPECIFIED`, `1 GENERIC`, `2 CODE_GENERATED`, `5 ICON`, `6 TINTED_ICON` |
| 8 | `ve_id` | string |
| 9 | `image_source` | enum: `0 UNSPECIFIED`, `1 CREATIVE_CONTENT_SERVICE`, `2 IMAGE_SEARCH_SERVICE` |
| 10 | `should_hide_share_button` | bool |
| 11 | `should_hide_download_button` | bool |
| 12 | `full_size_url` | string |
| 13 | `width_px` | varint |
| 14 | `height_px` | varint (`3` reserved) |

Live DB observation (redacted): `f2 { f1 { f1: https://<lh3-host>/<2 segments> (len=384, no query params), f6 { f2 { f1: 1 } }, f7: 2 (CODE_GENERATED) } }`.

#### `BlockNode.f21` — `image_generation_block` (`ImageGenerationBlock`)

Verified from Gemini.app 1.159.4 SwiftProtobuf metadata and live rows (no occurrence count recorded in the 71-row snapshot).

| Message | Fields |
| --- | --- |
| `ImageGenerationBlock` | `1 images` (repeated `GeneratedImage`), `2 more_button`, `3 is_interleaved`, `4 active_image_index`, `5 image_enlarged`, `6 prompt_starters`, `7 is_sticker_pack` |
| `GeneratedImage` (`f21.f1`) | `1 image_url`, `2 download_url`, `4 has_error`, `5 is_pending`, `10` (`im_...` generated image ID, live), `11.f1` (`http://googleusercontent.com/image_generation_content/...`, live), `12 image_metadata`, `14 image_size` |
| `GeneratedImageMetadata` | `1 generated_by` (`ImageGenerator` enum incl. Imagen/Juno/Pictor/Gempix), `2 prompt`, `3 parameters`, `5 prompt_locale`, `6 prompt_alternatives`, `7 generation_seed`, `8 image_edit_parameters`, `9 vnli_score`, `28 is_sticker` (`4` reserved) |
| `ImageSize` / `GeneratedImageSize` | `1 width`, `2 height` |

#### `BlockNode.f24` — `action_card_content` (live consent / approval card)

Confirmed live in `ChatInfo2.store` on active blocked (`pk=468`) and completed (`pk=62`) rows:

| Path | Shape / observed values | Meaning |
| --- | --- | --- |
| `f24.f1.f2.f1` | `http://googleusercontent.com/action_card_content/<id>` | Stable action card URL ID |
| `f24.f1.f154` | UI card message | Display title, body, warning, detail box, and decision buttons |
| `f154.f2` | string (e.g. `"关联文件夹"`, `"运行命令"`) | Card title |
| `f154.f3` | string | Card description / body |
| `f154.f7` | `{f1, f2.f4, f10}` | Allow button descriptor |
| `f154.f9` | `{f1, f2.f4, f10}` (e.g. `"跳过"`, `"拒绝"`) | Deny button descriptor |
| `f154.f10` | varint `1` | Observed on **both** blocked (`pk=468`) and completed (`pk=62`) rows — cannot alone distinguish pending state |
| `f154.f11` | string (optional) | Optional warning markdown |
| `f154.f12` | `{f1 icon, f2 label, f3 command/code}` (optional) | Optional detail box (e.g. command preview) |
| `f154.f16` | string (e.g. `"folder_open"`, `"shield_lock_rond100"`) | Card icon name |
| `f24.f1.f166` | action metadata message | Structured action kind & target |
| `f166.f1` | varint `5` = folder access, `2` = command execution | Action kind code |
| `f166.f2.f1` | string (e.g. `/Users/.../attachments`) | Target path (folder access) |

**Pending consent condition (distinguishing active `pk=468` from completed `pk=62`):**

`f19.f1.f24` present **AND** `f31.f5.f1 = 2` (`goal = blocked`) **AND** `!remyTaskComplete` (`f31.f14 != 1`) **AND** `!wasStopped` (`f29 != 1`). Because `f154.f10 = 1` persists on completed rows (`pk=62`), `f154.f10` must NOT be treated as an active/pending flag.

#### `BlockNode.f62` & Top-level `f38` — Canvas / SVG artifact (live `pk=508`)

Empirically observed across a 96-assistant-row scan of `ChatInfo2.store` (1 row, `pk=508`, `22,265 B` ciphertext; `pk=293, 296, 299` carry `f19.f1.f61` instead). No real identifiers or content are shown below.

**`f19.f1.f62` (stub, 60 B):**

| Field | Wire | Shape | Meaning |
| --- | --- | --- | --- |
| `f1` | 2 | string (43 chars, `<conv>_<hash>_<slug>.<ext>`) | Artifact ID / filename; equals `f38.f1.f1` |
| `f2` | 2 | string | Display title |
| `f3` | 0 | varint (`1`) | Status / version flag |

**Top-level `f38` (repeated Canvas artifact payload, 18,243 B):**

| Path | Wire | Shape | Meaning |
| --- | --- | --- | --- |
| `f38.f1.f1` | 2 | string (43 chars) | Artifact ID / filename (merge key matching `f19.f1.f62.f1`) |
| `f38.f1.f2` | 0 | varint (`1`) | Status flag |
| `f38.f1.f6` / `f7` / `f9` | 0 | varint (`0`) | Flags |
| `f38.f1.f13` | 2 | string (3 chars, e.g. `svg`) | Language / file-extension hint (must be allowlisted before disk write) |
| `f38.f1.f14` | 0 | varint (`1`) | Flag |
| `f38.f2` | 0 | varint (`1`) | Status / type varint |
| `f38.f3.f1.f5.f1` | 2 | string (5,985 B) | **Raw source payload** (e.g. `<svg ...>...</svg>`, no Markdown fences; preferred) |
| `f38.f3.f1.f5.f2` | 2 | string (3 chars, e.g. `svg`) | Raw language / extension hint |
| `f38.f4` | 2 | string (5,997 B) | Fenced Markdown copy (fallback only; outer ```` ``` ```` fence must be stripped) |
| `f38.f5` | 0 | varint (`0`) | Flag |
| `f38.f6` | 2 | string | Display title |
| `f38.f7` | 2 | string (136 chars, `https://gemini.google.com/app/...`) | External Canvas URL (`canvas-id=...&full-screen=true...`) |
| `f38.f8` | 2 | sub-message (23 B) | Action/capability flags (`f1`–`f7=1`, `f9=0`, `f12=0x07`, `f13=1`, `f14=1`) |
| `f38.f15` | 2 | string (5,995 B) | Duplicate fenced Markdown copy (secondary fallback only) |

Decoding rule: merge `f19.f1.f62` and top-level `f38` by `artifactID` (never emit both a stub card and a full card), prefer raw `f38.f3.f1.f5.f1`, strictly validate extensions against an explicit lowercase ASCII allowlist, and always persist `.svg` (like `.html`) to `~/.config/gemini-task-acp/artifacts/` with `0600` permissions and LRU pruning.

#### `BlockNode.f52` & `BlockNode.f4` clarifications (live rows)

- **`f19.f1.f52`** (verified on `pk=400, 374, 370`): post-answer follow-up suggestion chips on completed responses (`f3.f1` header + repeated `f1` `{f1.f1 label, f2 prompt}`), **NOT** blocking folder/command consent cards.
- **`f19.f1.f4`** (verified on `pk=459, 456, 453, 450`): markdown bullet-list blocks, **NOT** consent cards.
- **`f19.f1.f13` (`ROBINToolConsentBlock`, seen live)**: Verified via static protobuf metadata in `Gemini.app` and confirmed live in 4 Git-blocked turn trace logs (`goal=blocked`, `actionCards=0`, `consent=1`, `elicit=0`, `wait=1`, `unkF19=none`). Folder/command consent cards continue to use `f19.f1.f24` + `f31.f5.f1 = 2`; desktop/extension app consent cards (e.g. Git desktop) use `f19.f1.f13`. Static schema: `f1` `toolConsentPreference`, `f2` `workspaceDeniedByEecc` (bool, non-interactive), `f3` `toolData` (`f1` `name`, `f2` `title`, `f3` `description_p`, `f13` `toolPreferencePayload`, `f29` `shortDescription`), `f4` `toolConsentActions` (`f1[]` `ActionButton`: `f1` `buttonType`, `f2` `label`, `f4..f11` action `oneof` incl. `f4` `showConsentDialogAction`, `f5` `directOpenLinkAction`, `f6` `cancelAction`, `f8` `connectAction`, `f10` `updateSettingsAction`; `f2` `title`, `f3` `description_p`), `f6` `networkReauthRequiredAction` (non-app-consent).

### 3.6 ThinkingState f21

Present in 53/57 assistant messages (102–2,532 bytes).

| Path | Freq | Shape | Meaning |
| --- | --- | --- | --- |
| `f21.f3` | 53 | `{f1: {f10: {f1: repeated (176 total), f2: 1, f3: 247,832}}}` | Live thinking header container |
| `f21.f3.f1.f10.f1` | 176 | `{f1: {f1: {f1: {f1: text, f2: {f1: 0/3/5/11, f2: 8..39, f3: ...}}}}}` | Step list (same shape as `f19` block `f33`) |
| `f21.f7` | 53 | `{f2: 2, f3: repeated (167 total)}` | Completed thought steps |
| `f21.f7.f3` | 167 | `{f1: text 16–40, f2: text 8–245, f3: text 16, f4: text 13, f5: text 125, f6: {f1, f2, f3, f5: empty}}` | One thought step: header (`f1`), body (`f2`), tool header (`f3`), tool name (`f4`), extra (`f5`), tool detail (`f6`) |

`ChatMessageProto.decodeThinkingState` reads `f1`/`f2`/`f4` as live status lines and `f7.f3` steps' `f1`/`f2`/`f3`/`f4`.

### 3.7 RemyProcessingState f31

`f31` is `Assistant_Lamda_RemyProcessingState`. In the 71-assistant snapshot, 59 assistant rows contained 810 blocks. Occurrence counts below are block counts in that snapshot; `—` means no aggregate count was recorded.

| Field | Name | Occ | Shape / notes |
| --- | --- | --- | --- |
| 1 | `tool_calls` | 353 | `RemyToolCall` (see below) |
| 2 | `accessed_workspace_files` | — | Workspace file references |
| 3 | `plan_tasks` | 110 | Repeated `RemyPlanTask`: `1 title`, `2 description`, `3 status` (`RemyPlanTaskStatus`: `0 UNSPECIFIED`, `1 PENDING`, `2 COMPLETED`, `3 IN_PROGRESS`) |
| 4 | `model_thought_summary` | 809 (190 non-empty) | Status text; co-occurs with `f6` |
| 5 | `goal_status_changed` | 70 | `{f1: goal status, f2: 18-char chat id}`; `f1`: `0 UNSPECIFIED`, `1 DONE`, `2 BLOCKED`, `4 RUNNING` |
| 6 | `remy_model_thought_summary` | 190 | Progress/milestone summary |
| 7 | `all_tools_used` | 203 | Repeated `RemyToolUsed`: `1 name`, `2 favicon_uri`, `3 permission_id`, `4 tool_call_type` |
| 8 | `skill_status_update` | 6 | Skill status update |
| 9 | `goal_title` | 809 (52 non-empty) | Goal title |
| 10 | `summary` | 809 (108 non-empty) | Summary text |
| 11 | `subagent_updates` | — | Sub-agent updates |
| 12 | `browser_actuation_status_update` | — | `ActuationState`: `0 UNSPECIFIED`, `1 RUNNING`, `2 WAITING_FOR_USER`, `3 PAUSED`, `4 COMPLETED`, `5 FAILED`, `6 STOPPED`, `7 PROMPTING_USER_WITH_PREVIEW`, `8 WAITING_FOR_REAUTH`, `9 REAUTH_FALLBACK_WAITING_FOR_USER`, `10 WAITING_FOR_OPT_IN` |
| 13 | `vm_command_execution_metadata` | 4 | Newly observed |
| 14 | `is_task_complete` | 114 blocks / 58 rows | Varint `1` |
| 15 | `response_segment_metadata` | 610 | `{f1: 22-char token (id), f2: title}` |

**`RemyToolCall` (field 1):**

| Field | Name | Notes |
| --- | --- | --- |
| 1 | `explanation` | String; localized human-readable step title shown in Gemini.app (often Chinese); highest display-title priority (`explanation > summary > name`) |
| 2 | `summary` | String; often empty in live rows; secondary fallback after `explanation` (preserved in `rawInput["summary"]` when distinct) |
| 3 | `action` | String |
| 4 | `tool_call_type` | `0 UNSPECIFIED`, `1 REGULAR_TOOL_CALL`, `2 SKILL_LOADING_CALL`, `3 SKILL_ENABLE_CALL` |
| 5 | `name` | String; populated in live rows |
| 6 | `favicon_uri` | String |
| 7 | `active_plan_task_index` | Varint |
| 8 | `permission_id` | `{f1: {f1: namespace (e.g. "client", "image_gen"), f2: name (e.g. "connect_folders", "generate_image")}}` |
| 9 | `tool_execution_id` | 32-char token; **row/batch-scoped** — every `f31.f1` in the same assistant row often shares the **same** `f9` while `f10` differs per call |
| 10 | `tool_call_id` | 23–25-char token; **unique per tool call** within a row (use this for stable identity; do not merge on `f9` alone) |
| 11 | `source_urls` | Repeated string |
| 12 | `phase_id` | String |

`ChatMessageProto.decodeRemyProcessingState` decodes:

- `f1` -> structured `DecodedToolCall` (merged by `tool_call_id` f10; provisional f9 when f10 is empty and unambiguous, or stable `fallback:` disambiguation on shared f9; surfaced as ACP `tool_call` / `tool_call_update`, with T3 emitting `kind: "other"` and preserving `rawInput["inferredKind"]`).
- `f4` / `f6` / `f10` -> `remyStatusLines` (trace/phase-only; suppressed from `agent_thought_chunk` with `suppressed_f31_status`).
- `f5` -> `latestGoalStatus`; `f12` -> `latestBrowserActuationState` / `browserWaitingForUser`; `f14` -> `remyTaskComplete`.

### 3.8 Model, agent, and request metadata (f22, f27, f28, f46, f47)

**`f22`** (55/57 assistant messages, 865–1,038 bytes):

| Sub-field | Shape | Meaning (inferred) |
| --- | --- | --- |
| `f1` | token 41–42 | Request/agent id |
| `f2` | text 154–166 | Model/agent descriptor |
| `f3` | token 6–20 | Version/mode token |
| `f5` | text 32–63 | Display/config text |
| `f6` | text 156–166 | Descriptor duplicate |
| `f8` | `{f1: text 32–204}` | Label |
| `f14` | `{f1: str 10–19 or msg}` | Numeric/timestamp pair (5 rows are nested) |
| `f15` | `{f1: text 154–166, f2: 0}` | Descriptor |
| `f19` | `{f1: 241,764, f2: 258,593}` (constant) | Server feature/config ids |
| `f20` | `{f1: text 156–166}` | Descriptor |
| `f21` | token 41 | Id |
| `f22` | varint 4 | Mode enum |

**`f27`** (57/57): boolean flags `f7 = 1`, `f12 = 1`, `f18 = 1` (all others 0); `f25` (23 rows) is a repeated capability list of 38 entries: `{f1: 1001/1002/1004/1005, f2: text, f3: 1/2/5/6, f5: text, f6: text, f7: 1, f8: token}`.

**`f28`** = model attribution name (15–21 chars); **`f47`** = model display name (4–10 chars); **`f46`** = `{f1: 41, f2: 41, f3: 41}` constant.

**`resultEvidence` & `missingGeneratedImage` adjudication (content-independent):**
`ChatMessageProto` → `CachedDecodedRow` → `DBReplySnapshotCombiner` (`DBTurnResultEvaluator`) → `DBReplySnapshot` → `DBTurnCoordinator` → `TurnObservation` carries a body-free `TurnResultEvidence` enum (`.none`, `.retrying`, `.failed`, `.unknown`) and `missingGeneratedImage: Bool` (set **only** when `f19.f1.f21` `GeneratedImage.f4` `has_error == true`; `f5` `is_pending == true` does **not** set it).
- `f32 = 2` (complete) / `f16 = 2` (final) only prove content shape and `f9.f2` (delivered) only proves message delivery; neither can override an unresolved `f9.f3` non-retryable failure, `f41 = 2..5`, or latest `f31.f5.f1 = 3` (`failed`). Result adjudication is identical for empty text, short text, and image-only rows.
- `f41 = 2..5` is not short-circuited by `f29 = 1` (`wasStopped`) or by a retryable `f9.f3`; pure user stop (`f41 = 1` and/or `f29 = 1` with no failure/unknown/contradiction) stays `.none` / `completionSignal = .stopped`.
- Absent `f9` / `f41` remain `.none` (compatible with normal omitted fields). Present-but-unknown `f9` oneof branches, unknown `f41 >= 6`, wrong wire types, nested `f9`/`f31` decode failures or truncations, conflicting repeated `f9`/`f41`, and mutually exclusive terminal states without ordering/recovery proof (e.g., `user_stopped` + failure, explicit task success + failure on the same row or across mismatched turns) report `.unknown`.
- Same-PK higher-`Z_OPT` updates replace the prior version and can clear failure or `missingGeneratedImage`. Across distinct rows in the same turn, only a strictly ordered same-turn successor with explicit task success (`remyTaskComplete` or `goalStatus == .done`, clean/untruncated/unblocked) clears a hard failure; retryable `f9.f3` can also clear on a clean same-turn `f9.f2` delivered successor. Appended text, empty trailing rows, cache holds, and other-turn successes never clear failure.
- Raw `f9.f3.f1` error text never leaves the decoder layer (`CachedDecodedRow`, `DBReplySnapshot`, `diagnosticSummary`, `TurnObservation.error`, `probe-db`, and logs contain only redacted codes/flags).

### 3.9 Turn state machine quick reference

| Phase | SQLite signals | Proto signals (assistant) | Proto signals (user) |
| --- | --- | --- | --- |
| Submitted | New user row (`Z_OPT = 1`), new chat row update (`Z_OPT` +1, `ZLASTUPDATEDTIME` refreshed) | — | `f1`/`f5` ids, `f3` prompt, `f9.f2.f1 = idx`, `f13` send time, `f25`/`f26` context links |
| Thinking | Assistant row inserted (`Z_OPT = 1`, small `ZBYTESIZE`) | `f21` present (`f7.f3` steps), `f32 = 1` (partial) while streaming, `f31` progress blocks | — |
| Tool consent / waiting user | Assistant row keeps growing; `Z_OPT` increments | `f19.f1.f24` (`action_card_content`) or `f19.f1.f13` (`ROBINToolConsentBlock`, seen live in Git-blocked traces) present **AND** (`f31.f5.f1 = 2` (`blocked`) or `activeToolConsentBlock`, where `ToolConsentBlockState.isActive` requires `hasToolConsentBlock && !remyTaskComplete && !wasStopped && goalStatus != .running && goalStatus != .done`) **AND** `!remyTaskComplete` **AND** `!wasStopped` (note: `f154.f10=1` persists on completed rows like `pk=62`; `f52` is post-answer follow-up chips, not consent) | — |
| Streaming | Repeated `0x90` updates on assistant row; `ZBYTESIZE`/`ZENCRYPTEDPROTOBYTES` grow; `Z_OPT` increments | `f32 = 1` (partial), `f21` updates, `f31` blocks accumulate; `f3` text grows | — |
| Complete | Final `0x90` update; `Z_OPT` stops | `f32 = 2` (complete), `f31.f14 = 1` (taskComplete), `f31.f5.f1 = 1` (done), `f9` delivered, `resultEvidence = .none` | — |
| Stopped | `Z_OPT` stops | `f29 = 1` (wasStopped) and/or `f41 = 1` (userStopped) with no failure/unknown/contradiction (`resultEvidence = .none`) | — |
| Retrying | Waiting for update | `f9.f3` `{retryable: true}` without `f41 = 2..5` or contradiction (`resultEvidence = .retrying`, `completionSignal = .streaming`, approval suppressed) | — |
| Failed | `Z_OPT` stops | `f9.f3` `{retryable: false}`, `f41 = 2..5` (even with `f29 = 1` or retryable `f9`), or latest `f31.f5.f1 = 3` (`failed`) without recovery (`resultEvidence = .failed`, `completionSignal = .unknown`, independent of text/image presence) | — |
| Unknown | `Z_OPT` stops or truncated | Unknown `f41 >= 6`, unknown `f9` branch, corrupted/truncated `f9`/`f41`/`f31` control fields, or unresolved mutually exclusive terminal states (`resultEvidence = .unknown`, `completionSignal = .unknown`, approval suppressed) | — |

Observed snapshot: all 57 assistant rows had `f32 = 2`, `f29 = 0`, `f9` delivered; 52 had `f41 = 0` and 5 omitted it; 8 rows had `f31.f5.f1 = 4` (running) or `2` (blocked) with `f31.f14` absent, showing that `f31` status lags the final completeness flag.

### 3.10 Decoded vs. undecoded mapping

Current decoding coverage in `ChatMessageProto.swift` and `ChatInfoProto.swift`:

| Wire path | Decoded into | Surfaced / behavior |
| --- | --- | --- |
| ChatInfo `f10` | `ChatInfoProto.decodeTitle` | Chat title |
| User/assistant `f1`, `f2`, `f3`, `f5`, `f9`, `f10`, `f13`, `f16`, `f28`, `f29`, `f32`, `f41`, `f47` | Core message fields (`DecodedChatMessage`) | UUIDs, sender/role, text, chat UUID, delivery status, timestamp, segment/completeness/abort state, `wasStopped`, model names |
| Assistant `f19` block `f24` (`action_card_content`) | `DecodedActionCard` / pending check | Folder access (`f166.f1=5`) & command execution (`f166.f1=2`) consent card payload (`f2.f1`, `f154`, `f166`); pending iff paired with `f31.f5.f1 = 2` (`blocked`) + `!remyTaskComplete` + `!wasStopped` |
| Assistant `f19` block `f13` / `f52` | `DecodedActionCard` (`source: .toolConsentF13`) + presence flags | Wire-order precedence: duplicate `f24` card IDs keep the latest occurrence (`deduplicatedActionCards` move-to-end). Non-empty but unparseable `f13`/`f24` clears prior cards on that row (`unparsedConsentAfterLastCard`); unknown `f13` button action fields `>= 12` are rejected (not treated as allow). `f13` decoded behind `GEMINI_TASK_ACP_DECODE_F13_CONSENT` (default `true`); `hasElicitationsBlock` (`f52` confirmed live as post-answer follow-up suggestion chips). Tree instance (`f19` > 64), block (`f19.f1` > 4096), or nested field caps set `controlPlaneTruncated` (`truncC=1` in diagnostics) and block pending cards / false-complete finish. |
| Assistant `f19.f2` (`Images`) / `f19.f21` (`ImageGenerationBlock`) | `DecodedGeneratedImage` | Generated/referenced images; `f19.f2` skips `ICON`/`TINTED_ICON` (`5`/`6`) and `error_code != 0`, preferring validated `full_size_url` over `url`; `f21.f1` carries `f10` (`im_...`) and `f11.f1` (`image_generation_content/...`) |
| Assistant `f21` | `thinkingLines` | `f7.f3` step lines emitted as ACP thoughts; `f5` step lines from live planning; `f1`/`f2`/`f4` live status lines parsed internally (not emitted as separate ACP chunks) |
| Assistant `f31.f1` | `DecodedToolCall` | Structured tool call -> ACP `tool_call` / `tool_call_update` (merged by `tool_call_id` f10; provisional f9 or stable `fallback:` disambiguation on shared f9; T3 emits `kind: "other"` + `rawInput["inferredKind"]`) |
| Assistant `f31.f4` / `f6` / `f10` | `remyStatusLines` | Trace/phase-only status lines; suppressed from `agent_thought_chunk` with `suppressed_f31_status` |
| Assistant `f31.f5` | `latestGoalStatus` | Goal status (`0` / `1` / `2` / `4`) |
| Assistant `f31.f12` | `latestBrowserActuationState`, `browserWaitingForUser` | Browser actuation state; waiting states 2/7/8/9/10 |
| Assistant `f31.f14` | `remyTaskComplete` | Task-complete flag |

| Assistant `f19` block `f62` + top-level `f38` | `documentArtifacts` (`DecodedDocumentArtifact`) | Canvas stub (`f19.f1.f62`) merged by `artifactID` with repeated top-level `f38` (raw `f3.f1.f5.f1` preferred over fenced `f4`/`f15`); `.svg` persisted via `DocumentArtifactStore` with allowlisted extensions and LRU prune (distinct from `BlockNode.f38` `video_generation_block`) |

**Observed but not decoded**

- **ChatInfo proto:** `f1`, `f3`, `f5`, `f9`, `f11`, `f12`, `f13`, `f16`, `f17`, `f18`, `f19`, `f20`, `f22` (only `f10` is decoded).
- **User message:** `f4` (attachment/context envelope), `f25` (context pointers), `f26` (self reference), `f39` (flag).
- **Assistant message:** `f22` (model/agent metadata and context image attachment references), `f25` (context pointers), `f26` (previous/self UUIDs), `f27` (capability flags), `f46` (constant triple).
- **Nested `f19` blocks:** `f1`, `f3`, `f4` (bullet lists), `f5`, `f6`, `f10`, `f18`, `f31`, `f33`, `f38` (decoded: `f2`/`f21` images, `f13` tool consent block, `f24` action card, `f61` HTML canvas, `f62` Canvas stub merged with top-level `f38`; presence checks for `f13`/`f52`).
- **`f21`:** `f3`/`f7.f3` sub-steps are only partially read (`f1`/`f2`/`f4` live lines, `f7.f3` steps).
- **`f31`:** `f2` (`accessed_workspace_files`), `f3` (`plan_tasks`), `f7` (`all_tools_used`), `f8` (`skill_status_update`), `f9` (`goal_title`), `f11` (`subagent_updates`), `f13` (`vm_command_execution_metadata`), `f15` (`response_segment_metadata`) are not decoded.

### 3.11 Generated image storage, attachments, and local cache verdict

#### Storage verdict: URL-only in `ChatInfo2.store`

- **No inline raster bytes:** 0 PNG/JPEG/WebP/GIF/HEIC/AVIF/BMP magic bytes across assistant rows in the 102-row snapshot (supersedes the earlier 71-row scan).
- **No Markdown/data-URI references:** assistant `f3` Markdown contains 0 `![](...)`, `<img>`, or `data:image/` references.
- **Where generated images live:** remote HTTPS URLs (`https://<lh3-host>/...`, no query params) inside `f19.f2` (`Images`) and `f19.f21` (`ImageGenerationBlock`).
- **`f18` is not a bitmap:** empirically confirmed opaque YouTube Elements UI widget (`questionnaire.eml` / `elicitations.eml`, 0 raster magic bytes); not a vector drawing or raster image.
- **`f24` is not an image payload:** `action_card_content` consent/approval card (e.g. folder access / command execution) with `f2.f1` URL ID, `f154` UI card, and `f166` metadata (1,357 B); not an image payload.
- **`f61` is not raster:** HTML slide/document artifact (embedded HTML + external URLs, 181,795 B).

#### Attachment reference shapes (redacted)

| Row type | Field | Observed | Shape |
| --- | --- | --- | --- |
| Assistant | `f22` | 1 row, 4 × 333 B | `{ f1: text, f2: url(https://<lh3-host>/<4 segments>), f3: text, f10 { f2: "image/png" }, f15 { f1: url, f2: 0 }, f19 { f1, f2 }, f21: text }` |
| User | `f4` | 3 rows | `{ f1: text, f13 { f2: 1, f3: text, f4: url(https://<lh3-host>/<2 segments>), f6: text, f9: 1, f10: timestamp, f12: "image/png", f16 { f1: width, f2: height } } }` |

#### Local cache verdict

| Location | Contents | Verdict |
| --- | --- | --- |
| `~/Library/Caches/com.google.GeminiMacOS/ZeroStateTakeoverImageCache/fsCachedData/<UUID>` | 31 WebPs on the `encrypted-tbn` host | Onboarding / UI assets only |
| `.../ZeroStateTakeoverImageCache/fsCachedData/<UUID>` | 1 PNG (192 × 192) | Onboarding / UI asset only |
| `~/Library/Caches/com.google.GeminiMacOS/Gemini/<alias>/AvatarCache/` | Empty | No conversation images |
| WebKit `NetworkCache` | Empty | No conversation images |
| `~/Library/Application Support/Gemini/` | Does not exist | No separate image store |

- 0 cache files match any conversation protobuf URL or ID.
- **App loading path:** `Gemini.app` loads `f19.f2` images via `JANElementsImageLoader` / `ELMNImageLoader` (conditional Google auth / Bearer token) and `f19.f21` images via `GeneratedImageDownloadServiceImpl` (`DownloadGeneratedImage` RPC / `GeneratedImageDownloadURLCache`).

#### ACP / T3 Code rendering contract

- **T3 Code v0.1.17 – v0.1.18+custom.3:** flattens ACP `{"type": "image"}` blocks to `[ACP image (mimeType)]` and strips `data:` URIs (re-verified against local `t3 v0.1.18+custom.3` `acpContentBlockDisplayText` on 2027-01-02; `T3CodeTurnPresenter` workaround remains required).
- **`T3CodeTurnPresenter`:** renders URL images as Markdown `![alt](https://...)`; for inline binary, saves locally with `0600` under `~/.config/gemini-task-acp/media/` and emits `![alt](file:///...)`. Direct `https://` URLs shown in T3 Code `<img>` depend on URL accessibility without Gemini.app credentials.
- **`GenericTurnPresenter`:** emits ACP v1 `image` content blocks for inline binary, and Markdown URLs for URL-only images (`mimeType` may be absent in trace when `renderMode=markdown_url`).

---

## 4. Verification and redaction notes

- **Read-only guarantee:** every SQLite connection used `mode=ro` + `PRAGMA query_only=ON`; no write, checkpoint, vacuum, or schema change was issued. The database file mtime/size changed only because Gemini.app itself was running.
- **Keychain:** decryption used the repository's `ArgoKeystore` with `SecItemCopyMatching` and `interactionNotAllowed = true`; the key blob was zeroed in memory after parsing and never written to disk or printed.
- **Redaction scan:** the finished document was scanned for the local username, `@` email patterns, `c_`/`r_`/`rc` id strings, hex key material, and conversation text; none are present. All identifiers are described by shape/length/equality only.
- **Temporary artifacts & live inspection:** probe sources, binaries, and decrypted structural dumps lived under `/tmp/gtacp-doc-db-probe-*` and were removed after analysis. To inspect a specific row's decrypted protobuf structure read-only, use `probe-db --pk <N> --dump-proto`.
