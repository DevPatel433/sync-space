# Architecture

This document explains the decisions that matter, in the order a reader usually asks about them. It is also honest about what is simulated and what has and has not been verified.

## 1. Principles

1. **The local database is the source of truth for the UI.** Screens observe SwiftData; they never wait on the network. Writes succeed immediately, and sync is a background concern that reports its status.
2. **Sync is a protocol, not a feature of the networking layer.** It has a defined data model, idempotency rules, ordering rules and failure behavior, and it is tested at that level.
3. **Dependencies point inward.** Domain and sync logic know nothing about SwiftUI, SwiftData or URLSession; they talk to protocols (ports). The compiler enforces this through Swift Package target dependencies.
4. **Everything non-deterministic is injected** (time, IDs, sleeping, connectivity, the remote), so failure scenarios can be replayed exactly.

## 2. Module graph

```
                        ┌────────────┐
                        │  App       │  composition root, coordinator, push, demo mode
                        └─────┬──────┘
        ┌───────────┬─────────┼───────────┬──────────────┐
        ▼           ▼         ▼           ▼              ▼
  Feature{Projects,Board,Task,Sync}   SyncEngine     Persistence    Networking     SyncTesting
        │    │                          │               │              │               │
        │    └──► DesignSystem          └───────┬───────┴──────┬───────┴───────────────┘
        ▼                                       ▼              ▼
        └──────────────────────────────────►  SyncCore  ◄──────┘
```

- `SyncCore`: domain types, hybrid logical clock, merge, fractional index, and the ports (`RemoteAPI`, `LocalStore`, `TimeSource`, `IDGenerating`, `Sleeping`, `ConnectivityMonitoring`) plus repository protocols. Foundation only.
- `SyncEngine`: the `SyncEngine` actor, `ConflictDetector`, outbox coalescing, and the repository implementations that features use.
- `Persistence`: the SwiftData `LocalStore`.
- `Networking`: the URLSession `RemoteAPI`, SSE parser, Keychain-backed session store.
- `Feature*`: SwiftUI views and `@MainActor` view models. They import only `SyncCore` and `DesignSystem`.
- `SyncTesting`: an in-memory `LocalStore`, an in-process server (`InMemoryServer`) with a `LoopbackRemote`, and controllable doubles. Used by tests and by demo mode.

## 3. Data model: replicated records of timestamped fields

Each entity (project or task) is an `EntityRecord`: an id, a kind, a project id, and a dictionary of **fields**. Each field is a `Stamped` value:

```
Stamped { value, stamp: HLC, prev: HLC? }
```

**Hybrid logical clock.** `HLC` is `(wallMillis, counter, nodeID)`. The wire format is `"<15-digit wall ms>-<4-hex counter>-<nodeID>"`, so string order equals causal order. `HLClock` ticks on local writes and observes remote stamps, so a device with a slow wall clock still orders its writes after everything it has seen. Counter overflow borrows the next millisecond. Node IDs may contain dashes, so parsing splits at most twice.

**Merge** is per-field "highest stamp wins". It is commutative, associative and idempotent, which is what lets devices converge regardless of delivery order or duplication. The property tests (random operation sets applied in shuffled orders, with duplicates) run in both the JS and Swift suites.

**Why field-level, not whole-record.** Two people editing different fields of the same task (one retitles, one reassigns) should both keep their change. Only edits to the same field compete.

**Deletes** are writes to a `deleted` field (a tombstone), so they merge like everything else and undo is simply another write.

## 4. Sync protocol

### Writing (client)

`SyncEngine.write` does the following in one `LocalStore` batch (one SwiftData save, rolled back on failure):

1. Stamp the changed fields with the HLC.
2. Merge them into the stored record.
3. Append a `Mutation` (id, record id, fields with stamps and `prev`) to the outbox.

The UI updates from the store immediately. If the process dies between steps, there is no partial state, because the record and its mutation commit together (transactional outbox).

### Push

The engine coalesces the outbox per record before sending (several quick edits become one mutation per field set; the earliest `prev` is kept so causality is not lost; the wire id is the last source id). The server applies mutations idempotently by mutation id, so a retry after a lost response is harmless, and it reports per-mutation rejections (permanent) separately from transient failures (retry with backoff).

### Pull

The client pulls from a server sequence cursor, paged with `hasMore`, merging each record with the same function the server uses. The cursor advances only after the page is applied and saved.

### Real time

