# LCP Desktop

LCP keeps a university class’s readings, lecture recordings, coursework, and notes together on your Mac. Search a passage and cite the exact revision you read, plan your week with an AI model you choose, or share selected material with an agent. You can create a class, record a lecture, and search imported readings offline.

## Install on a Mac

LCP runs on **Apple Silicon with macOS 14 or later**. Download the disk image, open it, and drag **LCP Desktop** into **Applications**. The app is signed but not notarized by Apple, so macOS may ask you to approve the first launch in **System Settings → Privacy & Security**. The release page includes a SHA-256 checksum. [Download LCP Desktop](https://lcp.betanine.dev/) · [GitHub releases](https://github.com/FakeZhiyuanLi/LCP/releases) · [Apple’s guide to opening apps you trust](https://support.apple.com/en-us/102445)

After the first install, LCP updates itself. Choose **LCP Desktop → Check for Updates…**, read the release notes, and choose **Install Update**. Every update is checked against LCP’s signing key before it is installed, and updates wait while a lecture is recording. To try new builds before everyone else, turn on **Receive test builds** in **Settings → General → Updates**.

On **Home**, choose **New Class…** and enter a name. Open the class and choose **Materials → Add → Import Files…** to add your first reading. Choose **Record** in the toolbar (or on the class’s **Lectures** tab), pick the class and choose **Record**. When you stop, LCP asks before saving the audio under that class’s **Lectures** tab. [Quick start](desktop/GETTING-STARTED.md)

## What you can do

New features reach test builds before the next release, so turn on **Receive test builds** to try them now.

- **Organize your classes.** Each class gets its own colour, used across Home, the sidebar, the Planner and Chat. Change it in **Edit Class…** or from the class’s right-click menu (**Colour**). Drag classes in the sidebar to put them in your own order, or use **Move Up** and **Move Down** (⌥⌘↑ and ⌥⌘↓). Click a term heading to fold its classes.
- **Keep every revision.** Materials, transcripts and notes are never overwritten. A citation always opens the exact version you read, even after a newer one arrives.
- **Record and transcribe lectures.** Recordings stay on your Mac unless you choose a synced destination. With your own ElevenLabs key, LCP transcribes a lecture into sentence sections with their times, and only sends audio when you ask it to.
- **Plan your study time.** The **Planner** sends a snapshot of the classes you select to the AI model you choose and returns a short plan. Each step shows its source, due date, time estimate and a “done when” check, with a timeline of deadlines. You review a plan before saving it to the class’s notes. Nothing in Canvas or your class records changes.
- **Chat about a class.** Each class has a chat grounded in its own materials, coursework, notes and transcripts, and **Chat** in the sidebar covers all your active classes. Every answer lists the sources it used. Attach files by dragging them in, and save chats to come back to later.
- **Take notes.** Each class’s **Notes** tab is a full-page editor with Notion-style blocks. Type **/** for headings, lists, to-dos, callouts, toggles, tables and code, or use Markdown shortcuts. Write math in LaTeX (`$…$` in a sentence, `$$…$$` on its own line) and it renders as you type, in notes, chat answers and plans. Type **@** to cite a class material, lecture moment or Canvas item. Notes save as you type, keep a history of revisions, and export to PDF.
- **Make it yours.** Choose **Light**, **Dark** or **Match System** in **Settings → General → Appearance**. LCP supports VoiceOver and the system’s **Increase Contrast** setting. Click anywhere on a section row, such as **How it works**, to open or close it.

## Connect your class materials

- **UCI Canvas** imports course materials through the Canvas API and can refresh them on a schedule. Open a class's University Services view, select its Canvas course, and leave **Automatically import new Canvas updates** on to subscribe the class. Only explicitly subscribed classes receive future Canvas updates. Review imported assignments and deadline changes before adding them to your coursework.
- **Google Drive, Gmail, and Calendar** use Google OAuth credentials you configure in **Connections**. Drive can link a new class to a matching folder under **School Lectures**, or create one when you grant folder creation. Choose individual files, messages, or events to import.
- **Gradescope, Piazza, Zoom, and the UCI Registrar** support saved links, downloaded Gradescope PDFs, or public course schedules, depending on the service.
- **Agents** can read selected classes or materials through the bundled local MCP helper. The Codex CLI connection has been tested with fictional sources. For a chat client that accepts files, export the class context and attach the reviewed Markdown. [Connection and agent setup](desktop/README.md)
- **BYOK providers** can be added from **Connections → Agents** for an OpenAI-compatible Responses API. Keys stay in the Mac Keychain and the provider test sends no class context. The Planner and Chat use the provider you choose.

## Build from source

On an Apple Silicon Mac with Xcode installed, run these commands from the repository root.

```sh
swift test --package-path client --jobs 2
swift test --package-path desktop --jobs 2
desktop/scripts/build-app.sh --configuration Release
open 'desktop/build/Release/LCP Desktop.app'
```

The app includes its local agent helper and uses Swift packages in this checkout. For a disk image or Developer ID packaging, see the [release instructions](desktop/README.md#package-a-mac-release).

## Optional lecture processing

Local recordings work with the desktop app alone. For transcription and Drive publication, the repository includes a separate Python worker for a self-hosted Linux system. Choose a transcription backend and configure a synced destination before sending audio. Using a hosted provider can incur charges. The desktop can import eligible transcripts from a one-way feed. [Worker setup](server/README.md) · [Desktop feed exporter](server/desktop_exporter/README.md) · [Capture migration](docs/capture-migration.md)

## License

LCP is distributed under the [MIT License](LICENSE).
