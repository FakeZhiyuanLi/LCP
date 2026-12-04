# Desktop contracts

## Ownership and boundaries

LCPContextCore owns academic domain, repository, SwiftData persistence, immutable
payload storage and portable backup. LCPContextServices owns import/extraction,
scoped retrieval, bundles, reviewed proposals, and snapshot import, in distinct
files. LCPAgentBridge exposes the same services as local stdio MCP with explicit
grants. LCPDesktop supplies SwiftUI; LCPClient supplies only local capture facade.
Stable bundle ID org.lcp.Desktop. Default root Application Support/LCP Desktop.
The agent bridge uses local stdio. University Services makes student-initiated
HTTPS reads to UCI Canvas, the UCI Registrar and the selected Google service.
New classes save a local Drive folder request. The desktop resolves it under
the configured lecture root or under School Lectures in My Drive. Drive read
access can link an existing folder. Creating a missing folder requires the
additional `drive.file` grant. The class retains the Drive folder ID independently
of its capture destination.
Google authorization opens the system browser and uses a short-lived loopback
callback with PKCE. Desktop service credentials live in the Mac Keychain.
The recorder and lecture worker retain their separate transport contracts.

## Identity and recovery decisions

UUIDs identify academic terms/classes/materials; term-specific enrollments never
use course names as keys. Store immutable revisions and their exact payload SHA256.
An opaque server job ID is separate from filename/size/audio digest and transcript
payload digest. Never recompute Python job IDs in Swift. Retain all cited revisions;
backup validates the complete manifest and payloads before replacing state.
Date-only values and timezone-bearing instants are distinct types.
Codex CLI can connect via stdio MCP.
The desktop can copy a credential-free `mcpServers` JSON snippet for each scoped
grant. The bridge records bounded MCP `clientInfo` only after a successful scoped
read or resource request, then refreshes that metadata on a later connection.
Grok Bot offers manual file attachment. Source-grounded consumption and the
OpenAI Dots and Claude Duet routes still require verification.

BYOK agent provider profiles and API keys live in per-library Mac Keychain
entries, outside `ContextState`, portable backups, context snapshots, and MCP
configuration exports. The OpenAI-compatible Responses check sends a bounded
test prompt without class context. A future subscription transport can reuse the
provider abstraction without moving personal keys into academic state.
The Study Planner ranks synced Canvas assignments and quizzes alongside tracked
coursework, including items the student has yet to add to Coursework. It pairs
quiz and assignment listings using Canvas’s parent ID, or an unambiguous title
and deadline within the same course for older imports. Local progress and
Canvas submission state retain their provenance. Older snapshots can have
unknown submission status.

After the student chooses a provider and generates a plan, LCP sends at most
32 KiB of class evidence, including deadlines, instructions and verified study
passages. The provider returns actions and completion criteria keyed to those
sources. LCP supplies the titles, deadlines and citation links. If an answer
has no usable steps, LCP builds a local plan from the same evidence. Saving
creates an attributed history entry with the exact input citations. While LCP
is open, the university planner and each class planner keep their own prompt,
selection, running request and result across tab changes.

## Agent presentation

`AgentDisplayTool` defines the name, schema and validator for each display tool.
The stdio MCP bridge and OpenAI-compatible Responses client share that registry.
A display call formats its supplied values locally. Writing external agent output
to a class uses the existing scoped proposal and acceptance flow.

`AgentVisual` serializes a validated figure inside a fenced `lcp-visual` Markdown
block with integer `version` 1, a `tool` name, a `title`, and up to 16 `items`.
Bar charts require a shared `unit` and a finite, non-negative `value` per label.
Timelines retain the supplied order and require a `label` and `detail` per step.
Chats, activity revisions, and backups keep that Markdown alongside the prose.
The native renderer validates stored figures on read. It presents unknown block
versions as selectable code. Web links and validated LCP citation links open
on a student's click.

To add a display feature, extend the registry with its schema and validator,
extend the native visual view, and test the same inputs through both the bridge
and the Responses client. Preserve decoding of existing versioned figures.
The provider can issue up to four calls in its tool-enabled response.
Filing calls receive a local result in a second Responses request so the
agent can complete the answer. That final request uses the selected provider,
has tools disabled, and contributes to the displayed token usage.


## Chat attachments and filing

Chat messages can retain optional attachment records. Originals and extracted
text are content-addressed backup payloads. A draft keeps its selected bytes
in memory. The provider receives current uploads and a bounded set of files
from recent messages in the same conversation. The user message has no
per-message character ceiling. Request and library byte budgets still apply.

The Responses client and the stdio bridge share the schema and validator for
**propose_save_attachment**. A filing suggestion identifies an upload and
a class by UUID. Desktop users can accept it, pick a destination themselves,
or allow automatic filing of the current uploads when sending. LCP commits
automatic filing with the completed turn and reuses identical current material.

A local agent grant can separately enable attachment access for a full class
scope. **list_chat_attachments** and **read_chat_attachment** expose the
granted class chat’s uploads and extracted passages. External filing suggestions
appear for review in that chat. University conversations stay private to the
desktop. Revocation also applies to file tools.

## Remote agent access

