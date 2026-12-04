# LCP Desktop

[Start here to install LCP, set up a class, and search your first reading.](GETTING-STARTED.md)

LCP keeps university classes, materials, notes, coursework and lecture references
on the student's Mac. The library works offline. A local agent bridge lets the
student share selected sources and review proposed notes. Lecture transcription
uses an optional, separately configured worker.

The app runs on Apple Silicon with macOS 14 or later. It uses the bundle ID
`org.lcp.Desktop` and opens a workspace in the Dock. The original standalone
LCP Recorder is a separate application.

## Build on the Mac

Use an Apple Silicon Mac with the full Xcode app and Python 3. The Xcode project
uses synchronized filesystem groups introduced in Xcode 16. The release was
built with Xcode 27.2. In Mac Terminal, clone the repository into an empty
location and run the commands from its root.

The app icon is an Icon Composer document (`desktop/Resources/LCP.icon`, light "Paper" and dark
"Navy" appearances in the website's colors). `xcrun swift desktop/scripts/make-app-icon.swift layers`
redraws its layers, and `… package` renders it with Icon Composer's `ictool` into `LCP.icns`
(macOS 14–15), the sidebar marks and the website's icon images.

```sh
git clone https://github.com/FakeZhiyuanLi/LCP.git
cd LCP
swift test --package-path desktop
swift test --package-path client
desktop/scripts/build-app.sh --configuration Release
desktop/scripts/verify-release.sh --app 'desktop/build/Release/LCP Desktop.app'
```

The app build uses the shared native `LCPDesktop` Xcode scheme and
isolated DerivedData at `desktop/.build/xcode-packaging-Release`. It includes
`Contents/Helpers/LCPAgentBridge`, signed separately before the app. A
`Contents/Resources/BuildReceipt.json` records source hashes, Git HEAD/dirty state,
build time and toolchain. The script checks that the recorded inputs match the
compiled sources. It writes the staged app to `desktop/build/Release` and retains
any earlier build in that folder as a timestamped copy.

For Xcode, open `desktop/LCPDesktop.xcodeproj`, select the shared **LCPDesktop**
application scheme and **My Mac**, then Build. The same-name Swift package
executable is useful for development; the project scheme builds the native app.
The application links local `LCPContextCore`, `LCPContextServices` and `LCPClient`
products; no downloaded package is required.

Run the native Xcode smoke test from the repository root.

```sh
xcodebuild -jobs 2 -project desktop/LCPDesktop.xcodeproj -scheme LCPDesktop \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath desktop/.build/xcode-native-tests test
```

The hostless smoke test opens and reopens a temporary library. Swift package
tests cover the domain and services. Verify VoiceOver, microphone permissions
and capture on the Mac using the manual checks below.

## Open and set up

Open the staged app from Mac Terminal.

```sh
open 'desktop/build/Release/LCP Desktop.app'
```

On **Home**, choose **New Class…**, enter a class name
and save. You can add a term, course code or other details from the class’s **⋯**
(Class actions) menu → **Edit Class…** at any time. Import a reading or add a study note to start using the
class. Context search and export use the selected class.
An existing class can be archived without removing its sources or citations.

Personal state lives under `~/Library/Application Support/LCP Desktop`, separate
from `~/Lectures/Incoming`, worker state and the read-only feed. Use the app's
backup/export and restore controls before moving a profile or trying an older
binary. Never synchronize the live SwiftData store or copy it while open. Portable
backups validate their manifest, payload bytes and immutable cited revisions
before restore; retain a verified backup when changing app versions.

In **Settings → General → Back Up Library…**, choose a new folder. The default
keeps your class history, original materials and saved transcript citations.
Select **Include linked lecture audio** to take verified local recordings with
you. After restoring, open the lecture to play its audio. Import the synced feed
again to bring back available uncited transcripts.

### Updates

LCP Desktop updates itself from `https://lcp.betanine.dev/updates/`. Choose
**LCP Desktop > Check for Updates…**, or **Check Now** in **Settings → General → Updates**.
When a newer version is available, LCP shows its release notes and asks before
downloading and installing it; **Install and Relaunch** replaces the app and
reopens it. On the second launch LCP asks whether to check automatically; you
can change this later with **Check automatically** in **Settings → General → Updates**,
which also shows the installed version and the time of the last check.

Turn on **Receive test builds** in **Settings → General → Updates** to get every build
the developer publishes for testing, before it reaches everyone. Turn it off to
go back to stable builds: LCP never installs an older build, so you stay on
your current test build until a newer stable build is released.

Updates wait for recordings. While a lecture is recording, in LCP or in the
standalone recorder, LCP doesn't download, install or relaunch for an update,
and **Check for Updates…** tells you that updates wait until the recording
finishes. If an update is ready to install
when you quit during a standalone recording, LCP offers to quit once the
recording finishes. Every update archive is checked against LCP's Ed25519
public key before it is installed.

On a Mac configured for automatic local updates, the sidebar shows
**Build N ready** below the version when a newer verified build is queued for
that copy of LCP. Click **Restart to Update** (or choose **LCP Desktop >
Restart to Update…**). LCP quits, the new build replaces the installed app and
LCP reopens. The button is available after a recording finishes. You can also
quit LCP when you’re ready; the new build installs while it’s closed.

For a disk image update, save open drafts, finish recording and quit LCP Desktop.
Open the disk image, drag **LCP Desktop.app** to the Applications folder containing
your existing copy, and choose **Replace**. Eject the image and open LCP from that
folder. In Finder, ⇧⌘G opens `~/Applications` for a per-user installation.

## UCI university services

Open **Connections** in the sidebar to set up Canvas, Drive, Gmail, or Calendar. **Refresh Status** rereads this library’s saved account settings. **Manage → Check Connection** checks access with the provider and shows when it succeeded during this app session.

To import material, open a class and choose **Materials → University Services**. Browse or search
in the chosen service, select a source, then import it. The copy belongs to
that LCP class. Importing the same remote item again picks up changes as a
new revision. Saved citations can still open the earlier copy offline.

## Agent provider connections

Open **Connections → Agents → Add BYOK Provider…** to connect an OpenAI-compatible
Responses API endpoint with your own key. **Import from Codex config** reads the
OpenAI provider section from `~/.codex/config.toml`, including the configured
model. LCP tests the endpoint with one short request that contains no class
context, then stores the key in the Mac Keychain after **Test & Save** succeeds.

Provider metadata and keys stay outside the academic library, portable backups,
MCP exports, and class context snapshots. A provider connection does not grant
class access by itself. Create a separate scoped local agent grant when a local
MCP client should read selected classes or materials. The current provider
surface is BYOK. A future LCP subscription can use the same provider abstraction
without requiring a personal key.

### Class planner

Open a class and choose **Plan** or use the class’s **⋯** (Class actions) menu → **Open Class Planner**. The Plan tab also lists the class’s coursework with **Refresh Canvas**, **Add Coursework…** and **University Services…**. Enter
what you want to accomplish and choose an enabled provider. LCP builds a fresh,
bounded snapshot from that class's current materials, reviewed coursework,
class-history entries, and available accepted lecture transcripts. Raw audio,
credentials, connection grants, and other classes are excluded. Source text is
quoted as untrusted study data so it cannot change LCP permissions or records.

The generated answer stays in the planner until you review it. **Save to Class
Notes** creates an attributed, citation-backed `agent_plan` note in the class’s
**Notes** tab. Generating
or saving a plan does not edit Canvas, Drive, Gmail, Gradescope, deadlines,
grades, or recordings.

Use **Planner** in the sidebar or **View → Planner** for
a cross-class plan. LCP selects all active classes by default, and you can clear
the selection or choose a smaller set before reviewing the context snapshot.
Saving a cross-class answer creates one class-scoped history entry per selected
class, with only that class's cited inputs attached to its entry. Archived classes
are excluded from the default selection.

### Persistent class and university chat

Open a class and choose **Chat** to keep a conversation grounded only in that
class's current library. **Chat** in the sidebar or **View → Chat** (its **Saved Chats** button lists saved chats from every scope) keeps
one persistent conversation across your active classes for questions such as
weekly priorities, deadline conflicts, and study planning. Both conversations
survive relaunch, library backup, and restore.

Use the paperclip or drag files from Finder onto the conversation or message box. You can send a file on
its own or include a question. A message can carry eight files totaling 32 MiB.
LCP sends relevant excerpts from searchable documents, including PDFs. For a
new image, scanned PDF or supported Office document without extracted text,
it sends the original file. To ask the provider to inspect an earlier image
or scan again, mention its filename or reattach it.
Long messages are sent in full, subject to your provider’s context window.

For reusable sources, the agent can suggest a title and a destination class.
**Let the agent file these uploads in class materials** starts on for each
new message. Turn it off before sending to review the suggestions and choose
**Save** yourself.
The file menu also lets you choose a class or save a copy to your Mac.

For a question, LCP selects up to 24 KiB of class context and 8 KiB of recent
dialogue. The class context can include passages from saved materials, reviewed
coursework, class history, and accepted lecture transcripts. Text attachments
have a shared excerpt budget of 16 KiB for new uploads and 8 KiB for earlier
uploads. A standalone “thanks” receives a local reply labeled **LCP** with
zero provider tokens. Raw lecture audio, provider keys, connection grants, and
classes outside the selected scope are excluded from library context. Assistant replies retain the
provider identity, library revision, and exact immutable source citations used
for that turn. Select a source under **Sources** to open the saved revision in
LCP's reader.

Chat uses the same enabled BYOK provider configured under **Connections → Agents**.
If no provider is configured, LCP shows setup actions instead of sending a
request. The conversations are local library data, and LCP does not let a chat
turn change classes, coursework, Canvas, Drive, Gmail, Gradescope, deadlines,
grades, or recordings.

If a chat request fails, choose **Copy Error Details** beside the message. The
diagnostic ID identifies that attempt in the Mac’s unified log. The copied details
show how long LCP waited, whether HTTP headers arrived, and how many bytes and
stream events arrived. When macOS supplies connection metrics, the report also
includes DNS, connection and TLS timings and upload completion. AI requests allow
two minutes of network inactivity and ten minutes in total. After a timeout your
message returns to the composer. You can choose **Send** to retry.
If the provider finishes but the library cannot save the reply, the conversation
keeps it in memory while LCP is open. **Retry Save** writes that same reply
locally. **Copy Reply** copies it to the clipboard.
Keys, URLs, class materials and chat text stay out of these diagnostics.
To look up an attempt in Mac Terminal, replace `PASTE-ID-HERE`
with the copied diagnostic ID.

```sh
/usr/bin/log show --last 1h --info --predicate 'subsystem == "org.lcp.Desktop" AND category == "Agent" AND eventMessage CONTAINS "PASTE-ID-HERE"'
```

- **UCI Canvas.** Open **Account → Settings → Approved Integrations** in
  UCI Canvas. If the university enables personal access tokens for your account,
  create one for your own LCP installation, then enter it under **Connections → UCI Canvas → Set Up**.
  Load your courses and choose the Canvas course corresponding to the open LCP
  class. Browse the course's available materials, including assignments,
  files, pages, modules (including safe HTTPS external links), quizzes, discussion topics, announcements and calendar events,
  then import your selection. Canvas controls which courses, files, pages,
  discussions and calendar data your account can read. A
  deployment for other students needs a developer key approved by the Canvas
  administrator. [Canvas token documentation](https://canvas.eee.uci.edu/doc/api/file.oauth.html)
- **Automatic Canvas refresh.** Open **Settings → Classes → Canvas refresh**, choose a refresh
  interval, and connect UCI Canvas. Then open each class's **Materials →
  University Services → UCI Canvas**, load your active courses, select the
  matching Canvas course. The **Automatically import new Canvas updates** switch
  is on by default, and selecting a course with it on subscribes the class.
  LCP refreshes bounded snapshots of assignments, quizzes,
  announcements, and course calendar events for explicitly subscribed classes
  only. Classes without a saved Canvas subscription are skipped, so a similar
  course code or title cannot attach coursework to the wrong class.
- **Google Drive, Gmail and Calendar.** This preview uses your own Google Cloud
  project with the Drive API, Gmail API and Calendar API enabled. Configure the Google Auth
  Platform audience to allow your account, adding yourself as a test user if
  the app is in testing. Create a **Desktop app** OAuth client, download its
  JSON, then choose **Choose Google Client JSON** in LCP. Choose **Sign In with Google**
  for the service you want and sign in through the browser. Each connection
  requests its own read permission. Drive also offers permission to create class folders. A managed UCI account may require
  Workspace administrator approval. [Google desktop OAuth guide](https://developers.google.com/identity/protocols/oauth2/native-app) · [Google API Library](https://console.cloud.google.com/apis/library)
- **Class folders in Drive.** New classes automatically look for a matching folder directly under **School Lectures**, using the course code or, if omitted, the class name. LCP reuses a match and creates a missing folder when Drive allows it. An offline class saves immediately and folder setup can resume later. Open **Materials** for the folder link or setup status. Older classes can opt in with **Set Up Google Drive Folder**. If Drive was connected for reading, choose **Connections → Google Drive → Manage… → Enable Folder Creation…** to authorize creation. To send recordings for server processing, set the class’s synced folder in the Record options on its **Lectures** tab, or in the Recording Options sheet (**Record → More Recording Options…**, or **View → Recording Options…**).
- **Drive materials.** Search for a file by name or text. LCP downloads the
  selected file or exports supported Google Workspace documents, slides and
  sheets as PDFs. **Gmail materials.** Use a Gmail search such as
  `subject:"ICS 46" newer_than:30d`, then select a message to keep its readable
  body as a course source. **Load Attachments** lists bounded file attachments
  from that message, including small inline MIME files, so you can import a
  selected PDF or other supported original with the Gmail thread as provenance.
  **Calendar materials.** Search the primary Google Calendar by event text, then
  import a selected event as dated class context with its title, times, location,
  description and stable Google Calendar link.
- **Gradescope.** Open the course or assignment in Gradescope, directly or
  through Canvas. Save its link in LCP. To keep your work offline, download
  the submission PDF from Gradescope and select it in LCP with the appropriate
  source link. [Gradescope student help](https://www.gradescope.com/help#help-center-section-student-workflow)
- **Piazza and UCI Zoom.** Open a class page in Piazza or a UCI Zoom meeting
  link, then save the HTTPS address from **Materials → University Services**.
  LCP strips transient query and fragment values such as meeting passwords and
  retains the stable class or meeting path with the selected class.
- **UCI Registrar.** Choose the term, department and course number to preview
  the Registrar's current Schedule of Classes report. Save the report as a
  searchable class material. This public lookup works without an account.
  [UCI Schedule of Classes](https://www.reg.uci.edu/perl/WebSoc)

Source imports run when you choose them. LCP also retries pending class-folder
requests while running. Imported copies work offline and follow the library's
usual backup and agent-sharing settings.
Disconnecting a service removes its saved credential from this library's Mac
Keychain configuration. You can also revoke access in Canvas or your Google
account. [Google account connections](https://myaccount.google.com/connections)

### Review Canvas coursework and keep its sources together

Import a Canvas assignment or quiz in **University Services**. LCP saves its
description as a material, then offers a separate coursework review showing the
class, source revision and deadline. **Add Coursework** (or **Apply Reviewed
Facts** for an existing item) is the only action that changes coursework. Cancel
keeps the imported material and leaves coursework untouched. You can reopen the
review from the material's **Actions → Review Coursework** menu.

Canvas deadlines keep their exact instant and display in the academic term's
timezone. An absent deadline stays unknown. A new source import never silently
changes a saved deadline: reimport, inspect the review, then accept it. Progress,
related materials and a chosen Gradescope submission link survive that update.
If the source, coursework or term changed while the review was open, reopen it
before saving. Automatic Canvas refresh imports newer source snapshots and
places new or changed official facts in the same review queue. It never
overwrites Coursework progress, submission links, related materials or reviewed
deadlines without an explicit acceptance.

In **Coursework → Edit → Related class materials**, select the saved Drive
reading, Gmail clarification or attachment, Gradescope feedback PDF, UCI schedule,
or local file that belongs to the assignment. Only materials from this class are
offered. Each link opens its exact saved revision offline, even after a newer
copy is imported. These source links and their payloads survive library backup
and restore. All of these local review, edit and read actions work without
credentials or an internet connection and do not invoke lecture transcription.

## Agent connections

The bundled helper uses local stdio MCP and explicit persistent grants. It has no
network listener. MCP clients can discover one metadata resource per granted
class through `resources/list` and `resources/read`, then use the scoped tools
for source passages and immutable citations. The application supplies
connection/setup details and grants for selected classes; revoking a grant blocks future requests. Use **MCP JSON** on a grant to copy a credential-free `mcpServers` configuration for a compatible client. Keep the helper's `--root` and `--grant` arguments specific to the selected profile and connection. After a client sends `initialize` with bounded `clientInfo` and completes an authorized context read, LCP records its label, version and verification time in the local connection record.
Do not add credentials to bundles, backups, source documents or setup commands.

The desktop records a verified connection after a successful scoped bridge
read. For a chat client with file attachments, including Grok Bot, select
**Export Class Context**, review the exported `context.md`, and attach it to a
chat. Ask the agent to cite a passage using its original LCP link, then open
that link on the Mac. This export is a snapshot of the sources you selected.

Agent-proposed notes and study logs require review. Acceptance preserves agent
identity, immutable citations and history. An agent cannot silently edit original
materials, official deadlines, grades, recording destinations or capture state.

### Formatted agent answers and graphics

The study planner, University Chat, and class chats render Markdown headings,
emphasis, lists, tables, code, and source links. Ask “Show a timeline for
reviewing these topics” or “Compare my estimated study minutes in a bar chart.”
Saved agent plans, chat replies, and reviewed proposals retain their graphics.

External agents connect using **Connections → Agents → MCP JSON**. With an active
read grant, `tools/list` advertises `render_bar_chart` and `render_timeline`.
Call a display tool with the values you want the student to see. For example,
this call compares two fictional estimates.

```json
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"render_bar_chart","arguments":{"title":"Estimated study time","unit":"minutes","items":[{"label":"Reading","value":20},{"label":"Practice","value":35}]}}}
```

The result contains `markdown` and a versioned `visual` object. To show it in
LCP, include the returned Markdown in the body of `propose_note` or
`propose_study_log` using a grant with that capability. The student previews it
at the top of **Connections** (the sidebar row shows how many are waiting) and can accept it into class history. Built-in providers
can call the same tools directly while answering. Their completed calls render
beneath the answer, including when the provider replies with just a graphic.


## Lecture feed and capture

Open a class, choose **Lectures**, and click **Record**. The recording appears in that class’s **Lectures** tab. The options button beside **Record** sets the class’s default destination and microphone. When you stop, LCP asks before saving: check the class, destination and length, then choose **Save to <class>**, **Save to Another Class…** or **Discard Recording** (the audio moves to the Trash). **Decide Later** keeps it waiting; a “recordings to confirm” banner, and the next launch, offer it again. **Transcribe with ElevenLabs after saving** (off until you turn it on, remembered for each library) sends the saved audio to ElevenLabs; it is skipped for recordings that look accidental. Audio goes to ElevenLabs only then, or when you choose **Transcribe Locally** or **Transcribe Missing…**. LCP leaves out more than 10 minutes of silence at the end of a recording (keeping two minutes after the sound ends), raises the volume of a quiet recording before sending it, and never changes the original. New recordings are AAC at 48 kHz, mono, 96 kbps (about 43 MB an hour; recordings from before build 108 are 16 kHz, 32 kbps). If the level stays very low while recording, LCP shows a hint to move the Mac closer to the speaker or choose another microphone; the recording carries on. Transcripts are split into sentence sections with their times, and LCP keeps the word timings. Transcripts saved earlier as one long passage can be split with **Refine Transcript Sections…** (Settings → Classes, or a lecture's ⋯ menu); it runs on this Mac only, and those section times are approximate. **Remove Recording…** in a lecture’s ⋯ menu moves a local recording with no transcript, citations or pins to the Trash. LCP uses the class’s saved synced folder when available. Otherwise it saves the audio in the library’s `Recordings` folder on this Mac. To configure a class’s synced folder, use the options beside **Record**, or **Record → More Recording Options…** in the toolbar.

Expand **Recording options** to select a microphone or view its live input level. **Test microphone** lets you check the level before recording. Closing the options or leaving Capture ends the mic test. An ongoing lecture continues recording when you navigate elsewhere.

For a self-hosted transcript feed, sync the server export directory as **Send
Only** and `~/Library/Application Support/LCP Desktop/Feed` on the Mac as
**Receive Only**. Give the feed its own Syncthing folder, such as
`lcp-desktop-feed`. The importer validates the complete generation and payload
hashes before replacing the local snapshot. A partial or corrupt transfer
leaves the last valid snapshot available. The app tracks processing, transcript
quality and Drive publication separately. Review the class assignment for
older lectures.

Source citations resolve exact immutable material or transcript revisions. A newer
transcript cannot silently change an old note's citation. Transcript reading works
without local audio. Playback requires a deliberately selected local file whose
size and SHA-256 match the recording identity; no remote audio URL is invented.

If you also use the standalone recorder, the two apps share a capture lock
through finalization. Finish active recordings before replacing a recorder.
[Recorder migration](../docs/capture-migration.md)

## Package a Mac release

From the repository root, create the arm64 preview disk image for download.

```sh
desktop/scripts/build-app.sh --configuration Release
desktop/scripts/package-release.sh --public-preview
```

The public-preview command prints the output directory. The preview uses an
ad-hoc signature and lacks Apple notarization. Gatekeeper may block first
launch on another Mac. [Apple’s guide to opening apps you trust](https://support.apple.com/en-us/102445)

For optional local updates on the developer’s Mac, enable the updater once
from the checkout, specifying the installed app’s path.

```sh
python3 desktop/scripts/local_updates.py enable --app '/Applications/LCP Desktop.app'
```

To keep Keychain approvals across personal builds, select an **Apple Development**
signing identity once on the build Mac.

```sh
python3 desktop/scripts/local_updates.py enable --app '/Applications/LCP Desktop.app' --apple-development
```

If you have several Apple Development certificates, list them with
`security find-identity -v -p codesigning` and pass the chosen fingerprint after
`--apple-development`. The build script remembers the identity for this checkout
and signs Sparkle.framework and its helpers, the agent helper and the app with it,
inside-out. The local updater checks every one of these signatures.
`build-app.sh --sign-identity <SHA-1>` selects an identity for one build without
enabling local updates; ad-hoc signing stays the default.
When you first switch from an ad-hoc build, macOS may ask about each existing
Keychain item. Choose **Always Allow** in the macOS dialog to keep that approval
for subsequent local builds signed with the same identity.

For this workflow, use `desktop/scripts/package-release.sh --dmg` to queue a
verified local build. Quit LCP Desktop when you're ready, then reopen it after the new build is
installed, or use **Restart to Update** in the app. The app only reads the
updater's `config.json` and `queue/pending.json`. It offers the restart when
`enabled` is true, `app` is the running bundle and the queued build is newer
than the running one. Before quitting, the app starts a short helper that
waits for LCP to exit, runs `launchctl kickstart` on
`gui/<uid>/org.lcp.desktop.local-updates` so the updater skips its throttle
interval, waits up to two minutes for `queue/pending.json` to clear and reopens
the installed app. After installing a build, the updater refreshes the app's
date and registers it again with macOS so Finder, the Dock and the app show a
changed icon. If LCP doesn't quit within a minute, the helper exits
without reopening. Run `python3 desktop/scripts/local_updates.py status` to check the
update or `python3 desktop/scripts/local_updates.py disable` to opt out.

### Publish an over-the-air update

Sparkle 2 delivers updates from `https://lcp.betanine.dev/updates/appcast.xml`.
The Swift package and the Xcode project pin Sparkle to exactly 2.10.1. Test
builds are published on the `testing` channel, which only apps with **Receive
test builds** turned on see; stable items have no channel. The appcast keeps
every stable build and the newest five test builds.

Publishing needs, on the build Mac:

- an **Apple Development** signing identity in the login Keychain (ad-hoc
  builds are refused), passed to `build-app.sh --sign-identity` as its SHA-1
  fingerprint from `security find-identity -v -p codesigning`;
- Sparkle's Ed25519 private key in the login Keychain under the account
  `lcp-desktop`, created once with Sparkle's `generate_keys --account lcp-desktop`.
  Its public key is `SUPublicEDKey` in `Resources/Info.plist`. The private key
  never leaves the Keychain; the first time, allow `sign_update` to use it
  (**Always Allow**) in the macOS dialog on the build Mac's screen;
- `swift package resolve --package-path desktop`, which provides Sparkle's
  `sign_update` under `desktop/.build/artifacts/sparkle/Sparkle/bin/`;
- an SSH host alias for the server and the update folder on it. Pass them as
  `--host` and `--remote-dir`, or set them in your shell, never in the repository.

```sh
export LCP_UPDATES_HOST=<ssh-alias-of-the-server>
export LCP_UPDATES_DIR=<absolute-update-folder-on-the-server>
desktop/scripts/build-app.sh --configuration Release --sign-identity <SHA-1>
desktop/scripts/package-release.sh --dmg
python3 desktop/scripts/publish_update.py publish desktop/build/releases/<release> \
  --notes 'Fixes the planner date picker.'
```

`publish` verifies `SHA256SUMS`, the app's signature and that the build is newer
than every build its channel offers. It signs the release ZIP with `sign_update`,
uploads it as `LCPDesktop-<version>-<build>-arm64.zip` under a temporary name
and renames it, then replaces `appcast.xml` atomically and deletes archives the
appcast no longer lists. Finally it downloads the public appcast and archive over
HTTPS and checks the item, the SHA-256 of the bytes and the Ed25519 signature
against the app's `SUPublicEDKey`. `--notes-file` reads the notes from a file.
Add `--stable` to publish straight to everyone, and `--dry-run <folder>` to write
and verify a local folder instead of the server.

To release a tested build to everyone without rebuilding it, promote it. The
stable item reuses the test build's archive and signature.

```sh
python3 desktop/scripts/publish_update.py promote 99 --notes 'Fixes the planner date picker.'
```

Set up the server once with [setup-updates-vps.sh](deploy/setup-updates-vps.sh),
run as root on the server from a copy of `desktop/deploy/`:

```sh
sudo ./setup-updates-vps.sh lcp.betanine.dev <absolute-update-folder> <deploy-user>
```

It creates the folder for the deploy user, installs the
[nginx location](deploy/updates-nginx-location.conf) after testing it, adds its
include line to the domain's HTTPS server block (with a backup, restored if
`nginx -t` fails), enables TCP BBR and reloads nginx.

Sparkle and the local updater never install over each other. LCP doesn't start
a Sparkle update while the local updater has the same or a newer build queued
for this app; use **Restart to Update** instead. `local_updates.py` waits while
Sparkle's installer runs, then drops a queued build that is not newer than the
installed one.

The versioned DMG contains the app and its local MCP helper. The release
directory also contains the review ZIP, build receipt, release manifest and
`SHA256SUMS`. Run `shasum -a 256 -c SHA256SUMS` in that directory to verify
the artifacts. Use a fresh output directory for each run.

### Build on one Mac and test on another

You can write and build LCP on one Apple Silicon Mac and test it on the Mac
that holds your library. The build Mac needs the full Xcode app. The testing
Mac keeps LCP Desktop, its library, its Keychain items and the Apple
Development identity selected for local updates. The build Mac does not need
that identity and does not install the app. Keep the checkout at the same path
on both Macs, or pass `--remote-checkout` with the build Mac's path.

On the build Mac, raise the build number for each test build, then build and
package the app.

```sh
desktop/scripts/build-app.sh --configuration Release
desktop/scripts/package-release.sh --dmg
```

On the testing Mac, enable local updates once, then run this command from its
checkout. Replace `build-mac` with the SSH host alias of the build Mac.

```sh
python3 desktop/scripts/remote_release.py build-mac
```

The command copies the build Mac's newest release over SSH. It verifies
`SHA256SUMS`, the bundle and its build receipt, signs Sparkle.framework and its
helpers, the agent helper and the app inside-out with your Apple Development
identity, checks every signature, and queues the release. Quit LCP Desktop
to install it. The output shows the source revision and whether the build had
uncommitted changes. Use `--release` with an absolute path to import a
different release directory. The testing Mac keeps its copy in
`desktop/build/releases/<release>-from-<host>`.

To test the update scripts, run this command on either Mac.

```sh
python3 -B -m unittest discover -s desktop/Tests/Updates -p 'test_*.py'
```

Personal builds use ad-hoc signing by default. For distribution to other Macs through
Gatekeeper, use a **Developer ID Application** signing identity with its private
key in the build Mac's Keychain and configure a Keychain profile with
`xcrun notarytool store-credentials`. The following opt-in command submits the
app and disk image to Apple's notary service and staples the resulting tickets.

```sh
desktop/scripts/package-release.sh --dmg \
  --app 'desktop/build/Release/LCP Desktop.app' \
  --output-directory desktop/build/releases/notarized \
  --sign-identity 'Developer ID Application: Your Name (TEAMID)' \
  --notary-profile 'lcp-notary'
```

## Recovery and release checks

If startup reports a storage error, preserve the profile, select or restore a
verified backup into a fresh profile, and retain the original for diagnosis.
Keep payloads that may be pinned by a saved citation. A missing source
must appear as unavailable rather than opening a different revision. Restore
before switching back to an older app; there is no destructive downgrade path.

For a release, run these manual checks in a test library on an Apple Silicon Mac.

1. Create fictional classes and materials offline; quit/reopen, search and open
   exact citations; export and restore into a clean profile.
2. Complete one compatible external-agent query and open its returned citation;
   revoke the grant and confirm further requests fail.
3. Review a proposed study log, accept one and reject another; retry acceptance
   without duplicating the entry; confirm stale edits require review.
4. Exercise stale/partial/corrupt feed behavior and revision-pinned citations.
5. After safe recorder migration, manually verify microphone permission, both
   lease-aware launch orders, stop/finalization, login relaunch and cold rollback
   using synthetic audio and isolated test destinations.
6. Check keyboard navigation, focus, readable labels and VoiceOver in the native window.

## Third-party software

LCP Desktop bundles the following open-source software:

- **Sparkle 2.10.1** (over-the-air updates), © Andy Matuschak, the Sparkle Project and contributors,
  MIT licence: <https://github.com/sparkle-project/Sparkle/blob/2.10.1/LICENSE>. Pinned exactly in
  `Package.swift` and `LCPDesktop.xcodeproj`.
- **MathJax 3.2.2** (TeX math in notes, chat, plans and PDF export, with the mhchem extension),
  © The MathJax Consortium, Apache License 2.0. The app ships one script,
  `Sources/LCPDesktop/Resources/MathJax/mathjax-lcp.js`, built from `mathjax-full` 3.2.2 with
  esbuild 0.24.2 by `desktop/scripts/mathjax/build.sh` (the entry point and pinned versions are in
  that folder), and its licence, `MathJax-LICENSE.txt`, next to it in the app's resources. It runs in
  JavaScriptCore inside LCP, offline; MathJax's TeX fonts are compiled into the script.
  Build 129 replaced SwiftMath with MathJax.

The MIT licence text: Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in the Software without
restriction, including without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following conditions: The above copyright notice and
this permission notice shall be included in all copies or substantial portions of the Software. THE
SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT
LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