`GET /v1/events` is a Server-Sent Events stream used purely as a **pull hint**. The server sends a `hello` on connect, then a small event per change. The client reacts by pulling. Because the stream carries no data of its own, a dropped connection, a missed event or a duplicate cannot cause divergence. At worst, the next foreground, push or timer-driven sync catches up.

### Triggers

Foreground (`scenePhase`), connectivity change (`NWPathMonitor`), SSE hint, silent push, `BGAppRefreshTask` (`com.syncspace.refresh`), pull-to-refresh, and a local write. All of them call the same `syncNow()`, which **joins** a running cycle rather than starting a second one, so there is never concurrent push/pull.

### Failure handling

`RemoteError.isTransient` decides whether to retry. Transient errors schedule a retry with exponential backoff and jitter (`RetryPolicy`); the status shows "Sync paused… retrying in Ns". Auth failures stop syncing and surface "session expired" instead of retrying forever. Going offline is a distinct state with its own copy that reassures the user their work is saved.

## 5. Conflict handling

Merging always produces one deterministic winner, so devices agree. The conflict feature is about **telling the person** when *their* unsynced edit lost.

`ConflictDetector` reports a conflict when, while applying a remote write to a field:

- the local value was authored by this device (`stamp.node == deviceID`),
- the remote stamp is newer,
- the remote write was **not** made with knowledge of the local one (`remote.prev != local.stamp`),
- the values differ, and
- the field is not "silent" (position and tombstones are never surfaced).

`prev` is the key. Each write records the stamp of the value it replaced, which gives causality without vector clocks. A remote edit that was made *after seeing* our value is a normal update, not a conflict.

The user can **keep theirs** (dismiss) or **restore mine**: a fresh write of the local value whose `prev` is the current stamp, so it wins everywhere and does not bounce back as another conflict. Dismissed conflicts are not resurrected by later syncs.

## 6. Ordering and drag-and-drop

Columns are ordered by a **fractional index**: base-62 string keys where a new key between two neighbors is generated without touching them. Moving a card is therefore a single-field write, which merges cleanly with other people's edits. (Renumbering integer positions would conflict with every concurrent move.) Keys never end in `0`, so a key always exists between any two keys. Concurrent inserts at the same spot tie-break by id, so every device shows the same order.

`BoardViewModel.drop(taskID:to:before:)` resolves the drop target against the **full** column (not the search-filtered view), so dragging while a search is active still lands where the person pointed. Drag-and-drop is also reachable without a gesture (context menu "Move to…", VoiceOver custom actions).

Shared test vectors (`between(nil,nil)`, `("a",nil)`, `("a","c")`, `("a","b")`, `(nil,"V")`, `("V","a")`) are asserted in both the JS and Swift suites so the client and server implementations cannot drift apart.

## 7. Concurrency model