Settings → Agents shares chosen classes with a remote agent through LCP Sync.
It is separate from backups: the server can read a shared class. Before the first
share, LCP names who can read it: the server operator, other services on the same
server, and the agent's provider, whose servers receive tool results. The student
accepts this once per library, and LCP records the acceptance in `sync.sqlite`.

A grant names one agent and its classes, and an optional start date. Creating a
grant, rotating its token and taking over publishing need the Sync password.
LCP shows the `lcpa_` token once, with the MCP URL (server URL plus
`/api/agent/v1/mcp`) and the `Authorization: Bearer` header. LCP never stores the
token. Tokens expire after 180 days, and the list warns 14 days before. A password
change or reset makes every grant need a new token; this library stays the
publisher of its grants (LCP rebinds them with the new auth key). A new sign-in
changes this Mac's device ID, and LCP then asks to take over publishing, naming
this Mac rather than another device. Revoking ends access at once,
and the server deletes the grant's share; the agent's provider may keep what the
agent already read.

A share is the server's agent DTO, built field by field rather than from the backup
projection. For each granted class, LCP sends the course code, title, term,
section and instructor. For each lecture, it sends the filename, capture time,
time zone, duration and the exact bytes of the current transcript. Retired
lectures are not shared at all, since retiring is how a lecture is removed.
With a start date, LCP leaves out earlier lectures and lectures without a capture
time. LCP never shares other classes, earlier revisions, audio, materials, chats,
session details or location.

LCP publishes after each backup run and on demand, under the same restore,
capture and transfer gate as backups. It publishes only to grants this library
created and recorded in its ledger. It uploads payloads first, then one generation
with the last sequence number this library published. A share is unchanged when
it has the same content digest, and then LCP sends nothing. A publish whose reply
was lost is recognised as this library's own and continued. If another device is
the publisher, or the share moved on elsewhere (a stale sequence number), LCP
stops and shows an alert. Taking over with the password makes this Mac the
publisher. The next publish then replaces the share.

## Capture

Local class capture uses the academic enrollment UUID and stores audio in the
library’s Recordings directory. Capture into the synced inbox requires an exact
catalog-backed destination and 24-hour freshness, validated at start. A process-safe lock is held through finalization.
In LCP Desktop, finalization includes the user's save-or-discard decision: stopping
closes the audio, but LCP writes no ready marker and keeps the lock until the user
saves (the marker is written at the chosen destination; saving to another class moves
the audio there after validating that destination as a start would) or discards (the
audio moves to the macOS Trash and no marker is written). There is no automatic save
or discard. If the process exits first, the operating system releases the lock and the
recording stays unpublished; a pending record written beside the lock, only after the
audio is closed and hashed, lets LCP offer it again at the next launch. LCP never
claims an audio file without that record. The standalone menu bar recorder works the
same way (since build 111): stopping opens its own confirmation window (Save, Save to
Another Destination…, Discard Recording…, Decide Later), it offers its pending recordings
again at launch, and it asks before quitting while one waits.

Pending records name the app that created them (`owner`: `org.lcp.Desktop` or
`dev.lcp.Recorder`), and each app offers and resumes only its own. LCP Desktop's records
stay version 1, and a record without an owner (written by Desktop builds 102–110) is
Desktop's. The recorder writes version 2, which Desktop builds before 111 never read, so
no version of either app claims the other's recording. The lease and the ready marker
are unchanged.

New recordings, from LCP Desktop and the standalone recorder, are AAC-LC in M4A at
48 kHz, mono, 96 kbps, high encoder quality (about 43 MB per hour). Recordings made
before build 108 are 16 kHz, mono, 32 kbps (about 14 MB per hour). Finalization
accepts AAC mono at either rate, so recovered pending recordings and older audio stay
valid; any other format is preserved without a ready marker. While recording, a
sustained very low level (a mean below −40 dBFS over two minutes, from the level meter)
shows a hint and never stops the recording; the pending record keeps the mean level
so the save sheet can warn about a very quiet recording.

