# LCP Desktop quick start

LCP Desktop keeps readings, slides, notes, and lecture references together for each class. You can set up your first class and search a reading entirely offline.

## Install LCP on your Mac

You’ll need an Apple Silicon Mac (M-series) running macOS 14 or later. Download the arm64 disk image (`.dmg`) from the project’s releases. Open it, drag **LCP Desktop** into **Applications**, eject the image, then open **LCP Desktop** from Applications. [LCP releases](https://github.com/FakeZhiyuanLi/LCP/releases)

The preview has an ad-hoc signature and has not been notarized by Apple. If Gatekeeper blocks the first launch and you trust this download, follow Apple’s **Open Anyway** instructions in **System Settings → Privacy & Security**. [Apple’s guide to opening apps you trust](https://support.apple.com/en-us/102445)

**Updating LCP.** Save your work, finish any recording, and quit LCP. Drag the newer app into the same Applications folder and choose **Replace**. Your class library lives in your user account.

## Set up your first class

1. **Create the class.** On **Home**, choose **New Class…**, enter a **Class Name** such as *Data Structures*, and choose **Save**. Use **Optional details** to add a term or course code now, or add them later from the class’s **⋯** (Class actions) menu → **Edit Class…**.
2. **Add one reading.** Open the class and choose **Materials → Add → Import Files…**. Pick a syllabus or reading with selectable text, such as a PDF or a plain-text file.
3. **Find a passage.** In the class’s search field (⌘F), enter a distinctive word from the reading and choose **Open Exact Source** on a result. Press Escape to return to the tab you were on. When you see the matching passage, choose **Retain Citation** to keep that version for later.

**Class folders in Google Drive.** Saving a new class also asks LCP to find or create its folder under **School Lectures**. LCP uses the course code when you enter one, or the class name otherwise. Open **Materials** to see the status or open the folder. You can save classes offline and LCP will retry. For a class you created before this feature, choose **Materials → Set Up Google Drive Folder**.

## Connect other sources when you need them

Open **Connections** in the sidebar to set up a university account. Choose **Manage → Check Connection** to test saved access. To import a source, open its destination class and choose **Materials → University Services**.

- **UCI Canvas.** If your account allows personal tokens, create one in **Account → Settings → Approved Integrations**. In **Connections**, choose **Set Up** beside **UCI Canvas**, enter the token, and choose **Connect to Canvas**. [Canvas token documentation](https://canvas.eee.uci.edu/doc/api/file.oauth.html)
- **Google Drive, Gmail, or Calendar.** This release needs a Google Cloud **Desktop app** OAuth client. Enable the API for your chosen service and add your account as a test user if the client is in testing. In LCP, choose **Choose Google Client JSON…**, then **Sign In with Google** for each service you want to use. [Google desktop client setup](https://developers.google.com/identity/protocols/oauth2/native-app)
- **Enable Drive folder creation.** If you previously connected Drive for reading, open **Connections → Google Drive → Manage… → Enable Folder Creation…** and approve access in Google. Existing matching folders can be linked with read access.
- **Gradescope.** Under **Gradescope & UCI → Gradescope**, save the assignment link or import a submission PDF you downloaded from Gradescope.

**To share with an agent**, open the class’s **⋯** (Class actions) menu → **Export Class Context…**, choose the materials to share, and review the exported `context.md` before attaching it in your agent’s chat. Try asking “What does the syllabus say about late work? Cite the passage.”

**To record a lecture**, open the class’s **Lectures** tab and choose **Record** (or choose **Record** in the window toolbar and pick the class; **More Recording Options…** opens the Recording Options sheet with the destination, microphone and mic test). Allow microphone access when prompted. Every class has an **On this Mac** destination. Choose **Stop and Finalize** to save the audio under that class’s **Lectures** tab. For server transcription, select a synced recording destination and save its mapping before recording.

**To transcribe a recording**, open **Connections → ElevenLabs → Set Up…**, paste your ElevenLabs API key, and choose **Test and Save Key**. In the class’s **Lectures** tab, select a recording and choose **Transcribe Locally**, or choose **Transcribe Missing…** to transcribe every lecture that has audio but no transcript, one at a time. ElevenLabs processes the audio using your account and may charge for the transcription. LCP saves each transcript in your class library. Audio goes to ElevenLabs only when you start a transcription or turn on **Transcribe with ElevenLabs after saving** when you save a recording (it’s off until you turn it on). If a recording ran on long after class, LCP sends only the part with sound plus two minutes; the original audio never changes.

If an earlier transcription failed to save, select its recording and choose **Recover Existing Transcript…**. Enter the matching ElevenLabs transcription ID or import its JSON export. **Recover Saved Response** retries a response already on this Mac. Both recovery paths avoid another audio upload. LCP labels text that lacks reliable timestamps as a whole-recording transcript.

**To back up your work**, open **Settings → General → Back Up Library…** and choose a new folder.