- `SyncEngine` is an **actor**. All mutable sync state lives behind it. `syncNow()` joins the in-flight task; retries and connectivity/event tasks are owned by the actor and cancelled on `stop()`.
- `SwiftDataStore` is a `@ModelActor`. Each `StoreBatch` is one save with rollback.
- View models are `@MainActor` `ObservableObject`s. They consume `AsyncStream`s from repositories (`Multicast` fans one source out to many observers; each new stream gets the current value first).
- **Combine** is used where reactive composition is the natural tool: debounced search, combining filters with the task stream, debounced autosave, and suppressing short "Syncing…" flashes (`statusPublisher` is a Combine view of the engine's status). Swift Concurrency is used for everything that is asynchronous work rather than a stream of UI state.
- Libraries build with strict concurrency checking enabled.

## 8. MVVM-C

Views render view-model state and forward intents. View models never touch navigation; they call a small coordinating protocol (`ProjectsCoordinating`, `BoardCoordinating`, `TaskDetailCoordinating`, `ConflictsCoordinating`). `AppCoordinator` implements all of them, owns the `NavigationPath`, presents sheets, creates view models (so feature modules never see concrete services), and routes deep links (`syncspace://project/<id>[/task/<id>]`) and notification taps. The same path handles a tap on a push notification and a deep link from outside the app.

## 9. Dependency injection

Constructor injection of protocols everywhere, with `DependencyContainer` as a tiny typed registry used only at the composition root. `ServiceFactory` builds either the live graph (SwiftData + REST + SSE + Keychain) or the simulated one (in-memory store + loopback server). Features receive repositories, not services, so they cannot reach the engine, the store or the network.

## 10. Persistence

SwiftData models (`RecordEntity`, `MutationEntity`, `ConflictEntity`, `MetaEntity`) live in `SyncSchemaV1`, a `VersionedSchema`, with a `SchemaMigrationPlan` ready for V2. Record fields are stored as a JSON blob: the schema stays stable as fields are added, and the CRDT already defines field semantics, so the database does not need a column per field. Each user gets their own store file, so switching accounts cannot leak data. Files use `completeUntilFirstUserAuthentication` protection (best effort). Session tokens are kept in the Keychain (`AfterFirstUnlock`, so background sync works).

The `LocalStore` protocol has two implementations, SwiftData and in-memory, and one **contract test suite runs against both**, so the fast in-memory store used in most tests is guaranteed to behave like the real one.

## 11. Testing strategy

| Layer | How it is tested |
|---|---|
| HLC, merge, fractional index | Unit and property tests with a seeded generator (SplitMix64), plus shared vectors with the JS implementation |
| Sync engine | Scenario tests over `Harness`: two or more simulated devices share an `InMemoryServer`. Controllable `NetworkSwitch`, `FailureInjector` (fail next N, lose responses after the server applied them), `RecordingSleeper` (instant or suspended), `ManualTime`, `SequentialIDs`. Tests assert **final states**, not the order of internal cycles |
| Persistence | Contract suite against both stores, plus reopening the same file and per-user paths |
| REST client | `URLProtocol` stub: path encoding, headers, error mapping |
| SSE parser | Chunk boundaries, CRLF, comments, multi-line data |
| View models | Hand-written fakes and coordinator spies; Combine debounce paths |
| UI | XCUITests against Demo mode (`-UITesting`/`-DemoMode`): create project/task, offline create then sync, move via context menu, drag between columns, conflict banner and restore |
| Backend | `node --test`: auth, ACL, idempotency, conflict arrival orders, pagination, SSE, push payloads, persistence across restart, limits |

Rules the suite follows: never `await` inside an assertion autoclosure; arm failure injection *before* the write that triggers background sync; do not reuse an `AsyncStream` after its consumer stopped.

## 12. Security notes

- Bearer tokens are HMAC-SHA256 signed and verified in constant time; unknown users are rejected even with a valid signature.
- The server enforces project membership (ACL) on every push and pull; clients cannot write to projects they are not in.
- Request bodies are limited to 1 MB and push batches to 200 mutations.
- Path components are percent-encoded exactly once on the client.
- The debug endpoint that lists push payloads is disabled unless `SYNCSPACE_DEBUG=1`.
- The reference login is intentionally trivial (name only). A real deployment would replace it with Sign in with Apple or OAuth; nothing else in the protocol would change.

## 13. Trade-offs and limitations

- **Field-level LWW can discard intent for free-text fields.** If two people rewrite the same notes field, one rewrite wins. The conflict UI makes that visible and reversible. Character-level merging (a sequence CRDT) would be the next step for notes, at significant complexity.
- **Clock trust.** HLC bounds the damage of skewed clocks but a device with a clock far in the future can win ties for a while. A production server would clamp stamps that are too far ahead.
- **Tombstones are never compacted.** Fine at this scale; production would garbage-collect after all devices have acknowledged.
- **Single-process backend with a JSON file.** The protocol does not depend on that; the store is a small class behind the HTTP layer.
- **Demo mode is in-memory.** It exists to make the sync behavior explorable without infrastructure.
- **Push is simulated.** The server builds and records the exact alert and silent payloads, and the app handles them; only the APNs transport is missing.

## 14. Verification status

The Node backend and its tests were executed (23/23 pass). The Swift code, including its tests, was **not compiled or executed** because the authoring environment had no Swift toolchain. It was checked by reading and by mechanical sweeps: cross-file calls against declarations, imports against the symbols each file uses, iOS-only APIs in targets that must also build on macOS, and UI-test identifiers against the views. That process found and fixed real defects (a `SyncStatusViewModel` that could show a stale "Syncing…" after a fast sync, missing `import Combine` in three files, `horizontalSizeClass` in a macOS-built target, an undersized drop zone in empty columns, UI-test queries that depended on element types). A separate reviewer pass was attempted but could not complete. Treat the first `swift test` run as the real verification: remaining compile errors are likely to be few and local, and the deterministic test design means a failing test points at a real discrepancy.