Before a transcription upload, LCP sends a temporary copy instead of the original when
the recording has more than 10 minutes of trailing silence (0 to two minutes after the
sound ends) or when its sound averages below −32 dBFS (a volume-normalized copy: an
80 Hz high-pass and a dynamic normalizer like ffmpeg's dynaudnorm). The copy is made
outside the library and deleted afterwards; the original is never changed, moved or
re-hashed. The transcript revision records the covered duration and whether the
volume was normalized. Incompatible installed
or running recorder versions block desktop capture. Build a compatible recorder,
keep original inactive for cold rollback; never interrupt a live recording.

Transcripts from ElevenLabs are split into sentence-level sections (since build 112): a
new section starts at sentence-ending punctuation, a speaker change, a pause of more than
1.5 s, or after 30 s or 80 words. Small timing faults in a response (overlapping speakers,
zero-length or untimed words, ends past the audio) are repaired instead of discarding all
timing; only when most words have no usable timing, or the words cover less than 90% of
the response text, does a transcript fall back to whole-recording text. The transcript
payload keeps its `schema_version` 1 and adds `timing_source` (`words`, `approximate` or
`recording`), a compact word list (`words`: speaker table plus start, length in
milliseconds, speaker index and text per word, about 0.2 MB per hour) and ElevenLabs'
`transcription_id` when the response has one. Readers ignore keys they don't know.

Refine Transcript Sections… turns a whole-recording transcript into sentence sections with
approximate times, using only the verified recording on this Mac: it finds the speech
regions from one-second loudness levels and spreads the sentences across the speech time by
word count. Each refinement adds a new revision with the same text, `timing_source`
`approximate`, and `refined_from_revision_id` in its payload, and makes it current; the old
revision is kept and its citations still resolve. Since build 113 the speech is measured on
the volume-normalized signal, only within the transcript's covered span (0 to
`coveredDuration` when set); if the detected speech is implausible for the word count
(outside 1.5–4 words a second) the sentences spread from the first to the last detected
sound; one- and two-word sentences join a neighbour; and each section is kept within
1.2–4.5 words a second and at least a second long. Approximate revisions record
`alignment_version` (payload) / `alignmentVersion` (revision). A transcript refined by the
current version is left alone; one refined by an older version (build 112's has none) is
refined again from its original whole-recording text, adding another revision and keeping
every earlier one. A transcript that can't be placed is skipped with a reason.

## Over-the-air updates

LCP Desktop uses Sparkle 2, pinned to exactly 2.10.1, with Sparkle's standard
user interface. The feed is `https://lcp.betanine.dev/updates/appcast.xml`
(`SUFeedURL`); the feed and archives are HTTPS only. `SUEnableSystemProfiling` is
false, so update checks send no system profile. `SUAllowsAutomaticUpdates` is
false: installing always needs a click. Automatic checks start only after the
user agrees in Sparkle's permission prompt or turns on **Check automatically**;
**Check for Updates…** works regardless.

Signatures: every archive carries an Ed25519 `sparkle:edSignature` made by
`sign_update` with the private key in the build Mac's login Keychain (account
`lcp-desktop`). The app holds the public key (`SUPublicEDKey`) and Sparkle rejects
an archive whose signature, length or bundle version doesn't match its appcast
item. The private key is never exported, committed, copied into a build or
placed on the server. Published apps are signed inside-out with one Apple
Development identity (Sparkle's XPC services, Autoupdate, Updater.app and
framework, LCPAgentBridge, then the app); `publish_update.py` refuses ad-hoc
builds, verifies `SHA256SUMS`, refuses a build that isn't newer than every build
its channel offers, uploads the archive before the appcast, replaces the appcast
atomically and then checks the public appcast and archive bytes and signature
over HTTPS.

Archives: `local_updates.py`, `remote_release.py` and `publish_update.py` inspect
every ZIP member before extracting (`check_archive_members`). Members must lie in
`LCP Desktop.app` or ditto's `__MACOSX`, with no empty, `.` or `..` path
components and no duplicates (compared case- and normalization-insensitively, as
APFS does). The only symlinks allowed are inside Sparkle.framework, with a
relative target that has no empty, `.` or `..` component, and no member (nor a
`__MACOSX` companion of one) may lie beneath any symlink. Sparkle's own links are
all downward (`Versions/Current -> B`, `<name> -> Versions/Current/<name>`).

Channels: stable items have no `<sparkle:channel>`; test builds carry
`<sparkle:channel>testing</sparkle:channel>`. `allowedChannels` returns
`["testing"]` only while **Receive test builds** is on (user default
`LCPReceiveTestBuilds`). Promotion adds a stable item that reuses a test build's
archive and signature. The appcast keeps every stable build and the newest five
test builds; archives it no longer references are deleted, and an archive name is
never reused for different bytes.

Recording guard: the shared capture lease
(`~/Library/Application Support/LCP Capture/capture.lock`, `flock`) blocks every
step that could replace the app. While it is held, by LCP or the standalone
recorder, Sparkle does not proceed with an update (`shouldProceedWithUpdate`
throws) and a relaunch is postponed (`shouldPostponeRelaunchForUpdate`). LCP's own
recording, including a stopped recording awaiting confirmation, disables the update commands; if another recorder holds the lease, a
click explains that updates wait for the recording. A probe never creates the
lease and treats an unexpected lease file as held, but it takes a free lease for
an instant, and a recorder starting at that instant would fail. So the lease is
probed only when a decision needs it (Sparkle's proceed and relaunch hooks, the
quit decision with a prepared update, a click on Check for Updates or Check Now,
and opening Settings → General, which holds Updates), and polled every 3 seconds only while a check,
install or quit waits for a recording; the poll stops as soon as nothing waits. Sparkle installs a prepared update when LCP exits and offers no way to
withdraw it, so while another recorder holds the lease LCP refuses to quit and
offers to quit when the recording ends. LCP's own recording is finalized before
LCP exits, as before.

Coexistence with `local_updates.py` (one installer per quit, never an older build
over a newer one):

1. Sparkle does not start an update (show, download or prepare it) while the local
   updater has a build queued for this app that is equal to or newer than
   Sparkle's candidate. **Restart to Update** installs the queued build.
2. `local_updates.py apply` waits while Sparkle's installer job
   (`org.lcp.Desktop-sparkle-updater`) is running, from preparation until it has
   installed after quit. Afterwards it drops a queued build that is older than the
   installed app, or equal to it with a different signature (another updater's
   copy of the same build), and keeps the installed app.
3. If a newer local build is queued after Sparkle prepared an older one, the two
   install one after the other at that quit, never at the same time and never
   older over newer.

