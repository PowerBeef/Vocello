---
status: active
owner: backend-and-platform
reviewed: 2026-12-23
summary: Local-first privacy and on-disk storage layout on both platforms — app transfers, operating-system backups, deletion semantics, diagnostics, and the repository's build-output ownership.
sourceOfTruth:
  - config/build-output-policy.json
  - scripts/lib/storage_preflight.py
  - scripts/project_storage.py
  - scripts/build_cleanup.py
  - scripts/replay_build.py
  - Sources/SharedSupport
  - Sources/iOSSupport/Services/IOSStorageProtectionPolicy.swift
  - config/ios-storage-protection-policy.json
---
# Privacy And Local Storage

Vocello performs generation and reference transcription locally; the app does not upload
prompts, reference clips, transcripts, saved voices, generated audio, or History for inference.
Users can explicitly export or share their content. Separately, operating-system backups may
include user data: the iOS storage policy includes voices, outputs, History, and its outbox in
backup, while excluding models, caches, staged downloads, and diagnostics. Local-first processing
does not mean backup is disabled. Model-download request metadata and qualified privacy-disclosure
decisions remain separate from these local-processing guarantees.

## macOS Storage

Installed/public macOS Release app support root:

```text
~/Library/Application Support/QwenVoice/
```

There is no Debug build configuration. Repository-built internal-diagnostics binaries launched with the `QWENVOICE_DEBUG` runtime gate (`DebugMode.isEnabled`, resolved once at launch) use a separate persistent development root so models, saved voices, outputs, and `history.sqlite` survive rebuilds:

```text
~/Library/Application Support/QwenVoice-Debug/
```

Repository-built internal diagnostics binaries honor this hermetic macOS override only with the
`QWENVOICE_DEBUG` master gate enabled; distributed builds cannot enable it:

```sh
QWENVOICE_APP_SUPPORT_DIR=/path/to/custom/app-support
```

Maintained macOS subtrees and preferences:

- `models/` stores installed Hugging Face model files: one model folder per mode since RF-59; a 3.0
  install's Speed and Quality folders go once the first new model verifies. Catalog-v2 installs may also use the hidden
  `.qwenvoice-components-v1/` content-addressed store; ordinary model paths remain regular hard
  links, and component liveness is derived from strict installed manifests. Deleting a model, and
  each engine start, reclaims blobs no installed manifest lists plus `trash/` and `staging/`
  leftovers of interrupted operations. A blob another hard link holds is always kept (an install
  replica, or a download that reuses it: the download hard-links each reused blob into its own
  staging until the install consumes it). Otherwise a blob published in the last 15 minutes is left
  for a later pass, except the deleted model's own blobs, which its delete reclaims at once. The
  older prepared-model overlay in `cache/native_mlx/prepared_models/` can remain on an
  upgraded install. The 4.0 actor reads the verified model directory directly.
