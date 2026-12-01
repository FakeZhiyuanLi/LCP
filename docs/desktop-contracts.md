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

Settings › Agent access shares chosen classes with a remote agent through LCP Sync.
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
catalog-backed destination and 24-hour freshness, validated at start. A process-safe lock is held through finalization. Incompatible installed
or running recorder versions block desktop capture. Build a compatible recorder,
keep original inactive for cold rollback; never interrupt a live recording.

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