## Feed v1

Exporter writes immutable payloads then an atomic index.json complete generation.
Importer validates bounds, schema, paths, payload digests and complete generation
before one commit. Preserve previous generation and authored mappings on failure.
No raw jobs/credentials/absolute rack paths/audio are exported. Blocked/unaccepted
jobs export status only. Content requires strict accepted-head identity and quality.

## Storage and recovery

The native model is a VersionedSchema v1 SwiftData transaction envelope containing
Codable domain records. Relationships and immutable revision histories are
validated in one transaction under a process-safe flock. Additions to this
schema use optional fields where earlier backups may lack a value.
Future schema markers fail explicitly rather than attempting a destructive
migration. Before restore, the repository validates a separate fresh store and
keeps a pre-restore backup; damaged input remains untouched.

Portable backups include original materials, activity history and the exact
transcript revisions retained by citations and bookmarks. Unpinned transcript
cache stays in the source library. After restoring, the student can import the
feed again to recover available uncited transcripts. Restored agent access
requires a new grant.

A transcript repair can change both the words and the cue boundaries. An
entry keeps its original citation until the student reviews a passage from
the repaired transcript and saves a correction. The entry's earlier revision
retains its own citation. A reviewed agent's input manifest records the
sources it actually received at the time.

The **Include linked lecture audio** option in the backup dialog copies each
linked recording after checking its byte count and SHA-256. Restore verifies
the included files and links each recording to its copy in the recovered
library. Audio is optional on every export. For a lecture with local audio,
the reader can play a verified recording while its transcript is unavailable.

Missing/corrupt managed files are shown as unavailable so the academic library
can still open. Exact-hash relinking can repair a missing/corrupt original;
complete backups and newly saved citations require verified bytes and locators.
A structurally unreadable/future store is preserved; the UI can validate a backup
into a new profile without overwriting that store.

## Agent interoperability

The Codex CLI interoperability check uses fictional class materials and transcripts.
It lists granted classes, searches both source types, retrieves passages, and
resolves returned citations against their original digests and locators.
Clients that accept file attachments can read a reviewed export of `context.md`.
The recipient’s answer and citation return require verification in that client.

## Scope and provenance additions within schema v1

Local grant, export and human search controls support explicit material selection
and inclusive source time bounds. Time means a material's import instant, an
activity's event instant, or a lecture's known capture instant; unknown lecture
instants are omitted whenever a bound is set. Stored grant restrictions also
apply to direct citations, lists and agent-created snapshots. An empty explicit
material list never broadens into all context. Proposal capabilities can be
revoked while retaining read access.

Class session/location details, grant bounds, and agent input manifests are
optional additions so prior schema-v1 records and backups still decode. A nil
input manifest means unknown actual inputs; an empty array records an explicit
review that no LCP inputs were supplied. Input citations and answer citations
are distinct, validated, pinned dependencies. Immutable activity revisions retain
their own attribution and input manifest; restoring an older backup validates
its existing snapshot without backfilling historical metadata.

`ClassEnrollment.color` (build 122) is an optional palette name the student
chose (`cobalt`, `peach`, `mint`, `plum`, `mustard`, `ink`, `rose`, `teal`).
It stays within schema v1: libraries and backups without it still decode, and
earlier app versions ignore the key (an earlier version that rewrites the class
drops it, and the class returns to its default colour). A nil or unknown value
uses a computed default that is never written: within each term, in library
order, a class takes the first palette colour no other class in the term uses,
so adding a class never changes existing colours. LCP Sync's agent projection
does not include the colour.

`ClassEnrollment.sidebarPosition` (build 123) is an optional place in the class's
term, set when the student reorders a term. Every list of classes uses one order:
terms in library order; within a term, positioned classes first in position order,
then the rest A to Z by short label; classes without a term last. A term nobody
reordered is therefore A to Z, and a class added later appears at the end of its
term. Moving a class to another term clears its position. Archived classes keep
theirs. Reordering writes positions for one term in one save and never reorders
`ContextState.classes`, whose order sets the default colours. Like `color`, the
field is optional within schema v1: older libraries and backups decode, and earlier
app versions ignore the key.

Collapsed terms and the Appearance setting are device preferences in UserDefaults
(collapsed terms keyed per library and term), not library data, and are not backed
up. Demo and temporary libraries keep them in memory.

Saving (build 125). `ContextRepository.update` still reloads the state under the
exclusive lock, applies the mutation, runs every graph validation rule, reads and
hashes the bytes of every newly referenced payload and new citation, and writes one
transaction. Two things are no longer repeated on every save. First, payload
availability: payloads are content-addressed and LCP never rewrites a verified one,
so a reference that was already checked and found available stays available; a save
re-reads only references new to the state and those already known to be unavailable
(a repaired payload is noticed on the next save). Second, the desktop adopts the
state `update` just wrote instead of reading, validating and hashing it again. The
full check (read, validate, hash every payload) still runs on open, on `refresh()`
and after transcript cache cleanup, so damage made outside the app is reported as
before. Within one save each payload is read and hashed at most once. There is no
digest cache that outlives a save.

