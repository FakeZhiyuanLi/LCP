import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
import LCPContextCore
@testable import LCPContextServices

/// Build 131: media in notes — the Markdown forms, retention by revisions, backups, LCP Sync, the
/// agent bridge and import. Fictional, generated media only.
@MainActor
final class NoteMediaTests: XCTestCase {
    private var roots: [URL] = []
    override func tearDown() { roots.forEach { try? FileManager.default.removeItem(at: $0) }; roots = []; super.tearDown() }

    private func library() throws -> (ContextRepository, UUID, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-media-tests-\(UUID())")
        roots.append(root)
        let repository = try ContextRepository(rootURL: root.appendingPathComponent("library"))
        let term = AcademicTerm(name: "Fictional autumn")
        let enrollment = ClassEnrollment(termID: term.id, courseCode: "PHY 1", title: "Fictional Waves")
        try repository.update { $0.terms.append(term); $0.classes.append(enrollment) }
        return (repository, enrollment.id, root)
    }

    /// A small generated PNG, optionally with GPS metadata (as JPEG, which carries EXIF GPS).
    static func image(width: Int = 40, height: Int = 20, jpegWithLocation: Bool = false) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!
        let out = NSMutableData()
        let type = jpegWithLocation ? UTType.jpeg : UTType.png
        let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
        var properties: [CFString: Any] = [:]
        if jpegWithLocation {
            properties[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: 33.64, kCGImagePropertyGPSLatitudeRef: "N",
                                                        kCGImagePropertyGPSLongitude: 117.84, kCGImagePropertyGPSLongitudeRef: "W"]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        CGImageDestinationFinalize(destination)
        return out as Data
    }

    private func note(_ repository: ContextRepository, classID: UUID, body: String) throws -> ActivityEntry {
        let entry = ActivityEntry(classID: classID, title: "Fictional media note", body: body)
        try repository.update { $0.activities.append(entry) }
        return repository.state.activities.first { $0.id == entry.id }!
    }

    // MARK: Markdown forms

    func testEveryMediaFormRoundTripsByteForByte() {
        let sha = String(repeating: "ab", count: 32)
        let lines = [
            "![A fictional wave tank](lcp-asset:\(sha)?name=wave%20tank.jpg&type=image/jpeg&size=48213&width=320)",
            "![](lcp-asset:\(sha)?name=tone.m4a&type=audio/mp4&size=1200)",
            "![Ripples](lcp-asset:\(sha)?name=ripples.mov&type=video/quicktime&size=90000)",
            "[Lab handout.pdf](lcp-asset:\(sha)?name=Lab%20handout.pdf&type=application/pdf&size=90210)",
            "[data.csv](lcp-asset:\(sha)?name=data.csv&type=text/csv&size=12)",
            "[Lecture: Fictional Waves, Dec 2](lcp://recording/7D1D3E7A-6A0E-4C55-9A56-0C1A2B3C4D5E)",
        ]
        for line in lines {
            let block = NoteMedia.block(line: line)
            XCTAssertNotNil(block, line)
            XCTAssertEqual(block.map(NoteMedia.markdown), line, "Byte for byte")
        }
        guard case .embed(let asset, let caption)? = NoteMedia.block(line: lines[0]) else { return XCTFail() }
        XCTAssertEqual(asset.name, "wave tank.jpg")
        XCTAssertEqual(asset.width, 320)
        XCTAssertEqual(caption, "A fictional wave tank")
        // A name with link-breaking characters is encoded and decodes back.
        let tricky = NoteAsset(sha256: sha, name: "a (b) & c=d]?.png", mediaType: "image/png", byteCount: 5)
        let markdown = NoteMedia.markdown(.embed(tricky, caption: "x"))
        XCTAssertEqual(NoteMedia.block(line: markdown), .embed(tricky, caption: "x"))
        // Bookmarks: header, description and icon.
        let icon = NoteAsset(sha256: sha, name: "favicon.png", mediaType: "image/png", byteCount: 90)
        let bookmark = NoteBookmark(title: "Fictional Wave Society", url: "https://example.org/waves", description: "Standing waves, explained.", icon: icon)
        let block = bookmark.markdown.components(separatedBy: "\n")
        XCTAssertEqual(block, ["> [!BOOKMARK] [Fictional Wave Society](https://example.org/waves)", "> Standing waves, explained.", "> ![](\(icon.url))"])
        XCTAssertEqual(NoteMedia.block(line: block[0], following: Array(block.dropFirst())), .bookmark(bookmark))
        // Plain Markdown elsewhere: the image's caption, the link's label.
        XCTAssertEqual(NoteInline.plainText("[Lab handout.pdf](lcp-asset:\(sha)?name=x)"), "Lab handout.pdf")
        // An ordinary image or link isn't media.
        XCTAssertNil(NoteMedia.block(line: "![x](https://example.org/a.png)"))
        XCTAssertNil(NoteMedia.block(line: "Text and [a link](lcp-asset:\(sha)) in a sentence"))
    }

