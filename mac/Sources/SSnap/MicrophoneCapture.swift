import AppKit
import AVFoundation

/// Records a microphone into a recording. AVCaptureSession rather than ScreenCaptureKit, which has it only from macOS 15.
final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// Stored in settings instead of a device ID.
    static let off = ""
    static let systemDefault = "default"

    private let session = AVCaptureSession()
    private let writer: RecordingWriter

    static var devices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }

    /// Choices for a menu: the stored value and the name to show.
    static var choices: [(id: String, title: String)] {
        [(off, "No microphone"), (systemDefault, "Default microphone")] + devices.map { ($0.uniqueID, $0.localizedName) }
    }

    /// nil when recording without a microphone. A device that is gone is replaced by the default one.
    static func device(for id: String) -> AVCaptureDevice? {
        guard id != off, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return nil }
        return (id == systemDefault ? nil : AVCaptureDevice(uniqueID: id)) ?? .default(for: .audio)
    }

    enum Access { case granted, withoutMicrophone, cancelled }

    /// Asks macOS for the microphone the first time. If it was denied, asks the user how to go on.
    @MainActor
    static func requestAccess() async -> Access {
        if await AVCaptureDevice.requestAccess(for: .audio) { return .granted }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "SSnap has no access to the microphone"
        alert.informativeText = "To record your voice, turn on SSnap in System Settings → Privacy & Security → Microphone."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Record Without Microphone")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
            return .cancelled
        case .alertSecondButtonReturn:
            return .withoutMicrophone
        default:
            return .cancelled
        }
    }

    init(device: AVCaptureDevice, writer: RecordingWriter) throws {
        self.writer = writer
        super.init()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioMixer.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ]
        output.setSampleBufferDelegate(self, queue: writer.queue)
        guard session.canAddInput(input), session.canAddOutput(output) else { throw CocoaError(.featureUnsupported) }
        session.addInput(input)
        session.addOutput(output)
        // Starting takes a moment, and the video must not wait for it.
        DispatchQueue.global(qos: .userInitiated).async { [session] in session.startRunning() }
    }

    func stop() {
        DispatchQueue.global(qos: .userInitiated).async { [session] in session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        var time = sampleBuffer.presentationTimeStamp
        if let clock = session.synchronizationClock { time = CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock()) }
        writer.addSound(sampleBuffer, from: .microphone, at: time)
    }
}