From build 126 every desktop action whose writes all go through `update` (with any
`storePayload` it needs) adopts that state the same way: imports, Canvas linking and
sync, proposals, bookmarks, pins, web links, coursework, transcript refinement and
feed imports. If any step of such an action fails, the workspace reads the library
back in full. Actions that only read, or that write outside `update` (relinking a
damaged original, restore), and every path that exists to see changes made outside
the workspace (launch, Refresh, `refreshIfChanged`, opening a citation link,
reviewing an association change, the Drive folder link) keep the full read.

Sidebar reorders (Move Up/Down, drag, Sort Term A to Z) update the workspace's state
at once and save after the next frame, one at a time in order; a failed save restores
the saved order and reports the error.

## Reviewed lecture association corrections

A recording can move between academic classes or become unassigned without
changing its audio identity, recording destination or publication facts. The
repository appends an immutable association revision using only citations saved
before the change. Current browsing and search follow the current class. A former
class may resolve only an exact retained historical citation, including its
original identity, revision, digest and locator; it does not gain access to other
cues or future revisions. Grant restrictions and revocation still apply.

Scoped historical context bundles include only the retained passage. They omit
the full transcript payload, which could expose other cues, and explicitly report
passages omitted by the size budget. Repository backups retain the complete pinned
payload under the user's recovery authority. History participates in retention
and restore validation. The optional history field preserves older schema-v1
records exactly; ordinary edits cannot erase or fabricate a history ledger.

## Reviewed university coursework sources

Canvas assignment/quiz details retain an optional `courseworkContext` on the
immutable material revision. It contains the refreshed title, kind and exact
deadline instant, independently of the list row and the Mac's current timezone.
Missing deadlines stay nil; malformed dates fail the import. The original text
also retains the Canvas deadline string for source inspection.

A local `CourseworkService` prepares a read-only review of that revision. Explicit
acceptance upserts only the coursework linked to that material in that enrollment,
checks the current material revision, coursework snapshot and term timezone under
the repository transaction lock, and is idempotent on retry. Reimporting a source
does not change coursework. Acceptance preserves personal progress, related
sources and the user's submission link. The local agent bridge has no new
coursework-write or deadline-write capability.

`CourseworkItem.sourceCitation` and `relatedCitations` are optional schema-v1
additions. Related material citations support the existing Canvas, Drive, Gmail,
Gradescope, UCI and local import paths. Core validation enforces same-class
material evidence, bounded selections and exact revision/digest/locator validity.
Their payload references participate in ordinary pinning, validation and portable
backup/restore; source updates do not remap an existing selection. Old records
decode with these fields absent. This adds source provenance to coursework,
without representing manual progress or local deadline edits as Canvas writes.

The shared university importer also recognizes `google-calendar` documents from
the existing Calendar client. Permanent Calendar URLs permit only the `eid` query
key; credential-bearing query values remain rejected.

## Notes (build 128)

### Note format

- A note body is Markdown text, stored exactly as typed in `ActivityEntry.body`, its content payload
  and each `ActivityRevision`. The editor never normalizes it: opening a note and leaving it unedited
  leaves the body byte-for-byte unchanged and creates no revision.
- Supported syntax: CommonMark; GFM task lists (`- [ ]`, `- [x]`) and pipe tables; GitHub callouts
  (`> [!NOTE]`, `[!TIP]`, `[!IMPORTANT]`, `[!WARNING]`, `[!CAUTION]`).
- Math is TeX: inline `$…$` and `\(…\)`, display `$$…$$` and `\[…\]`. `$` follows pandoc's rules: an
  opening `$` is followed by a non-space, a closing `$` is preceded by a non-space and not followed by
  a digit, so "$5 and $10" stays text. `\$` is a literal dollar. Nothing in code is math, and a span
  never crosses a blank line. Only closed spans render (a streaming reply shows its source until the
  closing delimiter arrives).
- **Toggles** are a foldable callout: `> [!TOGGLE]- Summary` followed by `> ` body lines. LCP writes
  the `-` marker and never writes fold state into the body: folding is view state only, so folding
  and unfolding never changes the note or creates a revision. Chosen over `<details><summary>`
  because it is plain Markdown with no raw HTML (the agent bridge, search, read views and other
  Markdown tools see a quote with its text), matches the callout family, and round-trips exactly.
- **Citations are mentions plus attached sources.** A note's `citations` are the
  `[label](lcp://citation/…)` links in its body (in order of first mention, each once), followed by
  its still-attached older sources. `@` inserts a link built by `CitationLink` for an exact source of
  the note's own class (pinned to its current revision); deleting the link removes the citation on
  the next save. Pasting an `lcp://` link turns it into a mention after the same checks. A source
  from another class is refused. New citations come only from mentions.
- **Attached sources.** Citations a note carried before build 128 without a mention in its body
  (for example a plan saved with "Save to Each Class's Notes", or a lecture bookmark) stay attached:
  they are listed under Sources, each with a Remove button, and carried into every new revision
  until removed. LCP never rewrites the user's text to hold them. Transcript-citation replacement
  (the existing review) replaces an attached citation in place, or rewrites a mention's link to the
  reviewed cue.
- Immutable revisions and citation contracts are unchanged: each committed save is a new
  `ActivityRevision` with its own content payload and the exact citations, and a citation keeps
  resolving to the revision it names.

### Saving, drafts and conflicts

