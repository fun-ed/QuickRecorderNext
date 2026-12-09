import AppKit
import AVFoundation

final class MicrophoneRecorder: NSObject, AVAudioRecorderDelegate {
    static let shared = MicrophoneRecorder()

    private var recorder: AVAudioRecorder?
    private var format: AudioFormat = .aac
    private var preventsSleep = false
    private var isRequestingPermission = false
    private var pausedDuration: TimeInterval?
    private(set) var isFinishing = false
    var onFinished: (() -> Void)?

    var recordedDuration: TimeInterval { pausedDuration ?? recorder?.currentTime ?? 0 }

    @MainActor
    func start(format: AudioFormat) async {
        guard !SCContext.isRecording, !isRequestingPermission else { return }
        isRequestingPermission = true
        defer { isRequestingPermission = false }
        let allowed = await AVCaptureDevice.requestAccess(for: .audio)
        guard !SCContext.isRecording else { return }
        guard allowed else {
            showError("Microphone access is denied. Allow microphone access in System Settings.".local)
            return
        }
        guard AVCaptureDevice.default(for: .audio) != nil else {
            showError("Selected microphone is unavailable.".local)
            return
        }

        let base = URL(fileURLWithPath: SCContext.getFilePath())
        var source = base.appendingPathExtension("m4a")
        if fd.fileExists(atPath: source.path) ||
            (format == .mp3 && fd.fileExists(atPath: base.appendingPathExtension("mp3").path)) {
            source = base.deletingLastPathComponent()
                .appendingPathComponent("\(base.lastPathComponent) \(UUID().uuidString)").appendingPathExtension("m4a")
        }
        do {
            try fd.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            let recorder = try AVAudioRecorder(url: source, settings: SCContext.updateAudioSettings(format: format.rawValue))
            guard recorder.record() else {
                _ = recorder.deleteRecording()
                showError("No audio recorded.".local)
                return
            }
            recorder.delegate = self
            self.recorder = recorder
            self.format = format
        } catch {
            showError(error.localizedDescription)
            return
        }

        SCContext.streamType = .microphone
        SCContext.autoStop = 0
        SCContext.isPaused = false
        PopoverState.shared.isPaused = false
        PopoverState.shared.isShowing = false
        closeMainWindow()
        updateStatusBar()
        preventsSleep = ud.bool(forKey: "preventSleep")
        if preventsSleep { SleepPreventer.shared.preventSleep(reason: "Microphone recording in progress") }
    }

    func pauseOrResume() {
        guard let recorder, !isFinishing else { return }
        if recorder.isRecording {
            pausedDuration = recorder.currentTime
            recorder.pause()
            PopoverState.shared.isPaused = true
        } else if recorder.record() {
            pausedDuration = nil
            PopoverState.shared.isPaused = false
        } else {
            stop()
        }
    }

    func stop() {
        guard let recorder, !isFinishing else { return }
        isFinishing = true
        recorder.delegate = nil
        recorder.stop()
        finish(recorder, successfully: true)
    }

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        finish(recorder, successfully: flag)
    }

    private func finish(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            guard self.recorder === recorder else { return }
            isFinishing = true
            self.recorder = nil
            defer { reset() }

            let source = recorder.url
            guard flag, let audio = try? AVAudioFile(forReading: source), audio.length > 0 else {
                showError("No audio recorded.".local, file: source)
                return
            }

            var result = source
            if format == .mp3 {
                let destination = source.deletingPathExtension().appendingPathExtension("mp3")
                let temporary = source.deletingLastPathComponent()
                    .appendingPathComponent(".\(UUID().uuidString).mp3")
                do {
                    try await SCContext.m4a2mp3(inputUrl: source, outputUrl: temporary)
                    try fd.moveItem(at: temporary, to: destination)
                    try? fd.removeItem(at: source)
                    result = destination
                } catch {
                    try? fd.removeItem(at: temporary)
                    showError(error.localizedDescription, file: source)
                    return
                }
            }

            if ud.bool(forKey: "showPreview") {
                SCContext.showPreview(path: result.path, image: NSImage(named: "audioIcon"))
            } else {
                SCContext.showNotification(title: "Recording Completed".local,
                                           body: String(format: "File saved to: %@".local, result.path),
                                           id: "quickrecorder.completed.\(UUID().uuidString)")
            }
        }
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        Task { @MainActor in
            guard self.recorder === recorder else { return }
            isFinishing = true
            self.recorder = nil
            recorder.stop()
            showError(error?.localizedDescription ?? "No audio recorded.".local, file: recorder.url)
            reset()
        }
    }

    private func reset() {
        if preventsSleep { SleepPreventer.shared.allowSleep() }
        SCContext.streamType = nil
        PopoverState.shared.isPaused = false
        controlPanel.close()
        pausedDuration = nil
        isFinishing = false
        updateStatusBar()
        let completion = onFinished
        onFinished = nil
        completion?()
    }

    private func showError(_ message: String, file: URL? = nil) {
        let detail = file.flatMap { fd.fileExists(atPath: $0.path) ? $0 : nil }.map {
            message + "\n" + String(format: "File saved to: %@".local, $0.path)
        } ?? message
        _ = createAlert(title: "Failed to Record", message: detail, button1: "OK").runModal()
    }
}