    func testResizeWidthAndCaptionAreStoredInTheLink() {
        let asset = NoteAsset(sha256: String(repeating: "c", count: 64), name: "tank.png", mediaType: "image/png", byteCount: 10)
        let resized = NoteMedia.setWidth(280, of: .embed(asset, caption: ""))
        let captioned = NoteMedia.setCaption("Fictional ripple tank", of: resized)
        let line = NoteMedia.markdown(captioned)
        XCTAssertTrue(line.hasPrefix("![Fictional ripple tank]("))
        XCTAssertTrue(line.hasSuffix("&width=280)"))
        XCTAssertEqual(NoteMedia.block(line: line), captioned)
        XCTAssertEqual(NoteMedia.markdown(NoteMedia.setWidth(nil, of: captioned)), "![Fictional ripple tank](\(asset.url))", "Back to column width")
    }

    func testTimestampsAndTheLectureTheyPlay() {
        let a = UUID(), b = UUID()
        let text = "Intro [0:05]\n[Lecture: A](lcp://recording/\(a.uuidString))\nAt [12:34] and [1:02:03].\n[Lecture: B](lcp://recording/\(b.uuidString))\nLater [3:00]; not [link](x) or [99:99]."
        let stamps = NoteMedia.timestamps(in: text)
        XCTAssertEqual(stamps.map(\.seconds), [5, 754, 3723, 180])
        XCTAssertEqual(NoteMedia.lecture(forTimestampAt: stamps[0].range.location, in: text), a, "Before any lecture: the first one")
        XCTAssertEqual(NoteMedia.lecture(forTimestampAt: stamps[1].range.location, in: text), a)
        XCTAssertEqual(NoteMedia.lecture(forTimestampAt: stamps[3].range.location, in: text), b, "The nearest lecture above")
        XCTAssertEqual(NoteMedia.timestampLabel(754), "12:34")
        XCTAssertEqual(NoteMedia.timestampLabel(3723), "1:02:03")
    }

    // MARK: Storage

    func testAssetsAreRetainedByEveryRevisionThatLinksThem() throws {
        let (repository, classID, _) = try library()
        let photo = try NoteAssetImport.store(try NoteAssetImport.prepare(Self.image(), name: "tank.png"), in: repository)
        let line = NoteMedia.markdown(.embed(photo, caption: "Fictional tank"))
        var entry = try note(repository, classID: classID, body: "Before\n\n" + line)
        let first = try XCTUnwrap(repository.state.activityRevisions.first { $0.id == entry.revisionID })
        XCTAssertEqual(first.assets?.map(\.sha256), [photo.sha256])
        XCTAssertEqual(first.assets?.first?.byteCount, photo.byteCount)
        XCTAssertEqual(entry.assets, first.assets)
        // A later revision without the image: the first still retains it.
        entry.body = "Before"
        let edited = entry
        try repository.update { state in state.activities[state.activities.firstIndex { $0.id == edited.id }!] = edited }
        let current = repository.state.activities.first { $0.id == entry.id }!
        XCTAssertNil(current.assets)
        XCTAssertEqual(repository.state.activityRevisions.first { $0.id == first.id }?.assets?.map(\.sha256), [photo.sha256])
        XCTAssertNoThrow(try repository.payloadData(first.assets![0]))
        // A link to bytes that aren't in the library is refused.
        let missing = NoteAsset(sha256: String(repeating: "e", count: 64), name: "gone.png", mediaType: "image/png")
        XCTAssertThrowsError(try note(repository, classID: classID, body: NoteMedia.markdown(.embed(missing, caption: ""))))
        // A revision can't drop an asset its body links.
        var tampered = repository.state
        tampered.activityRevisions[tampered.activityRevisions.firstIndex { $0.id == first.id }!].assets = nil
        XCTAssertThrowsError(try repository.update { $0 = tampered })
    }