- Typing writes a crash-safe draft, not a revision: `<library>/Drafts/notes/<draft-id>.json`, written
  atomically, holding the title, body, properties, attached sources and the revision it started from.
- Drafts are **not** in backups or sync: a backup is the validated committed state and its payloads,
  and a draft is device-local unfinished work that a restore elsewhere could otherwise resurrect over
  newer revisions. Drafts are **not** library state, so agent access (the MCP helper, context bundles,
  search) never sees them.
- One immutable revision is committed, and only if the title, body, citations or the note's
  properties changed: when leaving the note (another note, page or class), after 30 s without
  typing, on ⌘S, and when the window closes or LCP quits (the existing quit path). A committed save
  removes the draft.
- On launch LCP recovers uncommitted drafts with a short notice; each opens in its class's Notes.
- Conflicts use the existing version precondition: if the note's revision changed underneath (an
  accepted agent proposal, another window), nothing is overwritten. The page offers **Keep Mine as a
  New Note** (the open text becomes a new note) or **Reload Theirs** (the draft is discarded).
- Agent proposals (`propose_note`, `propose_study_log`) are Markdown with `$…$` / `$$…$$` math; only
  the tool descriptions changed.

### PDF export

- "Export as PDF…" typesets a note with the read renderer on Letter (US, Canada, Mexico and other
  Letter regions) or A4 paper, 0.75 in margins, toggles open, tables as grids.
- Rendering (editor, read views, print): inline math is sized so its x-height matches the body
  font (fractions at about 85% of body size); display math and tables have 0.7 em above and below,
  and blank lines next to them take no extra height.
- **Math engine (build 129).** MathJax 3.2.2 (bundled, Apache-2.0; TeX with all extensions except
  `noundefined`, `noerrors` and `bussproofs`, so unknown commands and TeX errors are reported)
  typesets to SVG inside one JavaScriptCore context on a background queue, created on first use;
  AppKit draws the SVG natively. No web view and no network. Results are cached by source and
  mode; images by size and colour. The editor shows a light placeholder until an equation is
  typeset; print, read views and tables wait for the engine. MathJax lays `\tag{…}` out across
  the full width, so LCP draws the tag after the equation instead (`\qquad (…)`); the note keeps
  its source. A display equation wider than the column is scaled down to fit.
- **Equation editing (build 129).** Equations render everywhere, including on the caret's line;
  they're edited in a popover under the equation (click it, or Return when it's selected; ⌘⇧E, "/"
  Inline equation and Math block, or "$$" then Return for a new one): a highlighted TeX field, a
  live preview, any error, Done (Return), Shift-Return for a new line, Esc to cancel. Done keeps the
  equation's own delimiters (`$…$`, `$$…$$`, `\(…\)`, `\[…\]`, a multi-line `$$` block stays
  multi-line) and is one undoable edit; Done with an empty source removes the equation. The arrow
  keys treat an equation as one unit (moving onto it selects it). VoiceOver reads "Equation:
  <source>", and copying gives the source. Mentions print as their label with the
  source's title; no `lcp://` link or local path is printed.

### Block tools and page (build 130)

Every form below is plain Markdown or an allow-listed HTML-like form, kept byte-for-byte and
readable in other tools; LCP never renders arbitrary HTML.

- **Underline** `<u>text</u>` (exactly that tag, no attributes). **Highlight** `==text==` (yellow).
- **Colour** `<span data-color="NAME">text</span>` and **background** `<span data-bg="NAME">text</span>`,
  with NAME one of gray, brown, orange, yellow, green, blue, purple, pink, red (Notion's set). Only
  that exact form is recognised: any other attribute, tag or colour name stays visible text.
  Colours use the system palette, so they follow dark mode and Increase Contrast; print uses the
  light appearance. A block's colour wraps each of its lines' text in the same span.
- **Heading 4** `#### `. **Toggle headings** `> [!TOGGLE]- ## Title` (the toggle callout with a heading
  marker in its title; elsewhere it reads as a quote with a heading).
- **Table of contents** `[TOC]` alone on a line: drawn as links to the note's headings (toggle
  headings included), spaced like a paragraph. A slim outline of the headings sits in the page margin.
- **Code** keeps the fence's info string as its language (`swift`, `python`, `c`, `cpp`, `java`,
  `javascript`, `typescript`, `sql`, `bash`, `markdown`, `latex`; common aliases are recognised).
  Highlighting is LCP's own small rule set; no dependency was added. The fence lines are hidden
  unless the caret is on them, like other Markdown markers; the language label stays at the top right.
- **Tables** stay GFM pipe tables. Editing a table (add or remove a row or column, the header row)
  rewrites it with each column padded to its widest cell; an unedited table is never rewritten.
  GFM always has a header row, so "header row off" is an empty header row, which isn't drawn.
- **The table grid.** Unless the caret is in a table, the editor draws it as a grid. The same
  grid is used in read views and PDF export. The grid has:
  - the body font, padded cells, light grid lines and rounded outer corners;
  - a semibold header row on a subtle background;
  - column alignment from the delimiter row (`:---`, `:---:`, `---:`);
  - inline styles and equations rendered in the cells.

  The pipes and the delimiter row are hidden.
