import AVFoundation
import CryptoKit
import XCTest
@testable import LCPClient
import LCPContextCore
@testable import LCPContextServices
@testable import LCPDesktop

/// Recorders left running into the next class often have sound right to the end (room noise or
/// another lecture), so the silence detector reports a clear end and trims nothing. The choice
/// to send less depends on the length that would actually be sent. Synthetic audio only.
@MainActor
final class SendCapTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func makeModel(sessionDetails: String?) throws -> (WorkspaceModel, ClassEnrollment) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-cap-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let course = ClassEnrollment(courseCode: "FICT 46", title: "Fictional Structures", sessionDetails: sessionDetails)
        model.mutate { $0.classes = [course] }
        return (model, course)
    }

    /// Speech-like bursts with an optional quiet gap; written at a low rate to keep the file small.
    private func addRecording(_ model: WorkspaceModel, course: ClassEnrollment,
                              _ segments: [(seconds: Int, speech: Bool)]) throws -> LectureRecording {
        let folder = model.rootURL.appendingPathComponent("Recordings/\(course.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("FICT-46_2026-11-19_1529.caf")
        let rate = 8_000.0
        do {
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                                           AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            // One minute of each kind, computed once and written repeatedly.
            let frames = AVAudioFrameCount(rate * 60)
            var generator = SystemRandomNumberGenerator()
            func minute(speech: Bool) -> AVAudioPCMBuffer {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
                buffer.frameLength = frames
                let samples = buffer.floatChannelData![0]
                for index in 0..<Int(frames) {
                    let t = Double(index) / rate
                    let on = speech && t.truncatingRemainder(dividingBy: 0.37) < 0.25
                    samples[index] = (on ? Float(0.3 * sin(2 * .pi * 220 * t)) : 0)
                        + (speech ? 0.01 : 0.0005) * Float.random(in: -1...1, using: &generator)
                }
                return buffer
            }
            let speech = minute(speech: true), quiet = minute(speech: false)
            for segment in segments {
                precondition(segment.seconds % 60 == 0)
                for _ in 0..<(segment.seconds / 60) { try file.write(from: segment.speech ? speech : quiet) }
            }
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let recording = LectureRecording(classID: course.id, filename: url.lastPathComponent, sizeBytes: UInt64(data.count),
                                         sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                                         capturedAt: Date(), status: LectureStatusFacts(finalizedLocally: "yes"), localAudioPath: url.path)
        model.mutate { $0.recordings.append(recording) }
        return recording
    }

    /// 5 hours: class, a quiet break, then sound right to the end of the file.
    private let leftRunning: [(seconds: Int, speech: Bool)] = [(7_200, true), (1_200, false), (9_600, true)]

    func testAFiveHourRecordingWithSoundToTheEndOffersTheManualLimit() async throws {
        let (model, course) = try makeModel(sessionDetails: nil)
        let recording = try addRecording(model, course: course, leftRunning)
        await model.measureTranscriptionPlan(recording)
        let plan = try XCTUnwrap(model.transcriptionPlans[recording.id])
        XCTAssertTrue(plan.foundEnd, "The detector finds sound right to the end")
        XCTAssertNil(plan.trimEnd)
        XCTAssertEqual(plan.sendDuration, 18_000, accuracy: 2)

        let offer = try XCTUnwrap(model.longRecordingOffer(recording.id))
        XCTAssertNil(offer.classEnd)
        XCTAssertEqual(model.sendChoice(recording.id), .firstMinutes(90))
        XCTAssertEqual(model.sendLimit(recording.id), 90 * 60)
        XCTAssertEqual(model.plannedSendDuration(recording.id), 90 * 60)
        XCTAssertTrue(try XCTUnwrap(model.sendPlanText(recording.id)).contains("sends the first 1 h 30 min"))
        model.setSendChoice(.all, for: recording.id)
        XCTAssertNil(model.sendLimit(recording.id), "Send all of it is still available")
    }

    func testTheSameRecordingWithAScheduleDefaultsToTheClassEnd() async throws {
        let (model, course) = try makeModel(sessionDetails: "TuTh 3:30–4:50 PM")
        let recording = try addRecording(model, course: course, leftRunning)
        await model.measureTranscriptionPlan(recording)
        XCTAssertTrue(try XCTUnwrap(model.transcriptionPlans[recording.id]).foundEnd)
        XCTAssertEqual(try XCTUnwrap(model.longRecordingOffer(recording.id)?.classEnd), 90 * 60)
        XCTAssertEqual(model.sendChoice(recording.id), .classEnd)
        XCTAssertEqual(model.sendLimit(recording.id), 90 * 60)
        XCTAssertTrue(try XCTUnwrap(model.sendPlanText(recording.id)).contains("up to the class's end time"))
    }

    func testANormalLectureIsNotCappedByDefaultButCanBeByHand() async throws {
        let (model, course) = try makeModel(sessionDetails: nil)
        let recording = try addRecording(model, course: course, [(4_200, true)])
        await model.measureTranscriptionPlan(recording)
        XCTAssertNil(model.longRecordingOffer(recording.id))
        XCTAssertNil(model.sendLimit(recording.id))
        XCTAssertEqual(try XCTUnwrap(model.plannedSendDuration(recording.id)), 4_200, accuracy: 2)
        XCTAssertTrue(try XCTUnwrap(model.sendPlanText(recording.id)).contains("sends all of it"))

        model.setSendChoice(.classEnd, for: recording.id)
        XCTAssertNil(model.sendLimit(recording.id), "No class end time without a schedule")
        model.setSendChoice(.firstMinutes(30), for: recording.id)
        XCTAssertEqual(model.sendChoice(recording.id), .firstMinutes(30))
        XCTAssertEqual(model.sendLimit(recording.id), 30 * 60)
        XCTAssertEqual(model.plannedSendDuration(recording.id), 30 * 60)
        XCTAssertTrue(try XCTUnwrap(model.sendPlanText(recording.id)).contains("sends the first 30 min"))
        model.setSendChoice(.all, for: recording.id)
        XCTAssertNil(model.sendLimit(recording.id))
    }

    func testAManualCapReachesTheTranscriptionPath() async throws {
        let (model, course) = try makeModel(sessionDetails: "TuTh 3:30–4:50 PM")
        let recording = try addRecording(model, course: course, [(1_500, true)])
        await model.measureTranscriptionPlan(recording)
        XCTAssertNil(model.longRecordingOffer(recording.id))
        model.setSendChoice(.classEnd, for: recording.id)
        XCTAssertEqual(model.sendLimit(recording.id), nil, "The class end (90 min) is past this 25-min file: nothing to cut")
        model.setSendChoice(.firstMinutes(10), for: recording.id)
        XCTAssertEqual(model.sendLimit(recording.id), 600)
    }
}