- **Metal 4 derived weights.** No product writes any. Earlier 4.0 development builds left
  a Mimi decoder cache in `Vocello/DerivedWeights/` under the user Caches directory. It holds model-derived weights
  and can be deleted. See [decoder precision](mimi-codec-guide.md#source-precision-and-derived-weights).
- `.qwenvoice-model-update.json` (RF-59) records which modes an earlier Vocello installed whose
  model still needs its update: per mode, the earlier folders found, when, and whether the user
  stopped the update. It holds no paths outside the models folder and no user content; it is
  written durably under `.qwenvoice-model-update.lock` before any earlier folder is removed and
  deleted once every mode is updated. A damaged one is kept as
  `.qwenvoice-model-update.unreadable.json`. On a nearly full iPhone whose user agreed to remove
  the earlier models first, `.qwenvoice-components-v1/pins/model-update/` holds a hard link to each
  shared blob they held (no extra space) until a new model is installed.
- `.qwenvoice-downloads/` stores staged model downloads, partial files, resume data, and completed-range sidecars while a download is in progress. A download that reuses shared components holds a hard link to each reused blob here (no extra disk space).
- `diagnostics/model-downloads/` stores allowlisted transfer/failure summaries, capped at 200 records and 5 MB. A failure is its typed error summary, so error text, raw URLs and absolute paths are excluded (see [Diagnostics](#diagnostics)).
- `diagnostics/metrickit-memory-exit-summaries.json` and `diagnostics/crashes/` hold MetricKit's delayed daily field diagnostics when the system delivers them (DW-03, `MacMetricKitReporter`): the same bounded, allowlisted memory/exit and responsiveness document the iPhone keeps (64 records, no raw payload, call stack, path or identity), and each crash or hang payload with its exception text and path-bearing crash metadata redacted (see [Diagnostics](#diagnostics)). A launch under an app-support override (a UI or benchmark lane) does not subscribe, so a payload is never lost with a lane's temporary root. Local only.
- `outputs/CustomVoice/`, `outputs/VoiceDesign/`, and `outputs/Clones/` store generated audio unless the user chooses a different output directory. If a user-chosen directory becomes missing or unwritable, new audio falls back to these default folders and Settings shows a warning — a generation is never lost to a vanished folder. A take is named after its time and the app (`20261016_14-03-07-512_Vocello.wav`; a long-form segment adds a UUID), never after its script, because the file keeps that name in Finder, Spotlight, the share sheet, AirDrop and Files (SEC-1). Takes from earlier builds keep their `<time>_<script opening>.wav` names on disk, and Save As and Export Recovery Files give their copies the neutral name. A take is written to a hidden staging file beside its final name (`.<name>.<UUID>.tmp.wav`) and renamed into place; each engine start removes the staging files a crash left under `outputs/` once untouched for an hour (CORE-15). A user-chosen output folder is not walked.
- `outputs/bench-archive/<runID>/` holds each delivery benchmark’s manifest and take WAVs.
  The CLI adds each completed analysis, including failed quality decisions. An explicit diagnostic
  run with `--delivery --no-summary --continue-delivery-failures` can also retain a
  rejected Built-in Voice or Voice Design WAV. The archive copy requires a matching engine
  receipt. Keep the original diagnostic evidence for reanalysis. Use a fresh ID on each run.
  These files stay local and untracked. Retention is unbounded, so prune manually.
  See [delivery evidence](telemetry-and-benchmarking.md#46-delivery--prosody-cells).
- `outputs/cli/` stores the takes the `vocello` command line writes when it is given no destination:
  `vocello generate` without `--out` writes `<time>_<mode>_<generation id>.wav` here, never a name
  taken from the script; `generate --line-by-line` without `--out-dir` writes its takes here; and
  `vocello batch` without `--out-dir` writes to `outputs/cli/batch/`. It is also the one folder
  under the data root an MCP request may write audio to; anything else needs a folder the server
  was started with (`--allow-dir`). The CLI writes no History rows (RF-30), so deleting or clearing
  History never removes these files: delete them in Finder or the shell.
- `cli/requests/` is the CLI's request ledger (`CLIRequestLedger`). It makes a repeated agent
  request replay its result instead of generating again, and exists only once a request carries a
  client request id (`--client-request-id`, or `clientRequestID` in a `vocello run` or MCP request).
  The folder is readable by its owner alone (0700, its files 0600). Per id it holds a lock file and,
  once the request succeeds, one JSON entry; both are named by the SHA-256 of the id, never by the id.
  A failed request keeps no entry.
  - **What an entry holds:** a schema version, the SHA-256 of the request (not the request), the
    completion time, and the command's result as it was printed. For a single take or a long-form
    project that result names the output paths, the generation id, the model, the seed, timings, the
    audio check's report and digests and character counts of the script, the delivery instruction
    and the reference; it does not hold the script. A line-by-line request's entry keeps, per
    line, the output path, `textDigest` (the SHA-256 of the line's UTF-8 bytes) and
    `textCharacters`, never the line's text.
  - **How long:** an entry is replayed for seven days after it completed and never after. It is
    deleted by the next pruning pass, which runs with any later `vocello generate` or `vocello run`
    on that data folder, with or without an id, at most once an hour; the lock files of ids that
    kept nothing age out the same way. With no later take from the command line the expired entry
    stays on disk until the folder is deleted. The folder also holds `ledger.lock` and
    `ledger.pruned`, which are empty.
  - Deleting `cli/requests/` while no `vocello` process runs is safe: the only effect is that an
    earlier request id runs again instead of replaying.
- `voices/` stores committed saved-voice reference assets (the source audio format plus an optional `.txt` transcript sidecar). WAV, MP3, AIFF, and M4A are kept as they are; any other readable format (FLAC, Ogg, AIF, CAF) is converted to canonical WAV before the candidate is staged, through a transient `cache/normalized_clone_refs/saved-voice-import-<UUID>.wav` removed once the candidate holds its copy (MAC-09). Voices saved by earlier builds are not rewritten. Each voice is individually deletable; deleting a voice-bank member does not delete its siblings.
  Cloning from a voice whose audio is not already canonical 24 kHz mono WAV keeps a normalized copy and its mirrored transcript in
  `cache/normalized_clone_refs/<name>_<SHA-256>.wav` and `.txt`; deleting or replacing the voice removes them, unless another
  saved voice still derives the same files (A8-01).
  The 4.0 actor keeps computed clone prompts in a bounded in-memory cache. Saved voice
  audio, transcript sidecars and normalized copies remain separate private files. Older installs
  can have `<id>.clone_prompt/` and `voices/.qvoice_clone_prompts/` directories. Treat those
  files and any [serialized clone artifact](../../Packages/VocelloQwen3Core/CLONE_ARTIFACT_FORMAT.md)
  as sensitive. A manifest can contain reference text as well as digests.
- `voice-candidates/` privately stages saved-voice review candidates. Candidates are not listed or usable as saved voices, expire after 24 hours, and are removed on Cancel, Discard, or outside dismissal. When a review surface closes, a discard that cannot take the store at once (the CLI holds it) is finished by the store's next operation, and the next review save removes the review candidates of an app session that has ended (the app was quit or ended mid-review), never those of a copy still running, so a name is normally free at once. The CLI's one-shot enrollment never removes another process's review; a candidate from an earlier build or a CLI run that ended mid-enrollment, and any candidate while a newer build's journal remains, still waits for the 24-hour expiry (F-01). `voice-transactions/` holds short-lived commit/replacement/delete journals; startup reconciliation restores a pre-publication replacement, completes a post-publication commit, and completes a user-confirmed delete without resurrecting it. Reconciliation ignores hidden and non-directory entries (such as `.DS_Store`) moves a journal it cannot interpret, with every asset it holds, to `voice-transactions-quarantine/` instead of deleting it, and leaves a journal from a newer Vocello build in place. The store lock is shared with the CLI: a busy or unreconcilable store never fails engine startup, and Saved Voices report the busy state and retry.
- Reference-clip **recording** (macOS, 2026-06) uses two short-lived directories inside the recording process's own folder under the system temporary directory, `vocello-reference-recordings/<bundle identifier>_<process identifier>_<start time>/`: `voice-clone-references/` holds the in-progress capture, deleted when the record sheet closes, and `voice-enroll/` holds a stable copy while the private candidate is prepared. The Saved Voices sheet deletes the copies it recorded when it closes, after enrollment or Cancel (once a save still reading one ends); a clip recorded as a one-off Voice Cloning reference stays while the session can use it. The Mac app is unsandboxed, so every running copy (a development build, the installed release, a UI-lane launch) shares the per-user temporary directory. At launch and at quit a copy deletes its own folder and the folder of every process that has ended (no process holds its identifier, or a later process with a different start time does), never a running copy's (MAC-25). The flat `voice-enroll/` and `voice-clone-references/` folders earlier builds shared name no owner and have generic names in a directory every unsandboxed app shares, so only when no other copy of the app is running, and only the clips those builds wrote go: regular files named `<UUID>.wav` or `reference-<time>.wav`, untouched for an hour. A folder goes only once empty, and a link in its place is never followed. Only an explicitly committed candidate moves into `voices/`.
- `history.sqlite` stores local generation history. Database initialization, migration, read,
  write, or delete failures are typed and fail closed: the UI shows a degraded state and disables
  destructive history actions instead of presenting an unavailable database as empty. Its
  connection sets `PRAGMA secure_delete = ON` (SEC-5), so SQLite zeroes what a delete or clear
  frees and a deleted take's script does not stay readable in the file; space freed under earlier
  builds keeps its bytes until SQLite reuses it (there is no vacuum).
- `history-outbox/` queues published single-take audio for its pending History write when storage permits.
  The local schema-v1 JSON entry contains the generation record and is removed only after an
  idempotent SQLite commit. Startup and History entry reconcile it; the macOS recovery banner
  exposes Retry, Reveal Audio, and Export Recovery Files without putting script or path data in telemetry.
  A separate atomic clear transaction deletes database rows before pending entries or WAVs, so a
  database failure cannot leave live History rows pointing to files clear-all already removed.
  If the queue write itself fails, a visible app-wide warning offers Retry History Save and Export
  Audio without interrupting playback. The exact pending record is retained only in app-session
  memory; it is **not** crash-safe until retry creates the outbox entry. The WAV remains on disk.
  Clear-all refuses to discard an unqueued record; no storage retry regenerates audio.
- `history-outbox/long-form/` holds bounded, digest-checked acceptance journals (at most 64 pending
  entries, 8 MiB each). Candidate segments and joined WAVs have unique names. Segment/assembly/joined
  QC and manifest serialization precede the atomic manifest and transactional History update.
  Before History reads or writes, reconciliation either confirms the database commit or restores
  the prior manifest and removes only newly owned, unreferenced candidate audio. Accepted audio
  is never deleted as rollback cleanup. A journal marked resumable (the acceptance was interrupted
  by the iPhone's History suspension, IOS-11) is completed instead, with the acceptance's own checks,
  and keeps its audio (PA-30). Corrupt/unrecoverable journals remain for visible recovery;
  their private paths and generation records never enter telemetry or tracked evidence.
  History's confirmed Discard sets aside a journal Retry cannot resolve because of its own data,
  renaming it `<name>.<UUID>.unreadable` in the same folder (F-16), as it renames outbox records
  that cannot be verified with the `unverifiable` extension (A2-02). Set-aside files are never
  reconciled or exported again and are not removed by Clear History; they keep their script text
  and local paths until the app's data is deleted, in this backed-up `history-outbox/` tree. Audio
  they name that no History row holds stays with them; audio a row also holds goes with that row
  as usual. Each comes from a recovery failure the user confirmed discarding, so there is no count
  or age limit. A device failure sets nothing aside and is reported, and the notice stays for Retry.
  Unrelated standalone History remains readable; project reads and all mutations remain gated.
  Explicit Export Recovery Files includes bounded regular-file journals without interpreting their
  embedded paths. The UI warns that exports may contain private script text and paths; export
  does not repair, quarantine, upload, or delete a journal.
  Completed initial segments are saved individually before the next take/assembly, so abandoning a
  draft or relaunching does not orphan them. Whole-project acceptance still requires joined QC and
  manifest/database commit. Superseded joined outputs and replaced segment takes retain visible History rows and are deleted
  only through ordinary user-directed History deletion; no background garbage collector removes
  audio that might still be playing or exporting.
- macOS model-quality choices were retired by `RF-59` (one hybrid model per mode; legacy preference keys remain inert in app defaults). `DebugMode` isolates preferences to `com.qwenvoice.app.debug`; Release builds use `UserDefaults.standard`.
- Software updates (RF-23): Sparkle keeps its own preferences in the app's defaults (`SUEnableAutomaticChecks`, set by its permission prompt on the second launch or by Settings > Updates, and its last-check time) and stages an update it downloads under `~/Library/Caches/com.qwenvoice.app/org.sparkle-project.Sparkle/` until the install finishes. A check requests the signed `appcast.xml` from the latest GitHub release over HTTPS, at most once a day with automatic checks on, and sends no system profile; an update is offered in Sparkle's window, never installed silently (`SUAllowsAutomaticUpdates` off).

Outside the app support root, a process that hosts the engine records itself in
`~/Library/Caches/com.qwenvoice.vocello/engine-hosts/` (`EngineHostLease`; owner-only, 0700), so a
second engine on the same Mac can be warned about or, on an 8 GB Mac, refused. The `vocello` command
line and the Mac app both write a lease and read the others'. A lease is one small
JSON file, `<process id>-<UUID>.lease`, holding three fields: the process id, the host kind (`cli`
or `app`) and the start time. It holds no path, script, voice or model name. The process keeps the
file locked while its engine may be loaded and removes it when it finishes: a one-shot `vocello`
command holds its lease until it exits, and the `vocello mcp` server writes one each time it is about
to load a model and removes it when the model unloads on idle, so an idle server leaves no lease.
The Mac app writes one when a model starts to load and removes it when the engine unloads the model
and at quit, so an app with nothing loaded leaves no lease either. A lease whose process has gone is
removed by the next process that reads the folder. The folder is shared by every data root, the debug
one included, because memory belongs to the Mac.

Delete local macOS app data by quitting the app and removing the app support root or the specific
subtree above. Use the model manager for an individual model so shared components still referenced
by another installed manifest remain valid. Deleting the whole `models/` root removes both model
folders and the component store and requires downloading them again; it does not by itself clear
normal app preferences stored in `UserDefaults` (note that macOS model-quality choice is retired under `RF-59`).

Saved Voice operations hold one nonblocking OS file lock (`.voice-store.lock`) over reconciliation
and mutation for app/CLI coexistence; contention returns a typed busy error. The lock inode is
never unlinked. Commit journals v2 record publication phase and staged-audio digest; v1 remains
readable. Backups survive restoration failure, and a rolled-back witness protects them across
cleanup interruption. Once audio is published, candidate/transaction cleanup is forward-only and
cannot roll the new voice back. A cleanup failure is retained for the next reconciliation.

## iPhone Storage

The iPhone app uses the App Group:

```text
group.com.patricedery.vocello.shared
```

Its shared container is rooted under the app-owned `Vocello` subtree and is managed by `Sources/iOSSupport/Services/AppPaths.swift`.

Repository-built internal diagnostics binaries honor this hermetic iPhone override only with the
`QWENVOICE_DEBUG` master gate enabled; distributed builds cannot enable it:

```sh
QVOICE_APP_SUPPORT_DIR=/path/to/custom/app-support
```

For physical-device XCUITest, a single safe relative component such as
`model-download-acceptance` resolves beneath the app's managed Application Support root. Path
separators and traversal components are rejected. That managed leaf also receives a stable,
one-way-digested background-session identity distinct from production; the leaf and any absolute
diagnostic path are never disclosed in the identifier. Production uses the App Group container and
its historical bundle-scoped background-session identifier when the debug master gate is absent.

Maintained iPhone subtrees:

- `models/` stores verified installed model files plus the hidden catalog-v2
  `.qwenvoice-components-v1/` content-addressed store. Model-visible component paths are regular
  hard links; deletion preserves blobs still live in another strict installed manifest and reclaims
  the rest (see the macOS entry for the protections). Legacy prepared-model data under
  `cache/native_mlx/prepared_models/` stays excluded from backup. Earlier 4.0
  builds left a decoder cache in the backup-excluded `Vocello/DerivedWeights/` folder of the app's Caches
  directory. Nothing reads it any more, and iOS can remove it.
- `ios_model_delivery_state.json` under `downloads/` is the atomic schema-v2 delivery ledger. It stores only privacy-safe identifiers, relative paths, receipts, retry counts, byte progress, and terminal state.
- `downloads/staging/` is the only iPhone delivery staging tree; it holds durable delegate files plus per-model verified files, partials, and resume data, and hard links to the shared blobs a delivery reuses.
- `diagnostics/model-downloads/` stores allowlisted local transfer/failure summaries, capped at 200 records and 5 MB (the same shared store as macOS). It excludes raw URLs, absolute paths, device identity, and user data.
- `outputs/` stores generated audio, named as on macOS: since SEC-1 a new take's name carries none of
  the script, and the share sheet and the Saved outputs copy hand a take out under its own name, so a
  take made by an earlier build still shares under its old, script-bearing name (BKL-09). Settings → Models & Files → "Saved outputs" optionally copies new Built-in clips
  to a user-granted Files/iCloud folder; Design/Clone copies require the iOS export purchase.
  The internal App Group copy always remains available to History. Checking/unowned access skips
  the paid-mode external copy, not internal persistence; export manually after verification.
  Outputs do not move into Documents (`UIFileSharingEnabled` was removed from
  `Sources/iOS/Info.plist` and is banned by `verify_ios_release_artifacts.py` under `RF-73`);
  existing personal files are unchanged. StoreKit handles billing; verified access is held in app memory, without an app
  server, receipt logging or preference unlock. App Privacy is published as Data Not Collected
  (2026-10-12, RF-02); Paid Apps agreement, tax forms, and banking became Active on 2026-11-27 (RF-02; IAP review screenshot waits for RF-12). Storage-failure and original-reference recovery remain free. New generated
  Saved Voices retain source mode in enrollment metadata; legacy references are not reclassified.
  When that metadata cannot be read, the voice's own Vocello provenance decides, so a generated
  voice stays locked and a recording stays free.
  Audio that earlier History clears kept here, which nothing can reach once its rows are gone, is
  offered once for a confirmed removal in Settings → Models & Files (PA-30); audio any History row,
  queued take, pending removal or set-aside recovery record uses is never offered, and nothing is
  offered while a set-aside record cannot be read. The finished review is an empty
  `leftover-audio-reviewed` file in the same App Support root, so a run on an isolated root never
  ends the offer for the user's own.
- `voices/` stores committed saved-voice reference assets. Each row can delete only its own audio, transcript, and prepared prompt artifacts after an explicit confirmation, together with the normalized clone copy and transcript derived from its audio under `cache/normalized_clone_refs/` (A8-01); other voice-bank members remain intact.
  The 4.0 in-memory prompt cache has one slot on iOS. Hibernation, unloading or clearing
  transient caches drops it independently of saved voice files.
- `voice-candidates/` privately stages review candidates for at most 24 hours. They are invisible to the saved-voice catalog until Keep/Save commits them; Cancel, Discard, and outside dismissal remove them, and the next review save removes one an app session that ended mid-review left behind (F-01). `voice-transactions/` is the bounded recovery journal for commit/replacement/delete operations. `voice-transactions-quarantine/` keeps journals reconciliation could not interpret, with the assets they hold; nothing is deleted from it automatically. Journals written by a newer Vocello build (a newer schema version) stay in `voice-transactions/` untouched.
- `cache/imported_references/` stores app-owned materializations of WAV, MP3, AIFF, or M4A files
  selected directly from Studio Clone, selected from Voices, or opened through Files (the app's
  document types list those four formats, IOS-23), plus an adjacent `.txt` sidecar when it can be
  read. The copy runs off the main actor and refuses a file larger than audio preparation accepts
  (250 MiB, CORE-16). The sidecar is best effort (CORE-17): a Files picker grants access to the
  chosen audio alone, so an unreadable sidecar never fails the import. A sidecar is preferred;
  otherwise on-device recognition produces an editable review without uploading audio. Enrollment stages the selected reference as
  a private candidate and copies it into `voices/` only after the user confirms Save. Picker
  cancellation, import failure, enrollment cancellation, and candidate discard do not publish a
  Saved Voice or replace the current Clone draft.
- Other `cache/` subtrees store required runtime cache data.
- Reference-clip recording uses the app's own temporary directory with the macOS layout
  (`vocello-reference-recordings/<process folder>/`). The record sheet stashes the finished capture
  and deletes the capture itself; the stash copy goes when the flow closes, once a save still
  reading it ends. Each launch deletes every earlier launch's folder, so a clip a crash or jetsam
  kill stranded does not wait for the system to purge the directory. Staging files a crash left
  under `outputs/` (which is backed up) and interrupted overlay rebuilds are swept at engine start
  as on macOS (CORE-15).
- `history.sqlite` stores local generation history. Database initialization, migration, read,
  write, or delete failures are typed and fail closed: the UI shows a degraded state with a visible
  Retry action and disables destructive history actions instead of presenting an unavailable database
  as empty.
- `history-outbox/` uses the same schema-v1 atomic publication/commit/reconciliation protocol as
  macOS. The iPhone recovery banner exposes Retry and an explicit system share/export action for
  available pending audio. Clear-all is resumable and database-first. Its local marker records the
  highest History row id it saw, and a resume deletes only rows up to that id, so a take saved after
  the clear survives it; a marker written before that bound existed is abandoned rather than resumed
  unbounded. The marker is retired once its rows and pending entries are gone; audio that could not
  be removed moves to a durable removal list that a later reconcile retries.
  The same app-session-only enqueue-failure warning, bounded `long-form/` acceptance journal and
  confirmed Discard of recovery records Retry cannot use apply on iOS. Long-form generation
  continuation remains session-scoped: retained segments are
  individually durable History takes, but not an accepted project until joined QC and the entire
  acceptance commit succeed. Saved Voice locking/recovery and private recovery-file export use the
  same shared implementations on both platforms.

The iPhone app intentionally keeps shared state constrained to the App Group app-support subtree. It does not use a parallel shared-user-defaults channel for model or voice state.

The Studio drafts (scripts, voice brief, custom delivery text, language, pinned seed and the ID of
a selected saved voice) are kept in the app's own preferences under `vocello.ios.studioDrafts.v1`
so that iOS terminating the app in the background does not lose them (PA-21, IOS-09). They are
saved each time the scene leaves the foreground, stay on the device with the default data
protection class and back up like History. Only the saved voice's ID is stored: the Studio derives
its audio path and transcript from the library when it restores the draft, so no App Group path goes
stale after a backup restore and no transcript outlives a deleted voice. A reference that is not a
saved voice is never stored.

### Data protection and backup policy

`config/ios-storage-protection-policy.json` is the path-level authority. During bootstrap,
`IOSStorageProtectionPolicy` applies `NSFileProtectionCompleteUntilFirstUserAuthentication` to the
managed Vocello root and every governed subtree. This keeps local voice and generation data
encrypted while the device has not been unlocked after boot, while still allowing the established
background model-delivery session to finish after the first unlock. The app does not use the weaker
`NSFileProtectionNone` class and does not silently upgrade delivery state to
`NSFileProtectionComplete`, which would break background completion while the device is locked.

Backup behavior is intentional rather than inherited:

- downloaded models, delivery staging/ledger state, regenerable caches, candidates, transactions,
  and diagnostics are excluded from backup;
- generated outputs, committed saved voices, History, and its recoverable outbox remain included because they are
  user-created data that cannot necessarily be reconstructed;
- quarantined saved-voice journals (`voice-transactions-quarantine/`) are included too, because one
  may hold the only copy of a replaced voice; reconciliation clears the backup exclusion a journal
  carried from `voice-transactions/` when it moves it aside;
- the policy is applied to existing descendants during bootstrap, including the SQLite database
  and its WAL/SHM sidecars, so a prior file cannot keep stale attributes indefinitely.

Catalog-v2 shared model blobs are deliberately published with mode `0444` and hard-linked into
each installed model, and applying backup and data-protection metadata to one of those immutable
links can fail (seen on a signed device on 2026-09-02). Bootstrap therefore opens an
owner-write-only metadata window for an existing read-only regular file, applies the governed
attributes, and restores the exact original mode even when the metadata operation throws. This does not weaken the protection class, make model content
persistently writable, or create another model owner; policy application still completes before
the engine and background delivery coordinator are created.

The pass runs off the main actor while the launch mark shows (PA-21, IOS-06), and the
dependencies are built on the main actor only after it returns. The root and every governed
directory must take the policy, or startup shows the failure with Retry. A single descendant file
that cannot be updated is counted and retried on the next launch instead of stopping startup. The
one exception is a read-only file whose `0444` mode could not be restored after its metadata
window: that failure is always fatal, so startup shows it with Retry instead of leaving a verified
model component writable.

The deterministic policy validator rejects a missing path class, a protection mismatch, or an
unclassified maintained subtree. The [roadmap archive](../../config/roadmap-archive.json)
marks `ASR-06` done on December 4, 2026. The December 3 entry reports validation and physical
iPhone iCloud Backup exclusion on 3.2.0 build 34. That entry does not certify every file's
protection class, the 4.0 derived cache or a future signed build.

### Device proof on the signed candidate (ASR-06)

Use this checklist for an authorized storage check on the exact signed candidate. Record
the version, build and source. Follow the [preinstalled candidate procedure](ios-device-testing.md#already-installed-distribution-candidate).
Keep any device backup with the maintainer. Never pull a distribution app's private container
or substitute a development build. The available evidence comes from the following sources.

- an iPhone backup made on the Mac, whose `Manifest.db` lists every backed-up file with its data
  protection class;
- the app's own screens;
- Settings → General → iPhone Storage.

**What each step proves:**

| Step | Proves | Who |
|---|---|---|
| 1. Baseline storage | The starting size, to measure deletion against | The maintainer, in iPhone Settings |
| 2. Backup read | Which governed paths are in the backup and which are left out, and the protection class of every backed-up file | The maintainer makes the backup and authorizes the local metadata check |
| 3. Locked delivery | Downloads keep writing while the phone is locked, which the chosen class allows and `NSFileProtectionComplete` would not | The maintainer locks and unlocks the phone |
| 4. Deletion | Deleting a model, a take and a saved voice frees and removes their files | The maintainer controls deletion, followed by a second authorized metadata check |
| 5. Relaunch and restart | Startup's protection pass succeeds again and nothing is lost after a relaunch and a restart | The maintainer restarts and enters the passcode |

**Before starting:**
- The maintainer installs the verified distribution candidate over the existing data and
  sets App Language to English. Do not initiate a new beta distribution.
- Three models are Ready, History has at least one take and the benchmark clone voice is saved.
- The phone is unlocked, connected by cable and in Do Not Disturb. The Mac needs enough free
  space for a full device backup.
- Confirm authority with the maintainer before any backup access, deletion, large download
  or use of cellular data. The maintainer handles device settings, prompts and the passcode.

**1. Baseline.** In Settings → General → iPhone Storage → Vocello, record App Size and Documents &
Data.

**2. Backup read.** The maintainer chooses Back Up Now for the iPhone in Finder. For an
authorized local check, open the backup's `Manifest.plist` and `Manifest.db` read-only.
Limit the check to these rows:
- domain `AppDomainGroup-group.com.patricedery.vocello.shared`, which holds the data root `Vocello/`;
- domain `AppDomain-com.patricedery.vocello`, which holds the Studio drafts in preferences (SEC-4).

It reads paths and metadata only, never file contents, and keeps no copy of the backup. Expected:
- **Present:** `Vocello/outputs/`, `Vocello/voices/`, `Vocello/history.sqlite` with its sidecars,
  and `Vocello/history-outbox/` or `Vocello/voice-transactions-quarantine/` when they hold anything.
- **Absent:** anything under `Vocello/models/`, `Vocello/downloads/`, `Vocello/cache/`,
  `Vocello/diagnostics/`, `Vocello/voice-candidates/` and `Vocello/voice-transactions/`.
- **Protection:** every present file under `Vocello/` has class 3. Apple numbers its data
  protection classes A to D as 1 to 4, and class C, 3, is
  `NSFileProtectionCompleteUntilFirstUserAuthentication`.

If something blocks the read:
- **Encrypted backup:** reading it needs the backup password, which stays the maintainer's. Either
  they type it at a hidden prompt for a local decryption step (a decryption tool needs their
  approval to install), or the step falls back to the weaker check below.
- **Shell can't read the backup folder:** if the shell is refused without Full Disk Access, the
  maintainer copies `Manifest.plist` and `Manifest.db` from the backup folder in Finder to a folder
  available for the authorized local check outside the repository. Keep both files private.
- **Weaker fallback.** With iCloud Backup on, the maintainer can compare Vocello's backup
  size in Settings → Apple Account → iCloud → Manage Account Storage → Backups with the
  installed models. The three hybrid models shared by 3.2.x and 4.0 total about 6.70 GB in
  the catalog and about 5.34 GB on disk because [hard links](model-delivery.md#shared-component-store)
  share the 682 MB speech tokenizer. A small backup provides indirect evidence. It cannot
  identify individual exclusions or establish protection classes.

**3. Locked delivery.** In Settings → Models & Files → Voice Models:
1. Delete Voice Design. iPhone Storage should drop by about 1.54 GB, which is part of step 4. The
   model's 682 MB speech tokenizer is shared with the other installed models, so it stays, and the
   reinstall shows about a third done from the start (RF-35, BKL-39).
2. Tap Install, then Download in the confirmation (RF-41), lock the phone within 30 seconds, and
   leave it locked for 5 minutes.
3. After unlocking, the download must have progressed or reached Ready.

This step can double as RF-35's attended cellular check: run it with Wi-Fi off and Download over
cellular on, so one download proves both.

**4. Deletion.**
- **Saved voice:** RF-15's `voice-lifecycle` row saves a designed voice and deletes it through the
  app's own UI (`testDesignedVoiceSaveAndDelete`). Never delete the benchmark clone voice, which
  the lanes need.
- **Take:** delete one take made in this session from History.
- **Second backup:** an incremental one, which is faster. Read it again: the deleted take's audio
  and the throwaway voice's files must be gone, with everything else from step 2 unchanged.
  iPhone Storage should match step 1, less what was deleted.

**5. Relaunch and restart.**
1. Quit Vocello from the App Switcher and reopen it: it reaches Studio with no startup Retry, and
   History, Voices and the three Ready models are intact.
2. The maintainer restarts the iPhone and unlocks it with the passcode. Open Vocello once more and
   check the same things.

**Record and limits.** Keep the record untracked under `build/artifacts/ios/asr06/<run-id>/`:
- the backup read as path counts per governed class, with the protection classes seen;
- the iPhone Storage values;
- one line per step.

Report only an aggregate summary against the applicable release item. Keep file names,
user paths and personal data out of the report. Preserve the archived `ASR-06` result.

**Limit:** the excluded paths' own protection class can't be read on the candidate, because they
aren't in the backup. For them the evidence is step 3's locked delivery, the deterministic policy
validator, and the startup pass, which applies one class to every governed directory or stops
with Retry.

## Voice Cloning Consent

Voice cloning accepts user-provided reference audio — recorded in the app or imported through the
native Files picker/document-open route. Only clone voices you own or have permission to use.
Reference clips, transcripts, and saved voices are local files, but the user remains responsible for
rights and consent before recording, importing, or reusing them.

Both apps expose the genuine `voiceCloning_consentAcknowledgment` control in Settings (iOS:
`Settings → Privacy & Permissions`, alongside its revocation caption confirming saved voices and
history remain intact if turned off, jurisdiction-neutral AI disclosure, and AudioSeal watermark
transparency note; macOS: `Settings → Voice Cloning`, with jurisdiction-neutral disclosure footnote
and watermark transparency row, `RF-73`) and gate Clone generation and enrollment behind it. On iOS,
the first cloning action (Record, Import, Save as voice, or Studio Clone setup) surfaces the
one-time inline `IOSVoiceCloningConsentSheet` linking to Terms of Use, while Save Voice also displays
a passive one-line reminder whenever consent is off (`RF-73`). The choice is stored locally as
`vocello.voiceCloningConsent.v1`; it is not telemetry or an upload. A transcript is optional:
transcript-backed conditioning uses the supplied text, while a clip without text uses the distinct
audio-only x-vector path. Those modes have separate cache/artifact identities.

## Microphone And On-Device Transcription

Recording a reference clip uses the **Microphone** permission; transcript auto-fill for both recorded
and no-sidecar imported clips uses **Speech Recognition**. Both are requested on first use, and
recognition always runs with `requiresOnDeviceRecognition` — the audio is never sent to Apple or any
server, on macOS or iPhone. The review stays editable, Save is blocked while recognition is
unresolved, and unavailable recognition requires manual text or an explicit Use audio only choice.
Operation generations and cancellation prevent a stale recognizer result from replacing a newer
file or a user's edit. Transcripts are stored only as the local `.txt` sidecar next to the voice's
WAV. The prepared voice also stores privacy-safe enrollment metadata: a separately confirmed
reference-language value, transcript-source classification, automatic-transcription outcome, and
digest of the typed evidence. It stores no recognized text, raw error, or source path. Reference
language describes the conditioning clip only; it never selects the language of a future Clone
output. On macOS, transcription additionally requires Siri to be enabled (an OS gate — the system
silently refuses speech-recognition authorization otherwise); the app detects this and links the
relevant System Settings panes. Full permission model: [`macos-app-guide.md` §7](macos-app-guide.md#7-macos-permissions-tcc).

## Diagnostics

Diagnostics should be user-initiated. The app may write local logs or exportable diagnostic files for model download, generation, playback, and model-admission failures, but it should not report those details over the network automatically.

`scripts/privacy_scan.py` is a deterministic lexical check supporting these rules. It runs inside
`./scripts/check_project_inputs.sh` (the `contracts` lane of `scripts/dev.sh check`) and the CI
`contracts` job and rejects known private-path and credential patterns and credential file types
in repository text. It cannot prove that arbitrary text is free of prompts or transcripts, and it
cannot see what a running app writes.

Runtime diagnostics go through one projection instead (AUD-08): `DiagnosticPrivacy` in
`Sources/QwenVoiceCore/DiagnosticPrivacy.swift`. Error text is not safe to keep. A file error's
`localizedDescription` quotes the file name and its reflected description adds the absolute path;
the output names of takes from builds before SEC-1 begin with the script; a wrapped error can quote a prompt or transcript. A
persisted or exported diagnostic therefore records a failure as its typed summary, never as error
text. The summary holds the `GenerationFailureDiagnosticLogger.errorMetadata` code, the error type
and enum case, the `NSError` domain and code, the domains and codes of the errors it wraps, the
runtime stage and an HTTP status. Text a diagnostic must keep, such as an exception reason or a
runtime detail value, passes through `redactedText` or `redactedDetails`. They remove URLs, email
addresses, quoted names and absolute or home-relative paths. That redaction is best effort: it
cannot recognize an unquoted prompt. The persisted boundaries that use it:

- the model-download store (`diagnostics/model-downloads/`, with its internal-diagnostics attempt
  and trace journals): failure records and trace `errorMessage` values are typed summaries;
- the internal device-diagnostics recorder (`diagnostics/<run>/manifest.json` and
  `memory-contexts.jsonl`, in the App Group and its pullable Caches mirror): the manifest names no
  store root, and action messages are code-owned or typed summaries, redacted again on write;
- the engine's internal `native-events.jsonl`: detail values are redacted, so the prepared and
  source model directories appear as `<redacted-path>`;
- the internal device-diagnostics run sentinels (`error`, `failureDescription`) and the internal
  StoreKit record `commerce/last-purchase-error.json` (schema v2): typed summaries, except that a
  sentinel `error` from the runner's own precondition keeps that code-owned message, redacted;
- the iPhone crash observer (`diagnostics/crashes/` in the pullable Caches): its uncaught-exception
  record keeps a redacted reason, and a MetricKit payload's Objective-C exception message, format
  string and arguments, its `terminationReason` and its `virtualMemoryRegionInfo` (which can name
  a file) are redacted the same way before the payload is written. Exception names, call stacks
  and the rest of MetricKit's metadata stay for symbolication;
- the Mac MetricKit reporter (`diagnostics/crashes/` under the app-support root): the same payload
  redaction, with no uncaught-exception record.

`generation-failures.jsonl` below and the generation telemetry records were already typed;
telemetry keeps only a failure message's length and digest. Unified-log calls (`os_log`, `Logger`)
mark only code-owned identifiers and numbers public, and the crash observer's write failure logs a
typed summary. The app does not persist console output (`print`, standard error). Only the
internal device-diagnostics runners, recorders, and bench harness types (`IOSDeviceDiagnosticsRunner`,
`IOSDeviceDiagnosticsRecorder`, `IOSPullableDiagnosticsMirror` body, `IOSStartupReliabilityRunner`,
`IOSStartupReliabilityPlan`, `debug_force_critical_once`, `BenchRunContext`/`BenchSeedPolicy` —
compiled out of shipping iOS Release binaries behind `#if !os(iOS) || QVOICE_DEVICE_DIAGNOSTICS`
alongside all shipping `QVOICE_*` and `QWENVOICE_*` environment-variable reads/literals under `RF-73`,
enforced by `PROHIBITED_RELEASE_STRING_PATTERNS` in `verify_ios_release_artifacts.py`) and the iPhone app's lifecycle and
bootstrap lines (`QVoiceiOSApp`, `IOSAppBootstrap`, including the `[bootstrap] clone gate` line
`ios-engine-optimization.md` cites) still print: their lines are the stream
`scripts/ios_device.sh console` and `logs` capture, with typed summaries. The engine's
stderr channels (codec-replay memory lines, telemetry-sink and live-preview diagnostics) are
unchanged; every other app site logs through `Logger` under the rule above (DW-03). Messages shown in the
interface are not diagnostics and are unchanged. Regression tests pass synthetic failures carrying a
home-directory path, a script-derived output name, a prompt and a transcript through each tested
boundary and assert that none of them is retained (`GenerationFailureDiagnosticLoggerTests`,
`ModelDownloadLifecycleTests`, `IOSCommercePresentationTests`).

When runtime telemetry is explicitly enabled, `generation-failures.jsonl` is a privacy-reduced
schema-v3 support log capped at 200 entries and 256 KiB; schema-v2 rows remain decodable. It stores
only an allowlisted error code and classification, known lifecycle stage and model identifier,
generation mode, text length, streaming flag, timestamp, and privacy-safe request/attempt receipt
identities. It never stores prompts, transcripts, delivery copy, voice descriptions, paths, URLs,
reflected/localized errors, stack symbols, credentials, email addresses, or arbitrary metadata.
For single takes the engine journals each failed attempt once, including a retryable allocation
failure. Execution uses the prepared request receipt. Earlier failures record the sampling policy
and observed model state without inventing a runtime identity. A shared batch load failure has one
journal owner even when multiple admitted slots have telemetry. Cancellation is excluded.
The logger supports local clearing and never uploads the file.

## Repository build output

Repository-local build and QA state lives under the ignored `build/` tree. Its machine-readable
contract is `config/build-output-policy.json`; `scripts/build_output_policy.py validate` rejects an
unowned root or a tracked command that bypasses the contract.

Assistant transcripts, memory, credentials and personal settings are user-scoped developer-tool
data, not Vocello app data or repository build output. Repository workflows never read, edit,
track or prune them. The website's rules live in `website/AGENTS.md`.
The reviewed Claude Code files are `CLAUDE.md`, `website/CLAUDE.md`, and the settings, rules, skills
and read-only reviewers under `.claude/`. Personal permissions stay in the ignored
`.claude/settings.local.json`. Keep personal state and agent worktrees outside tracked configuration.

The table below is rendered from the manifest by
`python3 scripts/build_output_policy.py status --markdown`. Policy validation compares the marked
block byte-for-byte, so a manifest change cannot silently leave documentation stale.

<!-- BEGIN GENERATED BUILD OUTPUT POLICY TABLE -->
| Path | Owner | Class | Cleanup | Retention |
| --- | --- | --- | --- | --- |
| `build/cache/replay/` | scripts/replay_build.py | `cache` | `preserve` | One incremental CLI build per engine. The replay builder owns temporary source cleanup. Preserve both caches during general cleanup to avoid racing a replay. |
| `build/cache/xcode/macos/` | macOS -Onone builds: development app, CLI and deterministic test bundles | `cache` | `aggressive` | Persistent incremental macOS Xcode cache |
| `build/cache/xcode/macos-optimized/` | Optimized (-O) macOS builds: benchmark CLI and macOS XCUITest lanes | `cache` | `aggressive` | Persistent incremental optimized macOS Xcode cache; keeps the -Onone arena from recompiling after every optimized build |
| `build/cache/xcode/macos-enhanced-security/` | The Enhanced Security trial CLI (arm64e, ENABLE_ENHANCED_SECURITY; workflow audit P3-3) | `cache` | `aggressive` | Trial-only optimized arm64e macOS Xcode cache; kept apart so the -Onone and benchmark arenas never build arm64e |
| `build/cache/xcode/macos-tsan/` | Blocking macOS ThreadSanitizer subset: push CI macos-tsan job and scripts/macos_test.sh tsan | `cache` | `aggressive` | Isolated incremental macOS ThreadSanitizer Xcode cache |
| `build/cache/xcode/ios-device/` | Physical-device iOS build and XCUITest lanes | `cache` | `aggressive` | Persistent incremental physical-device Xcode cache |
| `build/cache/xcode/source-packages/` | Serialized Xcode SwiftPM resolver | `cache` | `aggressive` | Shared pinned Xcode package checkout and artifact store |
| `build/cache/swiftpm/mlx-audio-runtime/` | Owned Vocello Qwen3 Core SwiftPM commands | `cache` | `aggressive` | Persistent package-specific SwiftPM scratch cache |
| `build/cache/swiftpm/vocello-metal4-core/` | Owned Vocello Metal 4 Core SwiftPM commands | `cache` | `aggressive` | Persistent package-specific SwiftPM scratch cache |
| `build/cache/delivery-analysis/` | Retired v1 delivery evaluator and audio QC judge panel (deleted 2026-10-01); build_cleanup.py --qc-v1 removes what remains | `cache` | `aggressive` | Leftovers of the retired v1 harness: canonical PCM, analysis layers, judge snapshots, runtimes and receipts under external-models, and per-panel confirmation roots. Nothing writes here; --qc-v1 removes them except the files QC v2 hard-links (its Qwen3-ASR and Whisper large-v3 snapshots) and the pinned interpreter until QC v2 holds its copy; never promotion evidence by itself |
| `build/cache/audio-qc-corpora/` | Audio QC corpus files: the script pool's sentence sources (scripts/audio_qc_script_pool.py fetch) and the speaker corpora the take generator's Voice Clone cell reads (scripts/qc/corpora.py) | `cache` | `aggressive` | Digest-pinned corpus files, one directory per pinned commit or revision: the CC0 Common Voice sentence files the script pool is selected from, under common-voice-sentences (re-fetchable), and the speaker corpora of config/audio-qc-corpora.json with their fetch receipts, extracted WAVs and manifests (transcripts included), under <source>/<revision or zenodo-record>, whose extractions the take generator's Voice Clone cell reads through scripts/qc/corpora.py. The QC v1 fetcher and extractor retired on 2026-10-01, so the repository can no longer rebuild a speaker-corpus extraction removed here; QC v1 also left FLEURS under fleurs and its qualification corpora, which its storage cleanup removes; third-party corpus data, never committed and never evidence |
| `build/cache/qc/` | Audio QC v2 (scripts/qc.py models fetch, runtimes setup, run) | `cache` | `aggressive` | Re-creatable from the checked-in registry and pins: the digest-verified model files under models/<model-id>, the pinned runner venvs and interpreter under runtimes, and the content-addressed runner results under results/<model-id>/<audioSHA256>[.<variantKey>].json, keyed to each runner's identity; qc.py models prune removes the files and results of models the registry no longer lists; never evidence by itself |
| `build/private/qc/` | Audio QC v2 private store (scripts/qc.py label, run, queue, confirm) | `artifact` | `preserve` | The maintainer's labels and chat confirmations (labels/<batch>.jsonl, append-only), the label batches, the takes a confirm batch sends (confirm/<batch>/), listening queues, runner jobs and per-take run flags: take paths, scripts and judgements that never enter Git; only aggregates and digests are committed; preserved until the maintainer retires them |
| `build/scratch/derived-data/foundation/` | Foundation target compile-safety lane | `scratch` | `routine` | Delete after successful invocation and during routine cleanup |
| `build/scratch/derived-data/dead-code/` | Report-only dead-code scan (scripts/dead_code_report.sh): the macOS app, CLI and iOS compiles whose index store Periphery reads | `scratch` | `routine` | Deleted when the scan exits, whatever its result, and during routine cleanup |
| `build/scratch/derived-data/package-resolution/` | Serialized Xcode SwiftPM resolver | `scratch` | `routine` | Ephemeral resolver intermediates; the shared checkout lives under build/cache |
| `build/scratch/transient/` | One-off repository tooling and migration-only diagnostic probes | `scratch` | `routine` | Invocation-local helpers and obsolete untracked probes; routine cleanup removes them |
| `build/scratch/derived-data/release-macos/` | macOS release build and archive lane | `scratch` | `routine` | Isolated release DerivedData; never reused as a development cache |
| `build/scratch/derived-data/release-ios/` | Local iOS archive and export lane | `scratch` | `routine` | Isolated local archive DerivedData; never reused as a development cache |
| `build/scratch/derived-data/xcodebuildmcp/macos/` | XcodeBuildMCP macOS profile | `scratch` | `routine` | Session scratch; repository scripts remain authoritative |
| `build/scratch/derived-data/xcodebuildmcp/ios-device/` | XcodeBuildMCP physical-device iOS profile | `scratch` | `routine` | Session scratch; repository scripts remain authoritative |
| `build/scratch/derived-data/ci/` | GitHub Actions deterministic compile and archive lanes | `scratch` | `routine` | Ephemeral CI DerivedData |
| `build/artifacts/macos/` | macOS deterministic, benchmark, and profile validators | `artifact` | `governed` | Retain compact summaries and publication-repair evidence; prune raw evidence only after validation |
| `build/artifacts/ios/` | Physical-device iOS diagnostics, benchmarks, and profiles | `artifact` | `governed` | Retain compact summaries and publication-repair evidence; prune raw evidence only after validation |
| `build/artifacts/ui-tests/` | Unified macOS and physical-device XCUITest runner | `artifact` | `prune-ui-results` | Keep policy-selected passing and failure result bundles |
| `build/artifacts/diagnostics/` | Cross-platform logs, crash deltas, and local diagnostics | `artifact` | `governed` | Validator-owned; preserve unresolved failure and publication-repair evidence |
| `build/artifacts/quality-promotion/` | Source-bound public-promotion manifests and managed quality receipts | `artifact` | `preserve` | Preserve the current candidate manifest until promotion or explicit candidate retirement |
| `build/artifacts/app-store/` | Redacted model-host readiness probes | `artifact` | `preserve` | Preserve the current candidate readiness summaries until closure or explicit candidate retirement |
| `build/artifacts/symbols/macos/` | macOS build and release identity checks | `artifact` | `preserve` | Keep only symbols whose UUIDs match the current macOS app product |
| `build/artifacts/symbols/ios/` | Physical-device iOS build and archive identity checks | `artifact` | `preserve` | Keep only symbols whose UUIDs match the current iOS app product |
| `build/artifacts/foundation/` | Foundation compile-safety result bundles and logs | `artifact` | `routine` | Compile-safety result bundles and logs are disposable after the command verdict |
| `build/artifacts/ui-bundles/` | XCUITest bundle compile logs (scripts/build_ui_test_bundles.sh) | `artifact` | `routine` | Compile logs are disposable once the command has reported its verdict |
| `build/artifacts/dead-code/` | Report-only dead-code scan results and compile logs (scripts/dead_code_report.sh, scripts/ci/periphery_report.py) | `artifact` | `routine` | Periphery's JSON, its Markdown summary and the compile logs are disposable once read; no finding is a verdict |
| `build/dist/macos/` | macOS signing, notarization, and packaging lane | `distribution` | `dist` | Never remove during routine or aggressive cleanup; explicit distribution cleanup only |
| `build/dist/ios/` | iOS archive and TestFlight export lane | `distribution` | `dist` | Never remove during routine or aggressive cleanup; explicit distribution cleanup only |
<!-- END GENERATED BUILD OUTPUT POLICY TABLE -->

### External Xcode components are not repository cache

Use [local storage limits](#local-storage-limits) to plan work and
[safe cleanup and recovery](#safe-cleanup-and-recovery) to reclaim space.
Repository cleanup owns only the paths declared by `config/build-output-policy.json`.
It leaves Xcode Platform Support and CoreSimulator runtime components alone. Removing all compatible iOS
runtime components can make the `-destination generic/platform=iOS` build destination unavailable on current Xcode toolchains even
while `xcodebuild -showsdks` still lists `iphoneos`. That state is an external toolchain issue, not
reclaimable repository output. Use `scripts/lib/ios_platform_preflight.py check`, then make any
multi-gigabyte component installation explicitly through Xcode Settings.

The public `build/Vocello.app` and `build/vocello` paths are manifest-owned symlinks to the current
canonical macOS products; they are not independent application or CLI copies.

Every Xcode invocation supplies an explicit DerivedData and cloned-package path. Local macOS outputs
are arm64-only. MobileBuildMCP uses its own managed scratch DerivedData (`build/scratch/derived-data/xcodebuildmcp/`) and never becomes a third
persistent cache. Xcode GUI DerivedData outside the repository is report-only; cleanup touches it
only through `--external-xcode --yes` after exact project matching.

`project.yml` remains the source of truth for the CLI and app-host-free iOS logic-test targets.
XcodeGen cannot directly emit their shared schemes (verified unchanged through 2.46.0), so `scripts/regenerate_project.sh`
follows XcodeGen with two narrow renderers: `scripts/generate_cli_scheme.py` and
`scripts/generate_ios_logic_scheme.py`. They substitute generated target identifiers into the
checked-in `VocelloCLI` and `VocelloiOSLogic` templates; project-input validation rejects a missing
or stale result. Supported commands therefore use explicit schemes and managed DerivedData rather
than leaking state through scheme-less `-target` invocations.

Published CPU and witness profiles discard the raw trace unless `--keep-trace` is
explicit. All `profile --no-publish` runs retain the raw trace. Private profile and
memory qualification records stay beside their evidence as `benchmark-local-record.json`.
Memory and Metal profiles keep their traces by default (`keptByDefault`) because
`xctrace` cannot export allocation, VM or Metal GPU shader tables. An exact-PID
Allocations or Metal System Trace document can grow by multiple gigabytes in one
run. Review retained traces before any manual pruning. Use
`scripts/clean_build_caches.sh` for a read-only inventory and `--routine --dry-run` for the bounded
cleanup preview. Inventory reports filesystem free space, automatically eligible bytes, blocked
evidence, and failed-profile bytes that require explicit acknowledgement. `--routine` removes
eligible scratch and applies UI and profile retention rules. It preserves persistent caches,
current UUID-matched dSYMs, distribution outputs and publication-repair evidence.

**Avoid `--aggressive` and its alias `scripts/build.sh clean` for disk pressure.**
They also remove the registered compilation and package caches, their public aliases,
delivery analysis data, QC models, locked evaluator runtimes, cached scores and corpora.
Some legacy corpus extractions have no remaining automated rebuild path. The two
replay slots and private study tree have separate preservation rules.
`--prune-ui-results` and `--dist`
target only their named class; `--quick`, valid only with `--prune-ui-results` and what the UI lanes
run after each run, skips the inventory and the before/after tree walks and reports only the planned
reclaim. **`--clobber --yes` removes the entire build tree, including private studies and archives.**
`--prune-confirmation-caches` removes leftover per-panel confirmation roots of the retired v1 audio
QC, `build/cache/delivery-analysis/confirmation/<name>` (`childRetention.analysisConfirmation`), and
nothing else of that cache: a root goes only while the cleanup holds the host analysis lock
exclusively, no process holds a file open under it and nothing in it changed for
`minimumIdleHours` (24; `--older-than-hours` overrides). Its `--dry-run` only probes the lock.
Nothing creates these roots any more; `--qc-v1` removes the whole `confirmation` cache. Every in-use probe reads the process list `lsof` prints, never its exit status,
which is 1 after any partial error even when it listed a holder.
`--qc-v1` is the one-time removal of the retired v1 audio QC data that `qcV1Cleanup` in the
manifest names: the v1 judge models and runtimes in the analysis cache's `external-models`, its
`audio`, `layers` and `confirmation` caches, the corpora the take generator no longer reads, the v1
evidence runs under `build/artifacts/macos/audio-qc/` and the `audio-qc-*` diagnostics.
`--qc-v1 --dry-run` prints every path with its bytes and reason; removal needs `--yes`. It keeps a
model directory that QC v2 still hard-links, symlinks or venv-homes into (`build/cache/qc`), the
pinned interpreter until QC v2 holds its copy, the clone cell's speaker corpora, any child with an
open file and, among the evidence runs, the `qc-takes-*` and `variation-experiment-*` runs and
anything created on or after 2026-10-01. It refuses while a `qc.py` run holds `build/cache/qc/run.lock` or a v1 analyzer holds
the host analysis lock, and a removal holds both. Its summary counts a hard-linked file once, and
only when all its links go.
`--qc-judging-data` removes the offline judges' data: `build/cache/qc/models`,
`build/cache/qc/runtimes`, `build/cache/audio-qc-corpora` and `build/cache/delivery-analysis`. Cached
results and private studies stay. `--dry-run` prints the plan and removal needs `--yes`. It refuses
while an audio QC lock is held, a file is open there or a target is reached through a symlink.
Offline QC then stops working until the models are fetched again. The speaker corpora also need the
extractor that left the repository in `5e2d6858`. `compare-release` needs four corpus lists and three clips
from there. Copy them back from the private archive `clone-references-dec26-01`, 15 MB.
`--models` separately targets the debug app's model store. UI pruning includes smoke,
benchmark, and model-download lanes: it keeps the latest pass, preserves matching benchmark
publication-repair evidence, and reduces resolved failures or unrepairable unpublished results to
small lifecycle summaries. Legacy/malformed or explicitly pinned results stay blocked. A failed
profile trace is compacted only after a newer same-kind capture resolves it or through the exact,
reviewable command `--compact-profile-failure RUN_ID`. An explicit retention pin always wins.
Compaction keeps the required marker and summary plus at most 8 MiB of allowlisted auxiliary
diagnostics; each retained log is capped at 1 MiB. Copied or misrouted public app/CLI products make
selective or aggressive cache cleanup fail closed instead of deleting the unexpected product.

Persistent caches are independently selectable:

```sh
scripts/clean_build_caches.sh --cache macos --dry-run
scripts/clean_build_caches.sh --cache ios --dry-run
scripts/clean_build_caches.sh --cache packages --dry-run
scripts/clean_build_caches.sh --cache runtime --dry-run
```

### Local storage limits

Use `scripts/dev.sh storage` for a read-only checkout inventory. It counts regular files on this
volume once per inode and skips symbolic links. APFS private bytes exclude shared blocks. A shared
extent can appear under many files, even if all its copies are inside this project. Unknown bytes
count in full against the replay budget. The private target of 50–65 GiB guides review. It never
authorizes removal. Compare free volume space before and after cleanup to measure actual relief.

The manifest reserves 20 GiB locally, with 60 GiB preferred. Governed lanes require the greater
of their own floor and the reserve plus 2 GiB for lanes with floors up to 10 GiB or 4 GiB for
larger lanes. GitHub-hosted runners use the original per-lane floors. These are admission checks.
They cannot reserve blocks against concurrent writes. Tracer stages keep separate 5 GiB CPU/witness
and 15 GiB memory/Metal checks. No runner applies global cleanup on success. See
[replay builds](development-workflow.md#private-replay-builds) for the two bounded workspaces.

| Local work | Free space to plan for |
| --- | ---: |
| Mac build, generic iOS build, runtime tests, deterministic Mac gate | 22 GiB |
| Cold Metal or MLX diagnostic slot | 23 GiB |
| UI, telemetry, language, memory, physical iOS gate and release lanes | 24 GiB |
| Preferred before sustained work | 60 GiB |

The storage report compares free space with the reserve and preferred level.
Check a specific lane without starting it, for example with
`python3 scripts/lib/storage_preflight.py check --root . --lane development-build --json`.
The lane can refuse a build even when free space exceeds the reserve.

### Safe cleanup and recovery

1. Use `scripts/dev.sh storage --json` to record free space and private bytes.
   Inspect `python3 scripts/build_output_policy.py status` for ownership. Confirm
   the affected builds, replays and QC jobs are idle. Never clear a lock or cache
   to get around a busy host.
2. Protect the [resume checkpoint](../development-progress.md#resume-now), the signed
   3.2.1 reference, matching package seeds, model receipts, recordings, failed runs,
   study inputs and outputs, and both archive sets. A rebuildable cache may still
   be needed for offline work. Check links and pins before selecting anything.
3. Preview the smallest relevant operation. For example,
   `scripts/clean_build_caches.sh --cache ios --dry-run` targets the device compiler
   cache. Review every proposed path before an authorized removal. Keep application
   data, unrelated projects, system components and shared developer caches out of scope.
4. Before retiring historical originals, record their manifest, create a lossless archive,
   verify its checksum and extract it in scratch. Compare every path, file digest, link
   target, permission and modification time with the originals. Recheck the originals
   before removal. On a discrepancy, keep both copies and stop. Keep the manifest,
   checksums, instructions and restore helper with the archive. Git cannot recover them.
5. Verify the working evidence against its recorded hashes and rerun the storage report.
   Record what changed, measured free space and how to resume. Rebuilding a cache can
   consume space again. A same-volume archive provides no protection against disk failure.

The maintainer's current parity work requires **no extraction**. For an older study,
read the relevant local archive README. These commands verify both sets from the
checkout root without restoring files.

```sh
(cd build/private/qc/archives/43e079dd && shasum -a 256 --ignore-missing -c SHA256SUMS)
(cd build/private/qc/archives/6d3a7b64 && shasum -a 256 -c SHA256SUMS)
```

The first set holds `build-support`. The second holds `old-static`,
`recent-static` and `symbols`. On December 26, 2026 the maintainer approved
deleting 17.65 GiB: the `bf16-parents` archive of official Qwen3 weights, four
FLEURS audio archives and three rebuilt weight files in `dec16-native-d-01`.
That is why the first command ignores missing files. The private record
`build/private/qc/archives/retired-dec26-01.json` lists every removed path and
SHA-256, with pinned Hugging Face sources for the official weights and FLEURS
files. Rebuilding the three weight files is untested. Downloading anything
again needs approval. On the same day the maintainer approved deleting the offline judges' models,
runtimes and corpora with `--qc-judging-data`. `retired-dec26-02.json` beside the first record lists
31,713 of those files with their SHA-256. It names the runtimes only by their lock files. The 1,744
Clone reference clips that private studies name were copied first to
`build/private/qc/archives/clone-references-dec26-01/`, which has its own checksum index.
After checksum verification,
allow room for the full unpacked group above the reserve. For example,
`bash build/private/qc/archives/6d3a7b64/restore.sh test recent-static`
checks a temporary extraction under the native and QC locks. Use `restore` in
place of `test` only when the original paths are needed and vacant. Never
overwrite a current study. The phoneme metadata backup is an audit record.
Its missing posterior arrays must be recomputed by the pinned evaluator when needed.