- **Editing the grid.** A click on a cell opens a one-line field over it that holds that cell's
  Markdown.
  - Tab and Shift-Tab move between cells; Tab after the last cell adds a row.
  - Return moves down a row, or adds a row from the last row. Escape returns to the note.
  - The hover "+" bars add a row at the bottom or a column at the right.
  - A committed cell rewrites the table as one undoable change. A cell left unchanged writes
    nothing.
  - A typed `|` is stored as `\|`, and line breaks become spaces.
  - Undo and redo keep the grid.
  - The block menu's "Edit as Markdown" puts the caret in the table, which shows its source until
    the caret leaves.
- **Columns** are deferred: Markdown has no clean, widely read form for side-by-side columns, and an
  LCP-only container syntax would read badly in other tools.
- **Page icon**: the title's leading emoji and a space (`🌊 Wave notes`), so the title stays plain
  text. An empty title shows a grey "Untitled" placeholder (also in the list); it saves as "Untitled".
- **Dates**: "/" Date inserts a date as text, or, for coursework with a due date and a source, a
  mention of that source (a citation, like @).
- **Block moves** (drag, ⌘⇧↑/↓, Move to another note) keep each block's lines; a blank line keeps a
  moved block from merging with a neighbouring paragraph, quote or table, and list items move within
  a list without one. Each move is one undoable edit; the note saves through the normal revision path.
  "Move to another note" adds the block to the end of that note as a new revision there.
- **Trash** (soft delete): `ContextState.trashedActivityIDs` (optional; libraries without it have
  none). A trashed note keeps every revision, so citations to it still resolve, and it's included in
  backups; it's left out of the Notes list, class search and context bundles until restored. There
  is no permanent deletion. An app older than build 130 that saves the library drops the list,
  which restores any trashed notes.
- **Move to another class**: a note's revision history belongs to its class, so moving makes a new
  note in the other class with the same text and moves the original to Trash. A note with citations
  (or an agent input manifest) can't move: citations belong to their class.

### Media in notes (build 131)

Media stays ordinary Markdown on a line of its own. Search, agents and other tools read it as an
image, a link or a quote; the bytes are never in the Markdown.

**Forms.** Every form round-trips byte for byte.

| Block | Markdown |
|---|---|
| Image, audio or video, shown inline | `![caption](lcp-asset:<sha256>?name=…&type=…&size=…&width=…)` |
| File card | `[label](lcp-asset:<sha256>?name=…&type=…&size=…)` |
| Lecture, by reference | `[Lecture · Thu, Dec 3](lcp://recording/<recording UUID>)` |
| Timestamp | `[12:34]` or `[1:02:03]` in text |
| Web bookmark | `> [!BOOKMARK] [title](https://…)`, then an optional `> description` line and an optional `> ![](lcp-asset:…)` icon line |

- **Asset links.** The `lcp-asset:` parameters are percent-encoded, and only letters, digits and
  `-._~/` are left as they are.
  - `name` is the file name, `type` the media type and `size` the byte count.
  - `width` is the width an image is shown at, in points. Without it, the image is shown at column
    width, or at its own width if smaller.
  - The caption is the image's alt text.
  - PDFs are file cards. An `![…]` image link with type `application/pdf` shows the PDF's first
    page as an image.
- **Timestamps** play the lecture embedded nearest above them, or the note's first lecture if none
  is above.
- **Transcript citations.** In a note that embeds a lecture, a cited transcript moment plays that
  lecture from its cue. The citation itself is unchanged.
- **Bookmarks.** An unknown GitHub callout kind reads as a plain quote elsewhere.
- **Imports.** Paste, drop, "/" Image, File and Audio or video add media; "/" Lecture and "@" on a
  recording embed a lecture.
  - Images, audio and video show inline; other files become cards.
  - Up to 8 files are taken from one paste or drop.

**Storage.**
- Each asset is a content-addressed payload in the library, under the existing 32 MiB payload cap.
- Every `ActivityRevision`, and the current `ActivityEntry`, has a new optional `assets` list: the
  payload references its body links.
  - The repository fills `assets` from the body on every save.
  - A link to bytes that aren't in the library is refused.
  - Validation refuses a revision whose body links an asset its list doesn't include.
- **Retention.** Old revisions keep their own lists. So an image removed from a note stays in the
  library, and in backups, while any revision links it.
- **Backups.** `assets` is part of every payload set: backup export and verification, restore and
  availability checks. A backup that is missing an asset's bytes is refused.
- **Lectures** are embedded by reference. The recording's audio is never copied into a note.
- **Unreferenced bytes.** Bytes imported into a note but removed before it is saved stay in the
  payload store, linked by nothing. They aren't in backups. LCP has no payload garbage collection
  yet.
- **Older apps.** An app older than 131 decodes libraries with `assets` and ignores the field. If
  such an app saves the library, the lists are dropped, and its backups then leave the asset bytes
  out.

**Import.**
- Photos lose their location: GPS metadata is removed without re-encoding where ImageIO can write
  the format. Otherwise the image is re-encoded as a PNG with no metadata. The editor then shows
  "Location data was removed from “…”."
- Other files are stored exactly as given.
- **Supported formats.**
  - Images: HEIC, PNG, JPEG, GIF (shown as its first frame), WebP (when macOS decodes it) and PDF
    pages.
  - Audio and video: whatever AVKit plays.

