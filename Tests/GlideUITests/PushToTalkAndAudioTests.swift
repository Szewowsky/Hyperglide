import AVFoundation
import XCTest
import GlideCore
import GlideTestSupport
@testable import Glide

@MainActor
final class PushToTalkAndAudioTests: XCTestCase {
    private func makePCMBuffer(amplitude: Float, durationSeconds: Double = 0.05) -> AVAudioPCMBuffer {
        let rate = 48_000.0
        let frames = Int(rate * durationSeconds)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let data = buffer.floatChannelData![0]
        for i in 0..<frames {
            let phase = 2 * Float.pi * 440 * Float(i) / Float(rate)
            data[i] = amplitude * sin(phase)
        }
        return buffer
    }

    func testSettingsDefaultToPushToTalkAndSystemMicrophone() {
        let suite = "app.glide.tests.ptt-\(UUID().uuidString)"
        let defaults = InMemoryDefaults(suiteName: suite)!
        defaults.set("pl-PL", forKey: "voiceLocale")
        defaults.set(true, forKey: "speakReplies")
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.pushToTalk)
        XCTAssertEqual(settings.voiceInputDeviceUID, "")
        XCTAssertEqual(settings.voiceInputDeviceName, "")
        XCTAssertEqual(settings.voiceLocale, "pl-PL")
        XCTAssertTrue(settings.speakReplies)
        XCTAssertEqual(settings.hotKey, .controlOptionSpace)

        settings.pushToTalk = false
        settings.voiceInputDeviceUID = "BuiltInMicrophoneDevice"
        settings.voiceInputDeviceName = "Mikrofon (MacBook Pro)"

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertFalse(reloaded.pushToTalk)
        XCTAssertEqual(reloaded.voiceInputDeviceUID, "BuiltInMicrophoneDevice")
        XCTAssertEqual(reloaded.voiceInputDeviceName, "Mikrofon (MacBook Pro)")
    }

    func testHotKeyPresetModifierFlagsMatchPresets() {
        XCTAssertEqual(HotKeyPreset.controlOptionSpace.cgModifierFlags, [.maskControl, .maskAlternate])
        XCTAssertEqual(HotKeyPreset.controlSpace.cgModifierFlags, .maskControl)
        XCTAssertEqual(HotKeyPreset.optionSpace.cgModifierFlags, .maskAlternate)
        XCTAssertEqual(HotKeyPreset.commandShiftSpace.cgModifierFlags, [.maskCommand, .maskShift])
    }

    func testSpeechAudioSinkFiltersSingleClickFromMeaningfulSpeech() {
        let sink = SpeechAudioSink(recorder: nil, levelHandler: { _ in })

        // Establish quiet noise floor first.
        sink.consume(makePCMBuffer(amplitude: 0.001, durationSeconds: 0.05))
        XCTAssertFalse(sink.hasMeaningfulSpeech)

        // Single brief loud click (one 50 ms window) is not enough.
        sink.consume(makePCMBuffer(amplitude: 0.5, durationSeconds: 0.05))
        XCTAssertFalse(sink.hasMeaningfulSpeech)

        // Two more voiced 50 ms windows cross the ~150 ms threshold.
        sink.consume(makePCMBuffer(amplitude: 0.5, durationSeconds: 0.10))
        XCTAssertTrue(sink.hasMeaningfulSpeech)
    }

    func testShortBuffersDoNotTurnAStartCueIntoAnUtterance() {
        let sink = SpeechAudioSink(recorder: nil, levelHandler: { _ in })
        sink.consume(makePCMBuffer(amplitude: 0.001))
        let cue = ZergCue.samples(for: .start)
        let buffer = makePCMBuffer(amplitude: 0, durationSeconds: Double(cue.count) / 48_000)
        cue.withUnsafeBufferPointer { source in
            buffer.floatChannelData![0].update(from: source.baseAddress!, count: source.count)
        }
        sink.consume(buffer)
        XCTAssertFalse(sink.hasMeaningfulSpeech)
        let short = SpeechAudioSink(recorder: nil, levelHandler: { _ in })
        short.consume(makePCMBuffer(amplitude: 0.001))
        for _ in 0..<7 { short.consume(makePCMBuffer(amplitude: 0.5, durationSeconds: 0.02)) }
        XCTAssertFalse(short.hasMeaningfulSpeech)
        short.consume(makePCMBuffer(amplitude: 0.5, durationSeconds: 0.02))
        XCTAssertTrue(short.hasMeaningfulSpeech)
    }

    func testAudioInputDevicesEnumerationIsReadOnlyAndConsistent() {
        let beforeDefault = AudioInputDevices.defaultInputDevice()?.uid
        let devices = AudioInputDevices.availableInputDevices()
        let afterDefault = AudioInputDevices.defaultInputDevice()?.uid

        XCTAssertEqual(beforeDefault, afterDefault)
        XCTAssertNil(AudioInputDevices.resolvedDeviceID(forUID: ""))
        XCTAssertNil(AudioInputDevices.resolvedDeviceID(forUID: "nonexistent-mic-\(UUID().uuidString)"))
        if let first = devices.first {
            XCTAssertEqual(AudioInputDevices.resolvedDeviceID(forUID: first.uid), first.deviceID)
        }
    }

    func testCommandPanelModelTranscribingSurfaceHandlesEmptyAndNonEmptyPreview() {
        let model = CommandPanelModel(modelID: "sonnet")
        XCTAssertEqual(model.surface, .resting)

        model.settlingTranscript = ""
        XCTAssertEqual(model.surface, .transcribing)

        model.settlingTranscript = "Otwórz Safari"
        XCTAssertEqual(model.surface, .transcribing)

        model.settlingTranscript = nil
        XCTAssertEqual(model.surface, .resting)
    }
}
