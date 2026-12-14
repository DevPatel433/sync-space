# SyncSpace

An offline-first, collaborative task board for iOS, built to show general-purpose mobile engineering: a local-first data model, a real sync protocol with conflict handling, a modular Swift package, and a test suite that can replay failure scenarios deterministically.

Swift 5.10 · SwiftUI · MVVM-C · Swift Concurrency + Combine · SwiftData · REST + SSE · dependency injection · Swift Packages · XCTest + XCUITest

> **Verification status — please read.** This project was written in an environment with **no Swift toolchain**. The Node reference backend and its 23 tests were run and pass. **None of the Swift code has been compiled or run**, including its tests. It was written and cross-checked by hand against declarations, so expect a handful of compile errors on the first build in Xcode. See [Verification](#verification) for what that means and how to close the gap quickly.

## What it does

| Requirement | Where it lives |
|---|---|
| Create and manage projects | `FeatureProjects` (list, search, archive, create sheet) |
| Task boards with drag-and-drop | `FeatureBoard` (`Transferable` drag payload, drop between cards and onto columns, context-menu and VoiceOver "Move to…" alternatives) |
| Real-time collaboration | Server-Sent Events as a "something changed, pull now" hint; sync stays correct if the stream drops |
| Offline creation and editing | Every write commits locally first, in one transaction together with a queued mutation (transactional outbox) |
| Background sync when the network returns | `NWPathMonitor` → sync engine; exponential backoff with jitter; `BGAppRefreshTask`; silent push; foreground sync |
| Conflict resolution | Field-level last-writer-wins with hybrid logical clocks, plus a causal conflict detector that tells the user when their unsynced edit lost, with a one-tap "restore mine" |
| Push notifications | APNs alert on assignment, silent `content-available` push to trigger sync, deep links `syncspace://project/<id>/task/<id>` |
| Local persistence | SwiftData (`VersionedSchema` + `SchemaMigrationPlan`), one store file per user |

## Quick start

Requirements: Xcode 15.4+ (iOS 17 SDK), [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), Node 20+ for the optional backend.

```bash
xcodegen generate          # creates SyncSpace.xcodeproj from project.yml
open SyncSpace.xcodeproj
```

**Demo mode, no backend needed.** Run the `SyncSpace (Demo)` scheme. It seeds two projects, simulates a teammate, and adds a *Demo* section to the account menu:

- *Go offline* toggle: create and edit tasks while offline, flip it back, watch the status bar drain the queue.
- *Teammate edits a task*: a simulated teammate changes a task through the same sync path a real device uses.
- *Conflict scenario*: you and the teammate edit the same field while offline. After reconnecting, the conflict banner appears, and *Restore mine* re-applies your value so it wins on every device.

Demo data is in memory and resets on launch.

**Live mode.** Start the backend, then run the `SyncSpace (Live)` scheme:

```bash
cd backend
npm start                      # http://localhost:8080, data in ./data.json
```

Sign in with any name (the reference backend creates the user on first login). Sign in under two different names on two simulators to collaborate. The backend URL is the `SYNCSPACE_BACKEND_URL` build setting in `project.yml`. Backend settings: `PORT`, `SYNCSPACE_SECRET` (token signing key), `SYNCSPACE_DATA` (file path), `SYNCSPACE_DEBUG=1` (enables `/v1/debug/push`, which lists recorded push payloads; off by default).

Pushes are delivered to a recording gateway rather than to Apple's servers. The payloads are exactly what the app handles; wiring a real APNs client is a drop-in replacement for `RecordingPushGateway`.

## Running the tests

```bash
cd backend && node --test                                   # 23 tests, zero dependencies
cd Packages/SyncSpaceKit && swift test                       # unit + integration tests (macOS 14+)
xcodebuild test -project SyncSpace.xcodeproj -scheme "SyncSpace (Demo)" \
  -destination 'platform=iOS Simulator,name=iPhone 15'       # XCUITests
```

CI (`.github/workflows/ci.yml`) runs all three.

## Repository layout

```
backend/                       Reference sync server (Node, no dependencies) + tests
Packages/SyncSpaceKit/         All logic and UI, split into Swift Package targets
  Sources/SyncCore             Domain, HLC, CRDT merge, fractional index, ports (protocols)
  Sources/SyncEngine           Sync actor, conflict detector, repositories
  Sources/Persistence          SwiftData store
  Sources/Networking           REST + SSE client, Keychain session store
  Sources/SyncTesting          In-memory store, loopback server, deterministic test doubles
  Sources/DesignSystem         Tokens and shared SwiftUI components
  Sources/Feature{Projects,Board,Task,Sync}   SwiftUI views and view models
  Tests/                       One test target per layer
App/                           App target: composition root, coordinator, push, demo mode, UI tests
project.yml                    XcodeGen spec (Info.plist keys, entitlements, schemes)
docs/ARCHITECTURE.md           Design decisions, protocol, trade-offs
```

Module boundaries are enforced by the compiler. A feature module can import only `SyncCore` and `DesignSystem`, so it cannot reach SwiftData or URLSession even by accident. Only the app target knows the concrete types and wires them together.

## Verification

| Part | Status |
|---|---|
| Backend (`backend/`) | **Run.** 23/23 tests pass: HLC ordering, fractional index vectors, merge convergence property tests, auth, ACL, idempotency, conflicts in both arrival orders, pagination, SSE, push payloads, restart persistence. |
| Swift package and app (~8,000 lines) | **Not compiled, not run.** No Swift toolchain was available. The code was written against Swift 5.10 / iOS 17 / macOS 14 and checked by reading and by mechanical sweeps (call sites against declarations, imports against symbols, iOS-only APIs in macOS-built targets, UI-test identifiers against views). Those checks found and fixed real defects: a stale "Syncing…" banner, three files missing `import Combine`, a macOS-incompatible SwiftUI API, a too-small drop target in empty columns, and brittle UI-test queries. Errors that only a compiler finds are still likely. |
| Cross-language parity | The fractional-index test vectors are asserted identically in the JS and Swift suites, so a mismatch between client and server will show up as a failing test on first run. |

Suggested first steps on a Mac: `swift test` in `Packages/SyncSpaceKit` (fastest feedback; fix compile errors module by module in dependency order: `SyncCore`, `SyncEngine`, `Persistence`, `Networking`, features), then run the Demo scheme, then the UI tests. The Swift tests were written to be deterministic (injected clock, ID generator, sleeper and network switch; no real timers in the engine tests), so a failure points at a real discrepancy rather than flakiness.

## Known simplifications

- Demo mode keeps its store and loopback server in memory; it is for exploring, not persistence.
- The reference backend is single-process with a JSON file. It is a faithful implementation of the protocol, not a production service.
- `SyncTesting` is linked into the app only so demo mode can run the real engine against an in-process server.
- Signing out keeps the per-user database on disk so the next sign-in is instant; a "remove local data" option would be a small addition.
- Push delivery is simulated (see above).