**Viewing.**
- Quick Look, Open, Show in Finder, the audio and video players and Download use a read-only copy
  in a private temporary folder (`LCP Note Media/<sha256>/<name>`). The payload store is never
  opened by another app.
- The PDF card's preview is an inline PDFKit view built from the bytes in memory.

**Bookmarks.**
- Pasting a bare web link on a line of its own only offers "Create bookmark". Nothing is fetched on
  paste.
- After the click, one ephemeral, cookie-less request fetches the page's title, description and
  icon. They are stored in the Markdown; the icon is stored as an asset.
- If the fetch fails, for example offline, the bare link is kept.
- "/" Image → Link fetches an image only when Embed is clicked.

**Agents and LCP Sync.**
- The agent bridge sees a note's Markdown, links included: in search, citations and context
  bundles. Asset bytes are never resolved, read or copied into a bundle.
- LCP Sync's encrypted backup carries classes, recordings and transcripts, not notes. So it carries
  no note text and no note assets.

**Block tools.**
- Media blocks have the handle, drag, Duplicate, Delete, Copy as Markdown (which keeps the
  `lcp-asset:` links) and Move to another note. Turn into and Colour don't apply to them.
- Images also have hover controls:
  - resize handles, which store `width`;
  - Caption;
  - "⋯": Replace, Download, Show in Finder, Copy, Full Width and Delete.

  Each change is one undoable edit.

**Print.** The PDF draws:
- images at their width, with captions;
- file cards, audio and video as labelled boxes;
- lectures as a labelled box with the title;
- bookmarks as the title, description and URL.

No `lcp-asset:` or `lcp://` link is printed.

### AI in notes (build 132)

AI in notes uses the student's own provider connections, the same ones Chat and the Planner use, and
keeps their safeguards.

**Opening it.**
- ⌘J, or the block menu's **Ask AI…**, opens a prompt at a block.
- The block menu's **AI actions** and the selection toolbar's **Ask AI** menu offer: Explain,
  Summarize, Improve writing, Proofread, Make shorter, Translate…, Convert to LaTeX, Make
  flashcards and Quiz me.
- "/" **Lecture notes** asks for a transcribed recording in this class.

**Before sending.** Every request shows a disclosure of exactly what it sends:

| Action | Sent |
|---|---|
| Ask AI, Explain | The instruction, the selection (if any) and the whole note |
| Every other action | The instruction, the selection and the note's title |
| Lecture notes | One part of the transcript per request, as `[m:ss] text` lines, with the class and lecture title. No note text and no audio. |

- **Text only.** The note's text is sent with media replaced: `[Image: caption]`, `[File: name]`,
  `[Audio: …]`, `[Video: …]` and `[Lecture: title]`. Bookmark icons are dropped. No `lcp-asset:`
  link, asset digest or asset byte is ever sent.
- **Class context** is off by default. When the student turns it on, Ask AI, Explain, flashcards and
  quiz include the class context Chat uses: the same retrieval, budget and pinned citations. The
  disclosure lists its classes, source count and size.

**Citations.**
- An answer may cite only the LCP sources supplied: the class context's pinned citations, or the
  note's own citations.
- Any other `lcp://` citation (made up, or with a changed revision, payload or moment),
  `lcp://recording` or `lcp-asset:` link becomes its plain label. Web links are kept.
- For lecture notes, LCP links each `[m:ss]` in the answer to the transcript moment at or just
  before it, within that request's part. The citation is pinned to this class, the recording, the
  exact transcript revision and payload, and that cue. Its ID is derived from the transcript revision
  and the cue, so the same moment is one citation. Timestamps outside the part stay plain text.

**Lecture-note chunking.**
- The transcript is split into parts of at most 12 KiB. A cue longer than that is cut, never
  dropped.
- Each part is one request, sent in order, and the parts' notes are joined.
- The result starts with a heading and the lecture's embed, so its timestamps play.

**Review and saving.**
- The answer streams into a tinted pending block under its block, rendered by the note renderer.
- Nothing is in the note until **Insert below** or **Replace selection**. Either applies one
  undoable edit, which then goes through the normal autosave and revision path. **Try again** sends
  the same request again; **Discard** removes the block.
- Flashcards become toggles (`> [!TOGGLE]- question` with the answer inside). A quiz becomes
  numbered questions, each with its answer in an "Answer" toggle.
- **Stop**, Esc, a provider error or Discard leave the note unchanged. Errors offer Copy Error
  Details, as in Chat.

**Provenance.**
- An accepted insertion is recorded on the note's next revision. `ActivityRevision.aiAssists` (and
  the current `ActivityEntry.aiAssists`) is an optional list of `{action, provider, model,
  insertedAt, characters}`, at most 64 per revision.
- The list covers insertions accepted since the previous save. It is kept with the draft until then,
  and the next revision without AI has none.
- The note stays a student note: its kind is unchanged and it has no agent identity. History shows
  "Includes AI-written text (…) from …".
- An app older than 132 that saves the library drops the lists.

**Providers in tests and the demo.** Tests use URLProtocol fixtures. `--demo` previews with
`--preview-note-ai` install a fictional in-process provider, only in a temporary demo profile. A
normal launch never registers it.