    func testBackupAndRestoreCarryAssets() throws {
        let (repository, classID, root) = try library()
        let photo = try NoteAssetImport.store(try NoteAssetImport.prepare(Self.image(), name: "tank.png"), in: repository)
        let file = try NoteAssetImport.store(try NoteAssetImport.prepare(Data("fictional,data\n1,2\n".utf8), name: "data.csv"), in: repository)
        let body = NoteMedia.markdown(.embed(photo, caption: "")) + "\n" + NoteMedia.markdown(.file(file, label: "data.csv"))
        _ = try note(repository, classID: classID, body: body)
        let backup = root.appendingPathComponent("backup")
        try repository.exportBackup(to: backup)
        let manifest = try String(contentsOf: backup.appendingPathComponent("manifest.json"), encoding: .utf8)
        XCTAssertTrue(manifest.contains(photo.sha256) && manifest.contains(file.sha256), "Both assets are in the backup")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.appendingPathComponent("payloads/\(photo.sha256).blob").path))
        let restored = try ContextRepository(rootURL: root.appendingPathComponent("restored"))
        try restored.restoreBackup(from: backup)
        let revision = try XCTUnwrap(restored.state.activityRevisions.first { $0.body == body })
        XCTAssertEqual(Set(revision.assets?.map(\.sha256) ?? []), [photo.sha256, file.sha256])
        XCTAssertEqual(try restored.payloadData(revision.assets!.first { $0.sha256 == photo.sha256 }!), try repository.payloadData(revision.assets!.first { $0.sha256 == photo.sha256 }!))
        // A backup missing an asset's bytes is refused.
        let damaged = root.appendingPathComponent("damaged")
        try FileManager.default.copyItem(at: backup, to: damaged)
        try FileManager.default.removeItem(at: damaged.appendingPathComponent("payloads/\(photo.sha256).blob"))
        XCTAssertThrowsError(try ContextRepository(rootURL: root.appendingPathComponent("other")).restoreBackup(from: damaged))
    }

    func testLCPSyncCarriesNoNotesSoNoAssets() throws {
        let (repository, classID, _) = try library()
        let photo = try NoteAssetImport.store(try NoteAssetImport.prepare(Self.image(), name: "tank.png"), in: repository)
        _ = try note(repository, classID: classID, body: NoteMedia.markdown(.embed(photo, caption: "")))
        let projection = SyncProjection(state: repository.state)
        XCTAssertFalse(projection.payloads.contains { $0.sha256 == photo.sha256 })
        let encoded = String(decoding: try JSONEncoder().encode(projection), as: UTF8.self)
        XCTAssertFalse(encoded.contains(photo.sha256), "The Sync projection has no notes, so no asset links either")
        XCTAssertFalse(encoded.contains("Fictional media note"))
    }

    func testTheAgentBridgeSeesLinksButNotBytes() throws {
        let (repository, classID, root) = try library()
        let photo = try NoteAssetImport.store(try NoteAssetImport.prepare(Self.image(), name: "tank.png"), in: repository)
        let line = NoteMedia.markdown(.embed(photo, caption: "Fictional standing wave photo"))
        let entry = try note(repository, classID: classID, body: "Standing wave evidence\n\n" + line)
        let retrieval = RetrievalService(repository: repository)
        let page = try retrieval.search(ContextQuery(classIDs: [classID], text: "standing wave", limit: 10))
        let result = try XCTUnwrap(page.results.first { $0.citation.sourceID == entry.id })
        let passage = try retrieval.resolve(result.citation)
        XCTAssertTrue(passage.text.contains("lcp-asset:\(photo.sha256)"), "The Markdown link is visible")
        let bundle = root.appendingPathComponent("bundle")
        _ = try retrieval.buildContextBundle(classIDs: [classID], to: bundle)
        let files = try FileManager.default.subpathsOfDirectory(atPath: bundle.path)
        XCTAssertFalse(files.contains { $0.contains(photo.sha256) }, "No asset file in the bundle")
        let photoBytes = try repository.payloadData(PayloadReference(sha256: photo.sha256, byteCount: photo.byteCount!))
        for file in files {
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: bundle.appendingPathComponent(file).path, isDirectory: &isDirectory)
            guard !isDirectory.boolValue else { continue }
            XCTAssertNotEqual(try Data(contentsOf: bundle.appendingPathComponent(file)), photoBytes)
        }
    }

    // MARK: Import

    func testImportStripsLocationAndEnforcesTheCap() throws {
        let photo = Self.image(jpegWithLocation: true)
        XCTAssertTrue(NoteAssetImport.hasLocation(photo), "The generated photo has a location")
        let prepared = try NoteAssetImport.prepare(photo, name: "IMG_0001.jpg")
        XCTAssertTrue(prepared.removedLocation)
        XCTAssertFalse(NoteAssetImport.hasLocation(prepared.data))
        XCTAssertEqual(prepared.mediaType, "image/jpeg")
        XCTAssertEqual(prepared.pixelSize, CGSize(width: 40, height: 20))
        // No location: stored exactly as given.
        let png = Self.image()
        let plain = try NoteAssetImport.prepare(png, name: "chart.png")
        XCTAssertFalse(plain.removedLocation)
        XCTAssertEqual(plain.data, png)
        // Other files are stored as is; the cap is 32 MiB.
        XCTAssertEqual(try NoteAssetImport.prepare(Data("a,b".utf8), name: "x.csv").mediaType, "text/csv")
        let big = Data(count: NoteAssetImport.maximumBytes + 1)
        XCTAssertThrowsError(try NoteAssetImport.prepare(big, name: "huge.mov")) { error in
            XCTAssertEqual(error as? NoteAssetImport.Failure, .tooLarge(name: "huge.mov", bytes: NoteAssetImport.maximumBytes + 1))
            XCTAssertTrue(error.localizedDescription.contains("32 MB"))
        }
        XCTAssertThrowsError(try NoteAssetImport.prepare(Data(), name: "empty.png"))
        XCTAssertEqual(NoteAssetImport.cleanName("../../etc/pass:wd", fallback: "File"), "pass-wd")
    }
}
