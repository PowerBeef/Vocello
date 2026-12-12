---
status: active
owner: backend-and-platform
reviewed: 2026-12-12
summary: The shared model downloader — chunked-transfer defaults, iOS background session and restoration ledger, retry/cancel, verification, diagnostics, and the isolated live proof lane.
sourceOfTruth:
  - Sources/QwenVoiceCore/HuggingFaceDownloader.swift
  - Sources/QwenVoiceCore/IOSModelDownloadLedger.swift
  - Sources/Resources/qwenvoice_production_model_catalog.json
  - Sources/Resources/qwenvoice_ios_model_catalog.json
  - config/model-artifact-receipts.json
  - config/model-host-availability-policy.json
---
# Model delivery

Vocello uses one shared native downloader, `HuggingFaceDownloader`, for pinned Hugging Face model
artifacts. The 4.0 engine reuses the [verified hybrid downloads](hybrid-model.md) from 3.1 and
3.2.x. Its [derived Mimi weights](mimi-codec-guide.md#source-precision-and-derived-weights)
are local, rebuildable cache files outside the downloaded model.

macOS and the CLI use foreground `URLSession` instances. iPhone uses one bundle-aware
background session for the app lifetime. There is no second downloader, cloud synthesis path, or
ordinary-CI model fetch.

## Integrity and installation

Every file is matched to the model contract or the bundled iOS catalog, downloaded into staging,
checked against its exact byte count and SHA-256, and installed by an atomic directory swap. A
newly assembled file is hashed once. A same-process verified-artifact receipt permits finalization
without reading the complete file again; after a relaunch the staged file is hashed once before a
new receipt is trusted. Installed models retain the existing integrity-manifest format. Catalog-v2
artifacts additionally carry a shared-component installation plan: the installer publishes verified
component blobs before atomically presenting complete ordinary model folders.

macOS and CLI staging remains next to the model store under `.qwenvoice-downloads/`. iPhone has one
layout under the app-support root:

```text
downloads/
  ios_model_delivery_state.json
  staging/
    delegate-files/
    <model-id>/{files,partials,resume-data}/
diagnostics/model-downloads/
models/
  .qwenvoice-components-v1/  # content-addressed shared-component blobs and publication state
```

iPhone model downloads use cellular data only when the user turns on Download over cellular in
Voice Models (RF-35, off by default). The background session allows cellular and every request,
byte ranges included, carries the setting (`allowsCellularAccess`), so with the switch off
multi-gigabyte artifacts stay pinned to Wi-Fi even when Wi-Fi Assist would silently reroute a flaky
connection over LTE, which collapsed observed throughput to sub-MB/s. macOS and the CLI set no
per-request policy. The allowlisted
`diagnostics/model-downloads/` records (per-transfer task metrics including the cellular/expensive/
constrained path flags, phase transitions, and terminal summaries) are dual-written into the
devicectl-pullable caches mirror (`<container>/Library/Caches/Vocello/diagnostics/model-downloads/`) so download
behavior is triageable from the host; the App Group primary cannot be pulled.

### Cross-platform production catalog

`Sources/Resources/qwenvoice_production_model_catalog.json` is the reproducible, bundled catalog
contract used by macOS, CLI, and iPhone delivery. Its versioned shape is declared
by `config/model-catalog-schema-v2.json`; it is generated only from the shared model contract and
checked-in exact file evidence:

```sh
python3 scripts/model_catalog_contract.py rebuild --check
python3 scripts/model_catalog_contract.py validate
```

Every covered artifact has a 40-character immutable Hugging Face revision, an allowlisted HTTPS
resolve URL, safe relative paths, positive exact byte counts, and a lowercase SHA-256 for every
required file. Source digests make independent edits to the shared contract, iPhone catalog, or
generated catalog fail validation.

### Anonymous hosting availability

`config/model-host-availability-policy.json` and `scripts/model_host_availability.py` govern the
reviewer-availability check. The range probe selects the largest file in each pinned iOS model,
requests only byte zero, and requires an anonymous `206` response, an allowlisted Hugging Face
redirect, and a `Content-Range` total exactly matching the catalog. Regional closure additionally
requires a bounded-memory full stream whose byte count and SHA-256 match the catalog. Retained JSON
contains model IDs, content-verification booleans, byte totals, governed region labels, execution
provenance digests and timing. Keep raw URLs and account or device data out of the record.

`validate` is local. The two `probe` examples contact the model host and `full-digest`
streams gigabytes. Run them only for authorized availability checks, using a fresh output
path for each receipt.

```sh
python3 scripts/model_host_availability.py validate
python3 scripts/model_host_availability.py probe \
  --region north-america-east \
  --mode range \
  --output build/artifacts/app-store/model-host-north-america-east-range.json
python3 scripts/model_host_availability.py probe \
  --region north-america-east \
  --mode full-digest \
  --output build/artifacts/app-store/model-host-north-america-east-full-digest.json
```

The [archived `ASR-09` decision](content-rights-review.md#asr-09-model-downloads-are-verified-for-north-america-only)
accepted North American evidence for 3.x with residual regional risk. The December 4 range
and full-digest proof expired December 5, 2026. It predates EU availability and cannot
qualify 4.0. Use the candidate's actual catalog and verify the required scope before
submission. `compose` needs a qualified execution identity and fresh full digests from
every declared region for multi-region closure. The policy sets a 24-hour freshness window.
Never switch hosts or artifacts automatically. If the pinned object is unavailable, follow
the retry and support guidance and keep the failure visible.

Initial artifact requests remain restricted to the catalog's exact host. URLSession redirects are
also policy-checked: only HTTPS destinations without credentials or IP/local hosts are accepted,
and the destination must remain on the configured host or the explicit Hugging Face distribution
suffixes `huggingface.co` and `hf.co`. A rejected redirect is never adopted as background work.
Background sessions follow redirects without asking the delegate, so the same allowlist is also
applied to each transfer's final response URL at completion and to the URL in any resume data
before it is used. No transfer may receive more than its catalog size (or its range length), so a
misbehaving server cannot fill the disk before verification. On the Mac, one process at a time
stages a model: a lock file beside the staging tree refuses a concurrent install from the app or the
CLI (the iPhone's background downloader takes no file lock in its App Group container).

The catalog is `complete`: since RF-59 (2026-11-13) it holds three artifacts, one hybrid model per
mode (the `speed` variant, on both platforms; [hybrid-model.md](hybrid-model.md)), whose receipts the
bundled iPhone catalog supplies; `config/model-artifact-receipts.json` holds Mac-only receipts and is
empty. Every artifact pins a revision plus the exact size and SHA-256 of every required file; no hash or
size is inferred. Each model lists the Speed and Quality folders it replaced as `retiredFolders`: a host
removes every model's through the shared component store once any model verifies (the Mac after its
digest pass, the iPhone at launch and after each install, `vocello models install`; maintainer
decision 2026-11-13), and the legacy cleanup leaves them alone until then. Before it deletes, the
host records the model update plan (`ModelUpdateLedger`, `.qwenvoice-model-update.json`): the modes
whose earlier model was installed, so they read "Update required" and update even after their
folders are gone; a plan it cannot record removes nothing, and a newer build's ledger is left
alone. The apps start that update themselves: the Mac on an unmetered network with room for the
downloads that run at once after its first refresh (a banner otherwise offers it, or offers to remove
the earlier models first when the disk is short or a download already failed for want of space, as
the user's Update does), the iPhone after one consent alert naming the total size (RF-41), resumed
silently at later launches; a mode the user stopped stays stopped, and one whose last attempt failed
(recorded in the ledger as a class) waits for the user's Update or Retry. The iPhone asks for
background time around the ledger's lock, the reclaim and the removal of the earlier models, so iOS
does not suspend it holding a file lock in the App Group container while that time lasts; when iOS
reclaims the time first, the grant ends and the work goes on. Clone prompt caches of retired model
ids are removed on the Mac. Schema v2 also proves that the four files beneath `speech_tokenizer/` have the same content across
all artifacts (the hybrids keep the shipped tokenizer, so installed copies are reused). It gives that component separate content identity (ordered path, size, and
SHA-256) and compatibility identity (content plus component schema, loader ABI, runtime profile,
and encoder capability), along with ordered source artifacts. Schema-v1 catalog documents remain
read-compatible but cannot claim shared-component reuse.

macOS, CLI, and iOS now resolve `ProductionModelCatalog.deliveryPlan(...)` rather than enumerating a
live repository. `validate --require-complete` proves this static contract. It does not replace the
isolated Mac/iPhone lifecycle proofs, which must be refreshed after redirect, restoration,
delivery-routing, or shared-component changes. Under `RF-69` (`cbe52fc2`, 2026-11-23),
`HuggingFaceDownloader`, `SharedModelComponentStore`, and iOS versioned staging (`E-03`/`ER-10`)
were hardened against stale staging collisions and partial-activation hazards; under `RF-73`
(2026-11-25), `4703237c` admitted eligible 8 GB+ M-series / A17 Pro iPads in portrait compatibility
mode, `da5ce80d` routed iOS model download and removal failures through localized path-free catalog
copy, and `b896fce1` attested Meta AudioSeal (`MIT`) auxiliary watermark weights across all three
catalogs. Historical pre-`2026.11.13.1` proofs retained for lineage include the 2026-08-08 isolated
Mac `pro_custom_speed` install at the 2026.08.06.1 marking re-pin ("Shared component store"), the
2026-08-29 iPhone acceptance run `ios-xcui-model-download-20260829-182534-91d70526` ("Diagnostics
and acceptance" below), the 2026-09-23 PA-29 iPhone runs (non-acceptance), and the 2026-07-23
six-artifact Mac / three-artifact iPhone runs described below.

## Artifact provenance

The three shipped artifacts are the hybrids, one per mode, published as
`PowerBeef02/Qwen3-TTS-12Hz-1.7B-{CustomVoice,VoiceDesign,Base}-hybrid-attn` at the revisions the
catalogs pin (`artifactVersion` 2026.11.13.1). Each is every tensor of Vocello's 4-bit 3.0 artifact
of the mode, except the talker's attention projections, which come from its 8-bit 3.0 artifact
([hybrid-model.md](hybrid-model.md)). The six 3.0 artifacts,
`PowerBeef02/Qwen3-TTS-12Hz-1.7B-<variant>-{4bit,8bit}` (Speed was the 4-bit tier, Quality the 8-bit
one), are no longer in the catalog; each is mlx-community's MLX conversion of
`Qwen/Qwen3-TTS-12Hz-1.7B-{CustomVoice,VoiceDesign,Base}` at a pinned revision, with the two changes
below (the 8-bit text embedding and the marking generator). Files, byte counts and SHA-256 digests
live only in the catalogs: the bundled iPhone catalog
`Sources/Resources/qwenvoice_ios_model_catalog.json` holds the three hybrids' receipts, and
`Sources/Resources/qwenvoice_production_model_catalog.json` is generated from it and from
`config/model-artifact-receipts.json`, which holds Mac-only receipts and is empty
(`scripts/model_catalog_contract.py`).

- **Quantization.** Affine, group size 64, over every talker and code-predictor projection, the 15
  code-predictor heads, `codec_head`, `small_to_mtp_projection` and `text_projection`: 4-bit in a
  hybrid, except the talker's attention projections (`q_proj`, `k_proj`, `v_proj`, `o_proj` in its 28
  layers), which are 8-bit. The talker's text
  embedding is 8-bit in both 3.0 tiers and so in the hybrid, Vocello's one change to the weights
  (`scripts/convert_text_embedding_8bit.py`, 2026-07-26): it saved 292 MB on disk and changed
  fixed-seed output. Codec embeddings, norms and biases stay bf16, the Base speaker encoder stays float,
  and compute runs in bf16, so the talker KV cache is bf16.
- **Shared codec.** `speech_tokenizer/model.safetensors` is fp32 and byte-identical to Qwen's release.
- **Marking.** `marking/audioseal_wm16_generator_fp16.safetensors` is Meta's AudioSeal generator (MIT).
- **`generation_config.json`** is upstream's, unchanged.
- **The hybrid (RF-55, published 2026-11-13, shipped by RF-59).** `scripts/build_hybrid_model.py`
  assembles a mixed-precision artifact per mode from the verified 4-bit and 8-bit 3.0 ones, with no
  requantization; its recipe, identity proof, screens and delivery steps are in
  [hybrid-model.md](hybrid-model.md).
- **`artifactVersion` history.** 2026.04.05.2 → 2026.05.25.1 → 2026.07.26.1 (8-bit text embedding) →
  2026.08.01.1 (f16 codec, withdrawn) → 2026.08.06.1 (AudioSeal) → 2026.09.14.1 (fp32 codec restored
  after a burst in the first 50 ms of streamed clone takes; the last two-package generation) →
  2026.11.13.1 (one hybrid per mode).

The sourced verification is section 7 of the
[ER-13 model research](../audits/2026-10-17-qwen3-tts-model-research.md#7-vocellos-shipped-artifacts-verified).

## Shared component store

`SharedModelComponentStore` is the one content-addressed storage implementation. It lives beneath
the existing model root, not in another cache, and provides these fail-closed rules:

- A component is reusable only after every blob passes the catalog's exact size and SHA-256.
- When the store is verified, a later artifact's delivery plan omits only those exact component
  files and records the reused byte count; all other files still download normally.
- New component bytes are published immutably. The installed model exposes regular hard links to
  the verified blobs, never symlinks, so existing regular-file and deep-integrity checks still hold.
- Hashing and full replica validation happen outside the cross-process publication lock. Only the
  stale-safe atomic exchange, tombstone, and liveness publication hold the lock.
- Deleting a model never removes blobs needed by another installed manifest. Pruning derives
  liveness from strict installed manifests rather than mutable reference counts.
- Corrupt/missing blobs, symlink traversal, a concurrently changed model, or failed post-install
  validation aborts or rolls back without replacing the last valid model.

The production install path is integrated for all hosts. Resolving a schema-v2 delivery plan also
reconciles an existing installed artifact one at a time: every catalog file is authenticated before
the model can publish component bytes, and a healthy model is left alone while a damaged linked
presentation is repaired only from verified store blobs. A failed local authentication leaves the
existing directory untouched, grants no reuse, and lets the ordinary downloader repair it from the
network. Live validation completed 2026-07-23: an isolated Mac root installed all six artifacts
(final `models status` complete; one 682,293,092-byte tokenizer blob at a single inode with
nlink=7 across all six models plus the store; newest fully retained window measured
wire = expected − 682,295,738 exactly with zero retries), and the extended physical-iPhone lane
delivered Custom full-wire (2,312,057,897 bytes) then Design and Clone with exact
shared-component reuse (wire 1,629,761,538 and 1,653,779,429; zero duplicates, zero retries,
nominal thermal). Observed disk cost on the Mac was 12 GiB for the 16.2 GB catalog total.

> **Artifact generations since that proof.** 2026.08.01.1 halved the shared speech tokenizer to
> f16. 2026.08.06.1 kept it and added the Article 50 marking generator to every artifact; its Mac proof ran on
> 2026-08-08 (an isolated `pro_custom_speed` install at the new 1,708,583,689-byte plan, the marking
> file byte-exact against its pinned digest, zero retries) and its iPhone acceptance is the
> 2026-08-29 run in "Diagnostics and acceptance". 2026.09.14.1 restored the fp32 speech
> tokenizer after the f16 codec opened streamed clone takes with a burst (roadmap MV-07,
> OPTIMIZATION.md §R) and changed nothing else. The current `artifactVersion` is `2026.11.13.1`,
> shipping the three `attn` hybrid artifacts (`RF-55`/`RF-59`; [hybrid-model.md](hybrid-model.md));
> fresh delivery evidence rides the release battery, since static completeness never substitutes for
> live proof.

The iOS ledger is atomically written, versioned, and contains only privacy-safe identifiers and
relative paths. It records the logical request, model and artifact version, expected and verified
files, retries, monotonic received bytes, and terminal state. A one-time migration cancels the old
per-model sessions, waits for their cancellation callbacks, moves recoverable staging into the v2
layout, and removes the old document only when those sessions are empty. Installed models are not
touched. A ledger this build cannot use (undecodable, invalid, or from a newer schema) is moved
aside to `*.unusable.json` at the next install, launch restore or background event, with a typed
diagnostic, so it cannot block every later install; a read failure is never treated that way. Free
space is checked for the bytes still to fetch, both when an install is requested and again when its
transfer actually starts, so a Retry that resumes kept staging is not refused for the bytes it
already holds.

## iPhone restoration and ownership

At launch, each ledger request gets one restore action
(`IOSModelDownloadLedger.Request.restoreAction`, RF-19 NET-1), checked in this order: a
`cancelRequested` or `deleted` request discards its staging, whatever its artifact and even when its
target is installed (a tombstone wins); a request for an artifact the build no longer delivers is
recorded failed and its staging is discarded, since it can never resume; installed files mark it
installed; interrupted live work (queued through installing) is queued again; a `failed` request
stays failed and keeps its staged files and verified work for an explicit Retry, so a persistent
failure is never re-downloaded at every launch. The coordinator
then asks the single background session for all tasks. Valid tasks whose encoded
model/artifact/file identity exactly matches the ledger and current catalog are adopted.
Unknown, stale, or duplicate tasks are cancelled, and only missing files receive new tasks.
Delegate temporary files are synchronously moved into durable app-group staging before the callback
returns. UIKit's background-session completion handler is released only after all delegate events
and durable install/failure postprocessing finish. Completion routing is exact-identifier scoped:
the canonical and debug-isolated coordinators retain and acknowledge only their own session's
handler. A foreign handler is neither stored nor completed, while an owned session with no durable
work is completed after reconciliation.

iPhone runs one model request at a time. macOS keeps its existing foreground concurrency. The
iPhone start slot is claimed before the start awaits the catalog and the delivery plan, and an
Install is claimed while it prepares (`IOSModelDownloadAdmission`, RF-19 E-01), so two quick taps
queue the second model, or ignore a second tap on the same one, instead of running two transfers
on the one background downloader.
**macOS/CLI run per-file range chunking by default since 2026-08-08** (evidence under the
tuning policy below). **iPhone runs chunked transfers by default since 2026-08-11.** The
background mechanism: task identities are schema v2 with optional range qualification, so
one file's N chunk tasks each survive relaunch adoption instead of being reaped as
`relativePath` duplicates; reconciliation, completion parking, and adoption are keyed per
range slot; chunk tasks on a background session fan out to the daemon up front (submitted
tasks keep transferring across process death, and the OS scheduler owns concurrency —
per-host caps are inert there) with 128 MiB ranges; and chunk task descriptions carry
their identity so post-relaunch transfer metrics still attribute payload bytes to their
file. The registered `QVOICE_DOWNLOAD_ENGINE_PROFILE` knob keeps `legacy` as the
regression-comparison arm on iPhone (available only in an internal diagnostics build with
`QWENVOICE_DEBUG`).

The iPhone default flip is an explicit maintainer call (2026-08-11) and a recorded
deviation from the pre-registered model-download-lane A/B protocol: the mechanism is
identical to the macOS/CLI code path whose interleaved controlled comparison measured the
87.1% median improvement against this CDN's per-connection shaping, the 12-finding
adversarial review of the background-specific surfaces was resolved with deterministic
regression tests, and the deciding live observation was same-day canonical on-device
delivery — the legacy stream crawling at the shaped 2–6 MB/s versus chunked multi-gigabyte
installs completing in minutes on the same phone, network, and catalog. A lane-based
device A/B (`scripts/ui_test.sh ios model-download --engine-profile legacy|chunked`)
remains available for regression comparisons but is no longer a gate for this default.

The chunked-transfer mechanism landed 2026-08-08 (download-throughput investigation:
Hugging Face's CDN shapes throughput per connection — measured from the canonical Mac,
~20 MB/s for the first ~15 s of a connection, then 2-6 MB/s sustained with high variance —
so the multi-gigabyte long pole crawls on any single stream). Files at or above the
96 MiB threshold split into 64 MiB ranges drained by a bounded worker pool, with a
quarter-size tail window so the last ranges never leave one throttled connection running
alone; a failed chunk retries its own 16-64 MiB range, sibling chunk tasks are actively
cancelled on file failure (no duplicate wire bytes), files dispatch largest-first, chunk
transfer metrics attribute their bytes to their file so `wireBytes` accounting stays
exact, and an optional per-worker-session mode defeats HTTP/2/3 connection coalescing
(measured equivalent to the shared session on this CDN; kept as a diagnostic lever). The
CLI A/B knob is `QVOICE_DOWNLOAD_ENGINE_PROFILE` (`legacy` | `chunked` |
`chunked-multisession`, registered, and available only in an internal diagnostics build with
`QWENVOICE_DEBUG`). The iOS app also accepts `chunked-bounded` (PA-29): on the background
session it keeps at most four ranges per file in flight instead of submitting every range to the
daemon up front. The 2026-09-23 on-device comparison (one acceptance run per arm, back to back on
the maintainer's iPhone over Wi-Fi, no retries or duplicate bytes in any arm; the uninterrupted
Design and Clone deliveries, 1.37 GB each on the wire) measured the up-front `chunked` default at
39 s and 45 s (35.0 and 30.6 MB/s), `legacy` single streams at 76 s and 42 s (18.0 and 33.0 MB/s)
and `chunked-bounded` at 100 s and 63 s (13.7 and 22.0 MB/s). Decision: keep the up-front fan-out;
`chunked-bounded` stays a diagnostic arm only.
Since 2026-08-11 a chunked partial is crash-resumable: each landed range is recorded in a
completed-range sidecar beside the partial (written atomically, after the bytes are in the
partial), so a process death re-fetches only missing ranges; a missing or invalid sidecar
fails closed to a clean restart of that file, and single-stream attempts invalidate any
sidecar so the two resume schemes can never disagree about the bytes on disk.

Since 2026-09-23 every range is length-validated and retried on its own. A 206 whose body length
differs from the range (or whose `Content-Range` is truncated to a prefix of it) is a transient
`shortRange`: it is never written into the partial or recorded in the sidecar, and only that range
is re-requested under the same range-qualified identity. A network or transport error and HTTP
408, 429, or 5xx (honoring `Retry-After`) are transient too. A range gets `maxRangeRetries`
(default 3) backoff retries; only then does the failure escalate to the file-level retry, after
in-flight sibling ranges finish (no new ranges are dispatched), and that escalation keeps the
partial and the completed-range sidecar, so the next attempt fetches only the gaps. The restored
ranges count as progress but not as reused bytes: `reusedVerifiedBytes` covers only ranges
already in the sidecar when a run's first attempt starts (normally a prior process's; after an
explicit Retry in the same process also that process's earlier run, which the diagnostics may
then over-count as duplicate bytes, failing the acceptance allowance closed). A last-resort single
stream re-fetches the whole file, so its earlier ranges become duplicate bytes and fail the
acceptance allowance by design. A genuine range refusal
(HTTP 200, or a `Content-Range` naming another range) or a chunk-assembly fault still clears the
partial and falls back to a single stream, and those failures cancel their siblings immediately.
A `shortRange` escalation before the last file-level attempt is the one last resort that does
the same: a server may legally answer every range with a shorter prefix (RFC 9110), so the last
attempt streams the whole file once instead of failing. The trigger was a 2026-09-23 iPhone
update in which one short 128 MiB range made the file-level retry discard 1.2 GB of completed
ranges (4.07 GB on the wire for a 2.05 GB file).

## States, cancellation, and retry

Visible states are: queued, waiting for connectivity, downloading, retrying, verifying, installing,
cancelling, installed, failed, deleting, and deleted; a row can also read incomplete (Repair) or
update available (Update). The iPhone's state table, its controls and the install flow are owned by
[`ios-app-guide.md`](ios-app-guide.md#3-model-download-management--state-generation-precondition):
there Install and Update ask for confirmation before a download starts (RF-41), and Repair and
Retry continue without asking. Speed and ETA are shown only during active
transfer. A separate no-progress message appears after 20 seconds in which no running task's
byte count grows (a range retry refilling its slot counts as growth);
waiting-for-connectivity comes from the URLSession delegate. On iPhone, the determinate bar means
exactly `durable logical catalog bytes / catalog bytes` during transfer. Stable whole-file and
byte-range identities, rather than URLSession task IDs, own those bytes, so a replacement task
cannot count a retried range twice. Reused and restored bytes remain monotonic, while duplicate or
transient callbacks do not inflate the fraction. Once transfer reaches the catalog total, the bar
is replaced by indeterminate `Download complete — finishing setup`, `Checking downloaded files`,
or `Making the model available offline` activity. Ready is the only terminal success. This
presentation contract alone did not close MD-3: authenticated publication still had to reach
Ready. The physical-device closure evidence below proves that boundary; the same rule remains a
standing regression invariant.

Manual Install and Delete wait for the launch inventory and ledger restoration. iOS stamps
progress, verification receipts and background submission callbacks with the request, model,
artifact version and attempt generation before delivery to the main actor. A Retry retains
the logical request ID and gets a new generation. Late callbacks from earlier attempts cannot
change its row, ledger or background submission hold. Only live or adopted task IDs can change
the downloader's connectivity phase.

Explicit **Cancel** is a discard operation. The coordinator first persists `cancelRequested`, stops
new task registration, awaits all resume-data cancellation callbacks and terminal tasks, persists
the final deleted tombstone, and only then removes staging or reports deletion. If either critical
ledger write fails, cancellation fails closed: tasks or staging are preserved as applicable, the UI
shows a privacy-safe storage error, and relaunch cannot silently reinterpret the request as queued.
Only that explicit Cancel records `cancelRequested` (RF-19, E-02). A file that fails for good stops
its sibling transfers, and the downloader reports `cancelling` while it does; that is not a
cancellation and changes neither the row nor the ledger. The run reports the failure that started
the teardown, never a sibling's `cancelled`; the iPhone request records `failed`, its row shows
Failed with Retry, and the next queued model starts. A run that ends `cancelled` without a Cancel
is reported the same way. **Retry** preserves already verified files and reconstructs progress from the ledger, staged
partials, and adopted task byte counts. An explicit install after a terminal `deleted`,
`cancelRequested`, or target-missing `installed` ledger starts a new logical request at zero bytes;
terminal counters remain available for diagnosis but can never seed the next progress bar.

On iPhone the coordinator issues a small per-model resume permit before first admission.
Legacy v2 rows gain one before a restored transfer starts. Failure revokes that permit before
writing the terminal JSON. If the JSON write fails, an absent or mismatched permit makes
the previous live row read as failed, preserving verified work for explicit Retry. A new permit
also protects against a crash during Retry. A verified installation already on disk still wins.
If both permit revocation and ledger replacement fail, the prior live state may survive. The
diagnostic classification distinguishes this double failure. A localized storage warning remains
visible on the Voice Models screen after a successful installation or deletion until dismissed.
A failed transfer shows the storage warning on its Retry row.

Transient connection failures and HTTP 408, 429, and 5xx responses retry up to three times. Since
RF-19 (NET-3) that includes a failed TLS handshake (`-1200`, what a connection reset or a Wi-Fi
handoff reports), a bad, empty or unparseable server response (`-1011`, `-1014`, `-1017`) and a
background session that lost its process (`-996`, `-997`). A `Retry-After` value is honored up to
five minutes. One integrity mismatch receives one clean retry. Cancellation, disk exhaustion, local
filesystem errors, TLS certificate and trust failures, configuration errors, and permanent 4xx
responses do not retry. Chunked files first retry the failing range alone (see
above). Every backoff wakes within a quarter second of a cancel, so a cancelled delivery never
waits out a `Retry-After` and never retries.

## Diagnostics and acceptance

Local diagnostic summaries retain at most 200 records and 5 MB (sized so one three-artifact
shared-component lifecycle keeps every per-range and per-file record). Their allowlisted fields cover
timing, protocol, redirect/reuse and constrained/expensive-network flags, transferred bytes, and a
sanitized failure class. A successful attempt also records expected and wire bytes, duplicate bytes,
retry count, range-retry count, protocol set, thermal state, phase timings, and final-integrity
status. A `retrying` phase record carries the typed retry reason (`range-response`, `short-range`,
`chunk-assembly`, `integrity`, `network`, `http-429`, `http-5xx`, `http-other`), and each
scheduled per-range retry writes a `range-retry` record with its attempt, reason, backoff, the
range's first byte offset and length, and the sanitized relative path (at most 24 per run; the
success summary counts all of them). Like `wireBytes`, the count and the cap span every attempt
since the process's previous success; a failure does not reset them. The acceptance validator
(`duplicate_byte_allowance` in `scripts/check_ios_model_management.py`) allows one 128 MiB range
of duplicate wire bytes per file-level retry plus the recorded `rangeLength` of each range-level
retry, and fails an artifact with more than four range retries or with retries whose records
were not persisted. Task completion
waits for URLSession's terminal callback so the success summary cannot overtake final task metrics.
Foreground delegate callbacks are serialized, durable staging is sequenced before terminal
completion, and high-frequency byte callbacks are reduced to bounded cumulative progress updates
plus the exact terminal byte count. This prevents a completed transfer from being stranded behind
its own progress backlog without sacrificing final byte accuracy.
For catalog-v2 success, the summary separates bytes received on the wire from bytes reused after
local verification. The validator requires the exact conservation equation
`wire + reused verified = expected catalog + duplicate`; it also requires shared-component reuse
for the applicable multi-model acceptance sequence. A stale file-size observation after atomic
publication cannot authorize this evidence: accounting reads the authoritative installed file
metadata. Diagnostic summaries never contain a raw URL, absolute path, device identity, or user
data.

The explicit physical-device diagnostic adds a schema-v1 correlated event journal when the
registered `QVOICE_IOS_MODEL_MANAGEMENT_RUN_ID` debug knob is active. Events join one run across
process instances with monotonic process sequence numbers, logical request and operation
generations, artifact identity, task lifecycle, ledger writes, staging inventories, publication,
model-manager refresh, deletion, and a five-second active-work heartbeat. The one fixed isolated
support root and background-session identifier are reused across runs; a failed run retains that
bounded root for the next `diagnose` or `recover` scenario, while a pass cleans through visible UI
controls.

```sh
scripts/ui_test.sh ios model-download --scenario diagnose
scripts/ui_test.sh ios model-download --scenario queue
scripts/ui_test.sh ios model-download --scenario acceptance
scripts/ui_test.sh ios model-download --scenario soak --iterations 3
scripts/ui_test.sh ios model-download --scenario recover
```

XCUITest captures the full row and exact progress element at first movement and the first samples
at or above 25%, 50%, and 75%. The late-transfer checkpoint uses the first exact incomplete sample
in the 90%–under-100% band: catalog-byte callbacks can truthfully jump from 94% directly to complete,
so the harness neither invents a 95% value nor leaves a determinate full bar visible. One observed
sample can satisfy multiple crossed milestones; its bytes, fraction, frame, accessibility value,
action state, and app screenshot are captured once and reused immutably so finalization cannot race
later evidence queries. Finalization, Ready, and removal are captured separately when observable.
The host checker correlates those observations with raw bytes and journal events, measures
leading-edge fill, fraction error (five percentage-point maximum), 3:1 fill/track contrast,
monotonic growth, stable geometry, and writes `model-management-diagnosis.json`,
`model-management-timeline.md`,
`model-management-summary.json`, `progress-visual-summary.json`, and a contact sheet beside the
`.xcresult`. Forensic collection runs even after XCTest fails. Acceptance requires no inconsistent
layer; `diagnose` may complete as a diagnostic collection while truthfully classifying a failure.
The rendered rail explicitly disables inherited SwiftUI animation so screenshots and the
accessibility fraction represent one presentation state. The host declares a rounded-value freeze
only when exact catalog-byte progress advances by at least one percentage point while the rounded
accessibility value remains fixed; byte-level movement below display resolution is not a UI stall.
The existing five-point rendering tolerance and 3:1 contrast requirement are unchanged.
Such a run is recorded as `diagnosedFailure`, not as a passing acceptance result. MD-3 first closed
on 2026-08-26, then reopened when the control audit caught inherited SwiftUI animation in a captured
progress frame. The rail now disables inherited animation, and the exact-byte validator no longer
mistakes sub-display-resolution movement for a rounded percentage freeze. Corrected-source
diagnoses `ios-xcui-model-download-20260829-181500-8b1428c9` and
`ios-xcui-model-download-20260829-182031-207e8a83` passed consecutively. Acceptance
`ios-xcui-model-download-20260829-182534-91d70526` then installed, relaunched/adopted, reused shared
components, and visibly removed all three real models with 1,288 correlated events, 21 UI
observations, 15 visual samples, no finding, maximum fill error of 1.06 percentage points, minimum
contrast of 8.80:1, and unchanged canonical state. The complete raw evidence remains an untracked
build artifact as required by repository policy.

For the December 9 stable tags the [release checkpoint](../development-progress.md) records
an isolated Mac install and physical-iPhone lifecycle acceptance
(`ios-xcui-model-download-20261209-062741-c1663ebf`). Neither receipt covers later commits.
For 4.0, follow [managed capture](quality-promotion.md#capture-after-the-candidate-is-frozen)
on the exact release source. A bare diagnostic run does not produce that managed receipt.

Deterministic tests run without model downloads. For an explicitly authorized diagnostic,
use a clean isolated directory for Mac or a paired physical iPhone for the UI journey.
Follow the [testing runbook](testing-runbook.md) and verify lead-only execution first.

```sh
# isolated macOS/CLI data root
./scripts/build.sh cli models install pro_custom_speed \
  --data-dir "$PWD/build/scratch/transient/model-download-acceptance" --verbose

# paired physical iPhone; safe leaf under managed Application Support,
# never the canonical App Group model tree
scripts/ui_test.sh ios model-download
```

The iPhone proof first snapshots the quiescent canonical model surface, then normalizes only the
fixed `model-download-acceptance` root through the redesigned screen's visible Cancel, Retry, and
Remove controls. This makes a failed prior run recoverable without creating an unbounded family of
background-session identifiers or touching the user's canonical models. Every new download passes the
download confirmation (RF-41, `confirmModelDownload()`), and the lane requires that no transfer
begins before Download is tapped. From the resulting fresh state it starts Custom from Studio's
install button, requires measurable progress, confirms Cancel
Download, and proves the row returns to `Not Installed` with Install as its sole action. It then
taps Install on the row, cancels the confirmation to prove that Cancel starts nothing and leaves
Install in place, and starts the transfer again through the confirmation. It then
backgrounds and terminates the app during transfer, relaunches it, requires non-regressing adopted
progress, and waits for exact verified installation of Custom. With Custom retained in the
isolated root it delivers Design and Clone, whose plans must reuse the
verified shared speech-tokenizer component — the pulled diagnostics validator requires each of the
three newest successes to account for its full catalog bytes either entirely on the wire or with
exactly the shared-component bytes reused, and at least two artifacts to show reuse. The same
validator is the autonomous transfer-health verdict: every payload transfer must report
`cellular=false` (proving the request-level Wi-Fi pin with Download over cellular off, as every lane
runs), and each artifact's payload throughput
(wire bytes over its network window) must clear the crawl floor —
`QVOICE_IOS_DOWNLOAD_MIN_MBPS`, default 2 MB/s, deliberately far below healthy Wi-Fi so only a
genuine collapse fails — with per-artifact and per-transfer rates written into
`validated-summary.json`. The lane's only precondition is a visibly quiescent canonical Settings
surface: each production model installed or plainly downloadable with no active transfer, and the
identical snapshot must be visible again after the isolated cleanup, so the proof also runs on a
freshly restored device. All three
isolated models are then deleted through the visible Remove actions and named confirmations. At
each stable state XCUITest checks the row's textual status and rejects every action that is invalid
for that state. A progress watchdog also fails closed after five minutes without visible movement;
the overall one-hour bound remains available for a genuinely slow but advancing multi-gigabyte
transfer. On watchdog failure the test records the current row/action/progress state and returns
immediately, leaving the one bounded isolated root intact for `recover` or the next `diagnose` run;
forensic collection still runs unconditionally. It is not
part of smoke, benchmark, CI, release, or packaging.
Crash-delta snapshots retain hashes rather than duplicating the device's historical diagnostics;
the lane pulls only its bounded model-download summaries into the local untracked result artifact.

The 2026-08-21 physical-iPhone run
`ios-xcui-model-download-20260821-154031-2a32aa4c` live-reproduced a post-relaunch Custom
finalization stall before this watchdog was added. The redesigned UI correctly exposed Install,
Downloading/Cancel, cancellation confirmation, return to Not Installed, restart, and adopted
progress. Two read-only app-container snapshots more than ten minutes apart then remained
unchanged: the schema-v2 ledger reported `downloading`, retry count 1, all 14 expected files
verified, and received bytes equal to total bytes, while the 1.33 GB model payload was absent from
staging and no diagnostic followed the retry's `downloading` phase. The run was stopped rather than
waiting out an evidence-free one-hour poll. It is a failure record, not delivery acceptance.

Follow-up run `ios-xcui-model-download-20260821-161217-41fab182` validated the revised procedure
end to end. The signed physical-device test compiled against the redesigned Voice Models screen,
normalized the prior isolated request through Cancel Download, repeated the fresh install,
cancel-confirm-restart, and process-relaunch journey, then failed after exactly 300 seconds without
visible progress at `1.0` rather than waiting for the one-hour outer bound. Before recording that
failure, it used the visible Cancel action and confirmation again, proved Custom returned to Install,
left the isolated root, and verified Built-in Voice, Voice Design, and Voice Cloning were still Ready
in the canonical root with no visible progress operation. This proves the fail-closed watchdog and
cleanup behavior; at the time it neither cleared the adopted-transfer finalization defect nor
provided the then-required three-model install/reuse/delete PASS.

The first schema-v1 correlated run,
`ios-xcui-model-download-20260821-184903-1b372030`, then isolated a distinct progress-accounting
root before it reached the restart/adoption step. Visible preparation deleted the retained Custom
model, and event 1 recorded a new queued request with `0 / 1,708,583,689` bytes; the immediately
following queued snapshot reported the deleted tombstone's old complete byte count. The row
therefore switched directly to indeterminate finishing activity and never exposed the determinate
bar the test was awaiting. The underlying transfer was healthy: 786 retained events show range
chunks landing, all 14 files verifying, atomic publication at event 758, an installed ledger with
no staging or live tasks, and the installed coordinator/view-model snapshots. This was not an
adopted-finalization failure. It exposed two actionable defects now covered deterministically: an
explicit install of the same artifact reused terminal ledger counters, and the XCUITest failure
path emitted no structured UI observation. Terminal installs now replace the ledger request while
retryable interrupted work still resumes; the no-advance wait is 300 seconds, captures the row,
and returns without mutating the failed state. Host replay classifies the original first divergence
as `queued-ledger-progress-mismatch` and records the missing observation separately instead of
inventing an installed-but-not-Ready result. The 2026-08-29 acceptance run above supplied the
device run these 2026-08-21 records still called for; they remain failure history only.

The 2026-07-14 isolated Custom Speed acceptance passed on the Mac mini M2 8 GB and physical iPhone
17 Pro. Both transfers moved the exact 2,312,057,897 expected bytes without retry or duplicate
payload. Any control-plane traffic in earlier delivery routes was recorded separately and was never
classified as duplicate model payload. The iPhone XCUITest completed its
background/relaunch/install/visible-delete lifecycle in
81.6 seconds and reported HTTP/2 plus HTTP/1.1 with fair thermal state. This is lifecycle evidence,
not a performance baseline, and did not change concurrency or range-chunking defaults.

The lane also enters canonical Settings before and after the isolated lifecycle and requires the
same quiescent canonical snapshot both times (each production model installed or plainly
downloadable, no visible canonical transfer in flight). The
debug isolation override accepts only an absolute
diagnostic path or one safe relative leaf; traversal and nested relative paths fail closed. Only
the managed relative leaf selects a separate app-lifetime background session, and its identifier
contains a one-way digest rather than the leaf itself. Production and absolute diagnostic roots
retain the historical bundle-scoped session identifier, so private paths cannot create arbitrary
URLSession namespaces.

Post-policy physical-iPhone run `ios-xcui-model-download-20260716-163359-61377762` repeated the
complete lifecycle. Expected and wire bytes both equaled 2,312,057,897, with zero retries or
duplicate bytes, one accepted redirect per artifact inside the declared provider boundary, HTTP/3
plus HTTP/1.1, nominal thermal state, final integrity, visible isolated cleanup, and canonical model
state preserved. Post-catalog macOS/CLI proof `model-download-acceptance-9a8da87` then transferred
the same exact 2,312,057,897 expected and wire bytes with zero control or duplicate bytes, zero
retries, HTTP/3 plus HTTP/1.1, and nominal thermal state. It measured 35.638 seconds of network
time, 0.003 seconds of verification, and 0.001 seconds of installation, reported final integrity,
and removed the isolated payload after preserving only bounded local diagnostics. These single
transfers are lifecycle evidence rather than concurrency tuning experiments.

## Tuning policy

One live transfer is a lifecycle proof, not a concurrency experiment. Connection counts or chunking
defaults may change only after a controlled comparison improves total transfer time by at least 15%
without more retries, duplicate bytes, thermal regression, or restoration failure.

> **Controlled comparison (2026-08-08, canonical Mac mini M2, isolated roots):** interleaved
> ABBABA·ABBABA, n=6 per arm, full fresh `pro_custom_speed` installs (1,708,583,689 bytes,
> artifactVersion 2026.08.06.1). Arm A (`legacy`: single-stream, 4 connections/host): median
> network window **232.6 s** (185.1-284.7 s; ~7.3 MB/s — the CDN was shaping, so the regime
> guard passes). Arm B (`chunked`: 64 MiB ranges + quarter-size tail, 4 workers,
> 6 connections/host, shared session): median **30.0 s** (28.2-30.5 s; ~57 MB/s).
> **Median improvement 87.1%**, every run zero retries, zero duplicate bytes, nominal
> thermal, final integrity clean; the chunked arm also collapsed run-to-run variance from
> ~100 s to ~2 s. A per-worker-session pilot measured within noise of the shared session
> (30.8 s vs 28.6 s), so the shared session remains the default topology. This is the
> evidence behind the macOS/CLI default flip; the iPhone default followed on 2026-08-11 on the
> same mechanism (see "iPhone restoration and ownership" above).

Background Assets was evaluated and not adopted in this change. See
[`../decisions/model-delivery-background-assets.md`](../decisions/model-delivery-background-assets.md).

The [promotion contract](quality-promotion.md) selects required model lifecycle evidence from
the changed paths. Ordinary commit checks and release packaging do not run live downloads.
