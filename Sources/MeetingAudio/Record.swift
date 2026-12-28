import AppKit
import Accelerate
import AVFoundation
import CoreGraphics
import CoreMedia
import ScreenCaptureKit
import Sparkle
import SwiftUI

struct AudioSource: Identifiable, Hashable {
    static let all = AudioSource(
        id: "all-system-audio",
        name: "All system audio",
        processID: nil
    )

    let id: String
    let name: String
    let processID: pid_t?
}

struct RecordedFile: Identifiable {
    let url: URL
    let transcriptURL: URL?
    let modifiedAt: Date
    let byteCount: Int

    var id: URL { url }

    var isRecoveryFile: Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".recording.mp4") || url.pathExtension.lowercased() == "mp4"
    }
}

func sidecarTranscriptURL(for audioURL: URL) -> URL {
    audioURL.deletingPathExtension().appendingPathExtension("txt")
}

private let transcribableAudioExtensions: Set<String> = [
    "m4a", "mp4", "mp3", "wav", "aiff", "aif", "flac"
]

enum RecorderError: LocalizedError {
    case microphoneDenied
    case systemAudioDenied
    case noDisplay
    case appNoLongerRunning(String)
    case insufficientDiskSpace
    case noAudioTrack
    case recordingWasFullyPaused
    case unexpectedAudioTrackCount(Int)
    case cannotCombineSegments(String)
    case emptyExport
    case captureSourcesTimedOut
    case recordingStartTimedOut
    case recordingStopTimedOut
    case recordingFinalizationTimedOut
    case captureStoppedUnexpectedly
    case cannotRelaunch(String)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Microphone access is required. Enable it in System Settings → Privacy & Security → Microphone."
        case .systemAudioDenied:
            return "System Audio Recording access is required. Allow it, then relaunch Record."
        case .noDisplay:
            return "No display is available for system-audio capture."
        case .appNoLongerRunning(let name):
            return "\(name) is no longer running. Refresh the app list and try again."
        case .insufficientDiskSpace:
            return "There is not enough free disk space to start recording."
        case .noAudioTrack:
            return "The recording contains no audio track."
        case .recordingWasFullyPaused:
            return "All of this recording was paused, so no audio was saved."
        case .unexpectedAudioTrackCount(let count):
            return "The recording contains \(count) audio tracks instead of one mixed track."
        case .cannotCombineSegments(let reason):
            return "macOS could not finish the audio file (\(reason))."
        case .emptyExport:
            return "macOS created an empty audio file."
        case .captureSourcesTimedOut:
            return "macOS did not respond while loading audio sources. Try again, or quit and reopen Record."
        case .recordingStartTimedOut:
            return "macOS did not start the recording in time."
        case .recordingStopTimedOut:
            return "macOS did not stop the recording in time. Press Stop again."
        case .recordingFinalizationTimedOut:
            return "macOS did not finish closing the recording in time. The recovery file was kept."
        case .captureStoppedUnexpectedly:
            return "macOS stopped the audio capture unexpectedly."
        case .cannotRelaunch(let reason):
            return reason
        }
    }
}

enum AppRelauncher {
    static let requestSystemAudioArgument = "--request-system-audio"
    static let permissionResetFailedArgument = "--permission-reset-failed"

    static func helperSpec(
        waitingForPID pid: pid_t,
        reopenAppPath: String,
        resetScreenCaptureBundleID: String?
    ) -> (executable: URL, arguments: [String]) {
        let script = """
        pid="$1"
        app="$2"
        reset_bundle_id="$3"
        req_arg="$4"
        fail_arg="$5"
        i=0
        while kill -0 "$pid" 2>/dev/null; do
            i=$((i + 1))
            if [ "$i" -ge 150 ]; then
                exit 1
            fi
            sleep 0.1
        done
        if [ -n "$reset_bundle_id" ]; then
            if /usr/bin/tccutil reset ScreenCapture "$reset_bundle_id" >/dev/null 2>&1; then
                exec /usr/bin/open "$app" --args "$req_arg"
            else
                exec /usr/bin/open "$app" --args "$fail_arg"
            fi
        else
            exec /usr/bin/open "$app"
        fi
        """
        return (
            URL(fileURLWithPath: "/bin/sh"),
            [
                "-c",
                script,
                "record-relaunch",
                String(pid),
                reopenAppPath,
                resetScreenCaptureBundleID ?? "",
                requestSystemAudioArgument,
                permissionResetFailedArgument
            ]
        )
    }

    static func launchHelper(
        waitingForPID pid: pid_t = ProcessInfo.processInfo.processIdentifier,
        reopenAppURL: URL = Bundle.main.bundleURL,
        resetScreenCaptureBundleID: String? = nil
    ) throws {
        guard reopenAppURL.pathExtension.lowercased() == "app",
              FileManager.default.fileExists(atPath: reopenAppURL.path) else {
            throw RecorderError.cannotRelaunch("Quit and reopen Record from Applications.")
        }
        if let resetBundleID = resetScreenCaptureBundleID, resetBundleID.isEmpty {
            throw RecorderError.cannotRelaunch("Could not identify Record to reset its permission.")
        }
        let spec = helperSpec(
            waitingForPID: pid,
            reopenAppPath: reopenAppURL.standardizedFileURL.path,
            resetScreenCaptureBundleID: resetScreenCaptureBundleID
        )
        let process = Process()
        process.executableURL = spec.executable
        process.arguments = spec.arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}

private final class OneShotContinuation<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        let waiter = continuation
        continuation = nil
        lock.unlock()
        waiter?.resume(with: result)
    }

    func resume(throwing error: Error) {
        resume(with: .failure(error))
    }
}

private final class AsyncTimeoutCancellationState<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var box: OneShotContinuation<T>?
    private var cancelled = false

    func attach(_ box: OneShotContinuation<T>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        self.box = box
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let box = self.box
        self.box = nil
        lock.unlock()
        box?.resume(throwing: CancellationError())
    }
}

enum AsyncTimeout {
    static func runCallback<T>(
        nanoseconds: UInt64,
        timeoutError: @autoclosure @escaping @Sendable () -> Error,
        start: (@escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try Task.checkCancellation()
        let state = AsyncTimeoutCancellationState<T>()
        var timeoutTask: Task<Void, Never>?
        defer { timeoutTask?.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let box = OneShotContinuation(continuation)
                guard state.attach(box) else {
                    box.resume(throwing: CancellationError())
                    return
                }
                timeoutTask = Task {
                    do {
                        try await Task.sleep(nanoseconds: nanoseconds)
                    } catch {
                        return
                    }
                    box.resume(throwing: timeoutError())
                }
                start { result in
                    box.resume(with: result)
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    static func run<T>(
        nanoseconds: UInt64,
        timeoutError: @autoclosure @escaping @Sendable () -> Error,
        operation: @escaping () async throws -> T
    ) async throws -> T {
        var operationTask: Task<Void, Never>?
        defer { operationTask?.cancel() }
        return try await runCallback(nanoseconds: nanoseconds, timeoutError: timeoutError()) { finish in
            operationTask = Task {
                do {
                    finish(.success(try await operation()))
                } catch {
                    finish(.failure(error))
                }
            }
        }
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
    }
}

enum AudioExporter {
    static func export(
        from inputURL: URL,
        excluding pausedRanges: [CMTimeRange] = [],
        to outputURL: URL
    ) async throws {
        let asset = AVURLAsset(url: inputURL)
        let track = try await audioTrack(in: asset)
        let trackTimeRange = try await track.load(.timeRange)
        let audioFormat = try await audioFormat(of: track)
        let composition = AVMutableComposition()
        guard let outputTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw RecorderError.cannotCombineSegments("could not create the audio track")
        }

        do {
            let ranges = includedRanges(
                duration: trackTimeRange.duration,
                excluding: pausedRanges
            )
            if ranges.isEmpty,
               !pausedRanges.isEmpty,
               trackTimeRange.duration.isNumeric,
               trackTimeRange.duration.seconds > 0 {
                throw RecorderError.recordingWasFullyPaused
            }
            var outputCursor = CMTime.zero
            for includedRange in ranges {
                let sourceRange = CMTimeRange(
                    start: CMTimeAdd(trackTimeRange.start, includedRange.start),
                    duration: includedRange.duration
                )
                try outputTrack.insertTimeRange(sourceRange, of: track, at: outputCursor)
                outputCursor = CMTimeAdd(outputCursor, sourceRange.duration)
            }
            guard CMTimeCompare(outputCursor, .zero) > 0 else {
                throw RecorderError.noAudioTrack
            }
            try await writeM4A(
                composition,
                track: outputTrack,
                sampleRate: audioFormat.sampleRate,
                channelCount: audioFormat.channelCount,
                to: outputURL
            )
            try await validateFile(at: outputURL)
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    private static func includedRanges(
        duration: CMTime,
        excluding pausedRanges: [CMTimeRange]
    ) -> [CMTimeRange] {
        guard duration.isNumeric, duration.seconds > 0 else { return [] }
        let total = duration.seconds
        let pauses = pausedRanges.compactMap { range -> Range<Double>? in
            guard range.start.isNumeric, range.end.isNumeric else { return nil }
            let start = max(0, range.start.seconds)
            let end = min(total, range.end.seconds)
            return start < end ? start..<end : nil
        }.sorted { $0.lowerBound < $1.lowerBound }

        var cursor = 0.0
        var included: [Range<Double>] = []
        for pause in pauses {
            if pause.lowerBound > cursor {
                included.append(cursor..<pause.lowerBound)
            }
            cursor = max(cursor, pause.upperBound)
        }
        if cursor < total {
            included.append(cursor..<total)
        }
        return included.map { range in
            CMTimeRange(
                start: CMTime(seconds: range.lowerBound, preferredTimescale: 48_000),
                end: CMTime(seconds: range.upperBound, preferredTimescale: 48_000)
            )
        }
    }

    private static func audioFormat(
        of track: AVAssetTrack
    ) async throws -> (sampleRate: Double, channelCount: Int) {
        let descriptions = try await track.load(.formatDescriptions)
        guard let description = descriptions.first,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
            throw RecorderError.cannotCombineSegments("could not read the audio format")
        }
        let format = stream.pointee
        guard format.mSampleRate > 0, format.mChannelsPerFrame > 0 else {
            throw RecorderError.cannotCombineSegments("the audio format is invalid")
        }
        return (format.mSampleRate, Int(format.mChannelsPerFrame))
    }

    private static func writeM4A(
        _ asset: AVAsset,
        track: AVAssetTrack,
        sampleRate: Double,
        channelCount: Int,
        to outputURL: URL
    ) async throws {
        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channelCount,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        )
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            throw RecorderError.cannotCombineSegments("could not decode the audio")
        }
        reader.add(readerOutput)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVEncoderBitRateKey: channelCount == 1 ? 96_000 : 128_000
        ]
        guard writer.canApply(outputSettings: outputSettings, forMediaType: .audio) else {
            throw RecorderError.cannotCombineSegments("the audio encoder is unavailable")
        }
        let writerInput = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: outputSettings
        )
        guard writer.canAdd(writerInput) else {
            throw RecorderError.cannotCombineSegments("could not encode the audio")
        }
        writer.add(writerInput)

        guard writer.startWriting() else {
            throw RecorderError.cannotCombineSegments(
                writer.error?.localizedDescription ?? "could not start the audio encoder"
            )
        }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            writer.cancelWriting()
            throw RecorderError.cannotCombineSegments(
                reader.error?.localizedDescription ?? "could not start reading the recording"
            )
        }

        do {
            while let sampleBuffer = readerOutput.copyNextSampleBuffer() {
                while !writerInput.isReadyForMoreMediaData {
                    guard writer.status == .writing else {
                        throw RecorderError.cannotCombineSegments(
                            writer.error?.localizedDescription ?? "could not write the audio"
                        )
                    }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                guard writerInput.append(sampleBuffer) else {
                    throw RecorderError.cannotCombineSegments(
                        writer.error?.localizedDescription ?? "could not write the audio"
                    )
                }
            }
            guard reader.status == .completed else {
                throw RecorderError.cannotCombineSegments(
                    reader.error?.localizedDescription ?? "could not read the recording"
                )
            }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }

        writerInput.markAsFinished()
        await withCheckedContinuation { continuation in
            writer.finishWriting { continuation.resume() }
        }
        guard writer.status == .completed else {
            throw RecorderError.cannotCombineSegments(
                writer.error?.localizedDescription ?? "could not finish the audio file"
            )
        }
    }

    private static func validateFile(at outputURL: URL) async throws {
        let size = try outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 else { throw RecorderError.emptyExport }

        let asset = AVURLAsset(url: outputURL)
        let track = try await audioTrack(in: asset)
        let timeRange = try await track.load(.timeRange)
        guard timeRange.duration.isNumeric,
              CMTimeCompare(timeRange.duration, .zero) > 0 else {
            throw RecorderError.emptyExport
        }
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard videoTracks.isEmpty else {
            throw RecorderError.cannotCombineSegments("the final file contains video")
        }
    }

    private static func audioTrack(in asset: AVAsset) async throws -> AVAssetTrack {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw RecorderError.noAudioTrack }
        guard tracks.count == 1 else {
            throw RecorderError.unexpectedAudioTrackCount(tracks.count)
        }
        return tracks[0]
    }
}

enum MeterSource {
    case meetingAudio
    case microphone
}

struct AudioMeasurement: Sendable {
    let rms: Float
}

enum AudioLevelAnalyzer {
    static func measure(_ buffer: AVAudioPCMBuffer) -> AudioMeasurement? {
        guard buffer.frameLength > 0,
              let channelData = buffer.floatChannelData else { return nil }

        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 0 else { return nil }

        var squareSum: Float = 0
        for channel in 0..<channelCount {
            let samples = UnsafeBufferPointer(
                start: channelData[channel],
                count: frameCount
            )
            squareSum += vDSP.sumOfSquares(samples)
        }

        return AudioMeasurement(
            rms: unit(sqrt(squareSum / Float(frameCount * channelCount)))
        )
    }

    static func visualLevel(_ linearLevel: Float) -> Float {
        guard linearLevel.isFinite, linearLevel > 0 else { return 0 }
        let decibels = 20 * log10(min(linearLevel, 1))
        return min(max((decibels + 60) / 60, 0), 1)
    }

    private static func unit(_ value: Float) -> Float {
        value.isFinite ? min(max(value, 0), 1) : 0
    }
}

final class AudioLevelMeter {
    private var inputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?

    func measure(_ sampleBuffer: CMSampleBuffer) -> AudioMeasurement? {
        guard sampleBuffer.isValid,
              sampleBuffer.numSamples > 0,
              let description = sampleBuffer.formatDescription else { return nil }

        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard format.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM else {
            return nil
        }

        if inputFormat?.isEqual(format) != true {
            guard let outputFormat = AVAudioFormat(
                standardFormatWithSampleRate: format.sampleRate,
                channels: format.channelCount
            ), let newConverter = AVAudioConverter(from: format, to: outputFormat) else {
                return nil
            }
            inputFormat = format
            converter = newConverter
        }
        guard let converter else { return nil }

        return try? sampleBuffer.withAudioBufferList(
            flags: [.audioBufferListAssure16ByteAlignment]
        ) { buffers, _ in
            guard let input = AVAudioPCMBuffer(
                pcmFormat: format,
                bufferListNoCopy: buffers.unsafePointer,
                deallocator: nil
            ), let output = AVAudioPCMBuffer(
                pcmFormat: converter.outputFormat,
                frameCapacity: input.frameLength
            ) else { return nil }

            try converter.convert(to: output, from: input)
            return AudioLevelAnalyzer.measure(output)
        }
    }
}

final class RecordingSession: NSObject, SCRecordingOutputDelegate, SCStreamDelegate, SCStreamOutput {
    let stagingURL: URL
    let finalURL: URL
    private(set) var isMeteringAvailable = false

    private var stream: SCStream!
    private var recordingOutput: SCRecordingOutput?
    private var pauseStartedAt: CMTime?
    private var pausedRanges: [CMTimeRange] = []
    private let meterQueue = DispatchQueue(label: "MeetingAudio.level-meter")
    private let systemMeter = AudioLevelMeter()
    private let microphoneMeter = AudioLevelMeter()
    private let minimumMeterInterval = 1.0 / 15.0
    private var lastSystemMeterTime = 0.0
    private var lastMicrophoneMeterTime = 0.0
    private var meterOutputsAttached = false
    private let completionLock = NSLock()
    private var startResult: Result<Void, Error>?
    private var startWaiter: CheckedContinuation<Void, Error>?
    private var completionResult: Result<Void, Error>?
    private var completionWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var failedStartCleanupTask: Task<Void, Never>?
    private var streamStopped = false
    private var recordingOutputIsAttached = true
    private var recordingDidStart = false
    private var startTimedOut = false
    private var startCaptureCompleted = false
    private var pendingLateStartStop = false
    private var failedToStart = false
    private var isIntentionallyStopping = false
    private let failureHandler: (Error) -> Void
    private let levelHandler: (MeterSource, Float) -> Void

    init(
        filter: SCContentFilter,
        stagingURL: URL,
        finalURL: URL,
        failureHandler: @escaping (Error) -> Void,
        levelHandler: @escaping (MeterSource, Float) -> Void
    ) throws {
        self.stagingURL = stagingURL
        self.finalURL = finalURL
        self.failureHandler = failureHandler
        self.levelHandler = levelHandler

        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.captureMicrophone = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 1

        // SCRecordingOutput currently requires video, so make it negligible.
        configuration.width = 64
        configuration.height = 64
        configuration.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 600)
        configuration.queueDepth = 1
        configuration.showsCursor = false

        super.init()
        stream = SCStream(filter: filter, configuration: configuration, delegate: self)

        let output = makeRecordingOutput(for: stagingURL)
        completionLock.lock()
        recordingOutput = output
        recordingOutputIsAttached = true
        completionLock.unlock()
        try stream.addRecordingOutput(output)
        attachMeterOutputs()
    }

    func start() async throws {
        var captureStarted = false
        do {
            try await startStreamCapture(timeoutNanoseconds: 12_000_000_000)
            captureStarted = true
            try await waitForRecordingToStart()
            guard !captureIsStopped else {
                throw RecorderError.captureStoppedUnexpectedly
            }
        } catch {
            completionLock.withLock { failedToStart = true }
            let normalized = MeetingRecorder.normalizeCaptureError(error)
            if captureStarted {
                await runSerializedFailedStartCleanup()
            } else if case RecorderError.recordingStartTimedOut = normalized {
                markStartTimedOut()
                await runSerializedFailedStartCleanup()
            } else {
                markStreamStopped()
                clearRecordingOutput()
                detachMeterOutputs()
            }
            throw normalized
        }
    }

    var didFailToStart: Bool {
        completionLock.withLock { failedToStart }
    }

    func cancelAfterFailedStart() async {
        await runSerializedFailedStartCleanup()
        if canSafelyRelease {
            removeEmptyStagingFile()
        }
    }

    func stopAndExport() async throws -> URL {
        await awaitInFlightFailedStartCleanup()
        try await stopStream(timeoutNanoseconds: 10_000_000_000)
        detachMeterOutputs()
        try await finalizeCurrentOutput(timeoutNanoseconds: 30_000_000_000)
        return try await exportRecording()
    }

    func recoverAfterFailure() async -> URL? {
        if didFailToStart {
            await cancelAfterFailedStart()
            return nil
        }
        await awaitInFlightFailedStartCleanup()
        do {
            try await stopStream(timeoutNanoseconds: 10_000_000_000)
        } catch {
            return nil
        }
        detachMeterOutputs()
        do {
            try await finalizeCurrentOutput(timeoutNanoseconds: 30_000_000_000)
        } catch {
            return nil
        }
        return try? await exportRecording()
    }

    func pause() -> Bool {
        guard pauseStartedAt == nil,
              let duration = currentRecordingDuration() else { return false }
        pauseStartedAt = duration
        return true
    }

    func resume() -> Bool {
        guard let duration = currentRecordingDuration() else { return false }
        return closePause(at: duration)
    }

    var captureIsStopped: Bool {
        completionLock.lock()
        let stopped = streamStopped
        completionLock.unlock()
        return stopped
    }

    var canSafelyRelease: Bool {
        completionLock.withLock {
            streamStopped
                && !pendingLateStartStop
                && (!startTimedOut || startCaptureCompleted)
                && (recordingOutput == nil || completionResult != nil)
        }
    }

    private func startStreamCapture(timeoutNanoseconds: UInt64) async throws {
        let activeStream = stream!
        try await AsyncTimeout.runCallback(
            nanoseconds: timeoutNanoseconds,
            timeoutError: RecorderError.recordingStartTimedOut
        ) { finish in
            // Retain self strongly until startCapture settles so a late start can always be stopped.
            Task {
                do {
                    try await activeStream.startCapture()
                    let timedOut = self.markStartCaptureSettled(succeeded: true)
                    finish(.success(()))
                    if timedOut {
                        await self.handleLateStartCaptureCompletion(succeeded: true)
                    }
                } catch {
                    let timedOut = self.markStartCaptureSettled(succeeded: false)
                    finish(.failure(error))
                    if timedOut {
                        await self.handleLateStartCaptureCompletion(succeeded: false)
                    }
                }
            }
        }
    }

    private func handleLateStartCaptureCompletion(succeeded: Bool) async {
        if succeeded {
            await runSerializedFailedStartCleanup(forceFreshAfterLateStart: true)
        } else {
            await runSerializedFailedStartCleanup(
                forceFreshAfterLateStart: false,
                confirmNeverStartedOnCompletion: true
            )
        }
    }

    private func awaitInFlightFailedStartCleanup() async {
        let existing = completionLock.withLock { failedStartCleanupTask }
        await existing?.value
    }

    private func runSerializedFailedStartCleanup(
        forceFreshAfterLateStart: Bool = false,
        confirmNeverStartedOnCompletion: Bool = false
    ) async {
        let task: Task<Void, Never> = completionLock.withLock {
            if !forceFreshAfterLateStart,
               !confirmNeverStartedOnCompletion,
               let existing = failedStartCleanupTask {
                return existing
            }
            let previous = failedStartCleanupTask
            let created = Task {
                await previous?.value
                if forceFreshAfterLateStart {
                    self.clearStreamStopped()
                    await self.performFailedStartCleanup()
                    self.clearPendingLateStartStop()
                } else if confirmNeverStartedOnCompletion {
                    // startCapture() eventually failed, confirming ScreenCaptureKit never started the stream.
                    self.markStreamStopped()
                    self.clearRecordingOutput()
                    self.detachMeterOutputs()
                } else {
                    await self.performFailedStartCleanup()
                }
            }
            failedStartCleanupTask = created
            return created
        }

        await task.value
        completionLock.withLock {
            if failedStartCleanupTask == task {
                failedStartCleanupTask = nil
            }
        }
    }

    private func performFailedStartCleanup() async {
        do {
            try await stopStream(timeoutNanoseconds: 5_000_000_000)
        } catch {
            detachMeterOutputs()
            // Do not mark the stream stopped unless ScreenCaptureKit confirmed it is not running.
            return
        }
        detachMeterOutputs()

        let started = hasRecordingStarted()
        if started {
            do {
                try await finalizeCurrentOutput(timeoutNanoseconds: 10_000_000_000)
            } catch {
                // Keep session so the user can retry stopping if finalization is still pending.
            }
            return
        }

        // Recording output never reported starting; give ScreenCaptureKit a brief chance
        // to emit any immediate finish/error callback, then detach and clean up cleanly.
        if let output = currentRecordingOutput() {
            if isRecordingOutputAttached() {
                try? stream.removeRecordingOutput(output)
                setRecordingOutputAttached(false)
            }
            try? await waitForRecordingToFinish(timeoutNanoseconds: 1_500_000_000)
            clearRecordingOutput()
        }
    }

    private func stopStream(timeoutNanoseconds: UInt64) async throws {
        guard !captureIsStopped else {
            setRecordingOutputAttached(false)
            return
        }

        setIntentionallyStopping(true)
        var lastError: Error?
        let activeStream = stream!
        for attempt in 0..<2 {
            do {
                try await AsyncTimeout.run(
                    nanoseconds: timeoutNanoseconds,
                    timeoutError: RecorderError.recordingStopTimedOut
                ) {
                    try await activeStream.stopCapture()
                }
                markStreamStopped()
                setRecordingOutputAttached(false)
                return
            } catch {
                if Self.isAlreadyStoppedError(error) || captureIsStopped {
                    markStreamStopped()
                    setRecordingOutputAttached(false)
                    return
                }
                lastError = error

                if attempt == 0,
                   isRecordingOutputAttached(),
                   let output = currentRecordingOutput() {
                    do {
                        try stream.removeRecordingOutput(output)
                        setRecordingOutputAttached(false)
                    } catch {
                        // A second stop attempt can still succeed with the output attached.
                    }
                }
            }
        }

        if captureIsStopped {
            setRecordingOutputAttached(false)
            return
        }
        setIntentionallyStopping(false)
        throw lastError ?? RecorderError.cannotCombineSegments("capture did not stop")
    }

    private func finalizeCurrentOutput(timeoutNanoseconds: UInt64) async throws {
        guard let output = currentRecordingOutput() else { return }
        do {
            try await waitForRecordingToFinish(timeoutNanoseconds: timeoutNanoseconds)
        } catch RecorderError.recordingFinalizationTimedOut {
            throw RecorderError.recordingFinalizationTimedOut
        } catch {
            // A recording-output failure is terminal, so the file is safe to inspect.
        }
        _ = closePause(at: output.recordedDuration)
        clearRecordingOutput()
    }

    private func currentRecordingDuration() -> CMTime? {
        guard let duration = currentRecordingOutput()?.recordedDuration,
              duration.isNumeric,
              CMTimeCompare(duration, .zero) >= 0 else { return nil }
        return duration
    }

    private func closePause(at end: CMTime) -> Bool {
        guard let start = pauseStartedAt,
              end.isNumeric,
              CMTimeCompare(end, start) > 0 else { return false }
        pausedRanges.append(CMTimeRange(start: start, end: end))
        pauseStartedAt = nil
        return true
    }

    private func attachMeterOutputs() {
        do {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: meterQueue)
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: meterQueue)
            meterOutputsAttached = true
            isMeteringAvailable = true
        } catch {
            try? stream.removeStreamOutput(self, type: .audio)
            try? stream.removeStreamOutput(self, type: .microphone)
        }
    }

    private func detachMeterOutputs() {
        guard meterOutputsAttached else { return }
        try? stream.removeStreamOutput(self, type: .audio)
        try? stream.removeStreamOutput(self, type: .microphone)
        meterOutputsAttached = false
        meterQueue.sync {}
    }

    private func exportRecording() async throws -> URL {
        do {
            // ponytail: recovery MP4 is untrimmed if export fails; write raw samples if strict pause privacy is required.
            try await AudioExporter.export(
                from: stagingURL,
                excluding: pausedRanges,
                to: finalURL
            )
        } catch RecorderError.recordingWasFullyPaused {
            try? FileManager.default.removeItem(at: finalURL)
            try? FileManager.default.removeItem(at: stagingURL)
            throw RecorderError.recordingWasFullyPaused
        } catch {
            try? FileManager.default.removeItem(at: finalURL)
            throw error
        }
        try? FileManager.default.removeItem(at: stagingURL)
        return finalURL
    }

    func removeEmptyStagingFile() {
        guard let size = try? stagingURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size == 0 else { return }
        try? FileManager.default.removeItem(at: stagingURL)
    }

    var recoveryURL: URL? {
        FileManager.default.fileExists(atPath: stagingURL.path) ? stagingURL : nil
    }

    private func makeRecordingOutput(for url: URL) -> SCRecordingOutput {
        let configuration = SCRecordingOutputConfiguration()
        configuration.outputURL = url
        configuration.outputFileType = .mp4
        return SCRecordingOutput(configuration: configuration, delegate: self)
    }

    private func currentRecordingOutput() -> SCRecordingOutput? {
        completionLock.lock()
        let output = recordingOutput
        completionLock.unlock()
        return output
    }

    private func clearRecordingOutput() {
        completionLock.lock()
        recordingOutput = nil
        recordingOutputIsAttached = false
        completionLock.unlock()
    }

    private func isRecordingOutputAttached() -> Bool {
        completionLock.lock()
        let attached = recordingOutputIsAttached
        completionLock.unlock()
        return attached
    }

    private func setRecordingOutputAttached(_ attached: Bool) {
        completionLock.lock()
        recordingOutputIsAttached = attached
        completionLock.unlock()
    }

    private func hasRecordingStarted() -> Bool {
        completionLock.lock()
        let started = recordingDidStart
        completionLock.unlock()
        return started
    }

    private func markStartTimedOut() {
        completionLock.withLock {
            startTimedOut = true
        }
    }

    private func markStartCaptureSettled(succeeded: Bool) -> Bool {
        completionLock.withLock {
            startCaptureCompleted = true
            if startTimedOut && succeeded {
                pendingLateStartStop = true
                streamStopped = false
            }
            return startTimedOut
        }
    }

    private func clearStreamStopped() {
        completionLock.withLock {
            streamStopped = false
        }
    }

    private func clearPendingLateStartStop() {
        completionLock.withLock {
            pendingLateStartStop = false
        }
    }

    private func setIntentionallyStopping(_ stopping: Bool) {
        completionLock.lock()
        isIntentionallyStopping = stopping
        completionLock.unlock()
    }

    private func matchesCurrentRecordingOutput(_ output: SCRecordingOutput) -> Bool {
        completionLock.lock()
        let matches = recordingOutput === output
        completionLock.unlock()
        return matches
    }

    private static func isAlreadyStoppedError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == SCStreamErrorDomain
            && nsError.code == SCStreamError.attemptToStopStreamState.rawValue
    }

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        guard matchesCurrentRecordingOutput(recordingOutput) else { return }
        completionLock.lock()
        recordingDidStart = true
        completionLock.unlock()
        finishStarting(with: .success(()))
    }

    func recordingOutput(
        _ recordingOutput: SCRecordingOutput,
        didFailWithError error: any Error
    ) {
        guard matchesCurrentRecordingOutput(recordingOutput) else { return }
        let normalized = MeetingRecorder.normalizeCaptureError(error)
        finishStarting(with: .failure(normalized))
        finish(with: .failure(normalized))
        completionLock.lock()
        let shouldNotify = !isIntentionallyStopping
        completionLock.unlock()
        if shouldNotify {
            failureHandler(normalized)
        }
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        guard matchesCurrentRecordingOutput(recordingOutput) else { return }
        finish(with: .success(()))
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        completionLock.lock()
        streamStopped = true
        let shouldNotify = !isIntentionallyStopping
        completionLock.unlock()
        let normalized = MeetingRecorder.normalizeCaptureError(error)
        finishStarting(with: .failure(normalized))
        if shouldNotify {
            failureHandler(normalized)
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        switch outputType {
        case .audio:
            guard now - lastSystemMeterTime >= minimumMeterInterval else { return }
            lastSystemMeterTime = now
            guard let measurement = systemMeter.measure(sampleBuffer) else { return }
            levelHandler(.meetingAudio, AudioLevelAnalyzer.visualLevel(measurement.rms))
        case .microphone:
            guard now - lastMicrophoneMeterTime >= minimumMeterInterval else { return }
            lastMicrophoneMeterTime = now
            guard let measurement = microphoneMeter.measure(sampleBuffer) else { return }
            levelHandler(.microphone, AudioLevelAnalyzer.visualLevel(measurement.rms))
        default:
            break
        }
    }

    private func waitForRecordingToStart(timeoutNanoseconds: UInt64 = 15_000_000_000) async throws {
        var timeoutTask: Task<Void, Never>?
        defer { timeoutTask?.cancel() }
        try await withCheckedThrowingContinuation { continuation in
            completionLock.lock()
            if let result = startResult {
                completionLock.unlock()
                continuation.resume(with: result)
            } else if streamStopped {
                completionLock.unlock()
                continuation.resume(throwing: RecorderError.captureStoppedUnexpectedly)
            } else {
                startWaiter = continuation
                completionLock.unlock()
                timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    } catch {
                        return
                    }
                    self?.timeOutRecordingStart()
                }
            }
        }
    }

    private func waitForRecordingToFinish(timeoutNanoseconds: UInt64 = 30_000_000_000) async throws {
        var timeoutTask: Task<Void, Never>?
        defer { timeoutTask?.cancel() }
        let waiterID = UUID()
        try await withCheckedThrowingContinuation { continuation in
            completionLock.lock()
            if let result = completionResult {
                completionLock.unlock()
                continuation.resume(with: result)
            } else {
                completionWaiters[waiterID] = continuation
                completionLock.unlock()
                timeoutTask = Task { [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    } catch {
                        return
                    }
                    self?.timeOutRecordingFinalization(waiterID: waiterID)
                }
            }
        }
    }

    private func finish(with result: Result<Void, Error>) {
        completionLock.lock()
        guard completionResult == nil else {
            completionLock.unlock()
            return
        }
        completionResult = result
        let waiters = Array(completionWaiters.values)
        completionWaiters.removeAll()
        completionLock.unlock()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func timeOutRecordingStart() {
        completionLock.lock()
        guard startResult == nil,
              let waiter = startWaiter else {
            completionLock.unlock()
            return
        }
        startWaiter = nil
        completionLock.unlock()
        waiter.resume(throwing: RecorderError.recordingStartTimedOut)
    }

    private func timeOutRecordingFinalization(waiterID: UUID) {
        completionLock.lock()
        guard completionResult == nil,
              let waiter = completionWaiters.removeValue(forKey: waiterID) else {
            completionLock.unlock()
            return
        }
        completionLock.unlock()
        waiter.resume(throwing: RecorderError.recordingFinalizationTimedOut)
    }

    private func markStreamStopped() {
        completionLock.lock()
        streamStopped = true
        completionLock.unlock()
    }

    private func finishStarting(with result: Result<Void, Error>) {
        completionLock.lock()
        guard startResult == nil else {
            completionLock.unlock()
            return
        }
        startResult = result
        let waiter = startWaiter
        startWaiter = nil
        completionLock.unlock()
        waiter?.resume(with: result)
    }
}

@MainActor
final class MeetingRecorder: ObservableObject {
    @Published var sources: [AudioSource] = [.all]
    @Published var selectedSourceID = AudioSource.all.id
    @Published private(set) var isRecording = false
    @Published private(set) var isPaused = false
    @Published private(set) var isBusy = false
    @Published private(set) var stopNeedsRetry = false
    @Published private(set) var elapsedSeconds = 0
    @Published private(set) var status = "Ready to record."
    @Published private(set) var meetingWaveform = [Float](repeating: 0, count: 40)
    @Published private(set) var microphoneWaveform = [Float](repeating: 0, count: 40)
    @Published private(set) var isMeteringAvailable = true
    @Published private(set) var hasSystemAudioPermission = CGPreflightScreenCaptureAccess()
    @Published private(set) var systemAudioPermissionNeedsRestart = false
    @Published private(set) var microphonePermissionDenied = false
    @Published private(set) var lastSavedRecordingURL: URL?
    @Published var recordingName = ""

    private var session: RecordingSession?
    private var activeSessionID: UUID?
    private var timer: Timer?
    private var pendingFailure: (sessionID: UUID, error: Error)?
    private var captureContent: SCShareableContent?
    private var recordingActivity: NSObjectProtocol?
    private var accumulatedActiveDuration: TimeInterval = 0
    private var activeSegmentStartedAt: ContinuousClock.Instant?
    private var systemObservers: [NSObjectProtocol] = []

    init() {
        let invalidateCache: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.captureContent = nil
            }
        }
        systemObservers = [
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: nil,
                using: invalidateCache
            ),
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: nil,
                using: invalidateCache
            )
        ]
    }

    deinit {
        timer?.invalidate()
        for observer in systemObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        if let activity = recordingActivity {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    var selectedSource: AudioSource {
        sources.first { $0.id == selectedSourceID } ?? .all
    }

    var elapsedText: String {
        String(format: "%02d:%02d", elapsedSeconds / 60, elapsedSeconds % 60)
    }

    var isAdHocSigned: Bool {
        Bundle.main.object(forInfoDictionaryKey: "RecordAdHocSigned") as? Bool == true
    }

    var systemAudioPermissionHint: String {
        if isAdHocSigned {
            return "Allow access. After updating, use Reset & Relaunch if the toggle is stuck."
        }
        return "System audio access is required."
    }

    var recordingsDirectoryDisplayPath: String {
        guard let url = recordingsDirectoryURL() else {
            return "~/Library/Application Support/Meeting Audio/Recordings"
        }
        return Self.displayPath(for: url)
    }

    var availableLastSavedRecordingURL: URL? {
        guard let url = lastSavedRecordingURL,
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    nonisolated static func displayPath(for url: URL) -> String {
        let path = url.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    func recordingsDirectoryURL() -> URL? {
        try? recordingsDirectory()
    }

    func copyPathToClipboard(_ url: URL, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(url.standardizedFileURL.path, forType: .string)
    }

    @discardableResult
    func copyFileToClipboard(_ url: URL, pasteboard: NSPasteboard = .general) -> Bool {
        let standardized = url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardized.path) else {
            return false
        }
        pasteboard.clearContents()
        return pasteboard.writeObjects([standardized as NSURL])
    }

    func dismissLastSavedRecording() {
        lastSavedRecordingURL = nil
    }

    func reloadSources() async {
        guard !isRecording, !isBusy else { return }
        guard hasSystemAudioPermission, !systemAudioPermissionNeedsRestart else {
            status = systemAudioPermissionNeedsRestart
                ? "Permission enabled. Quit and reopen Record."
                : "Allow System Audio Recording to get started."
            return
        }
        isBusy = true
        status = "Loading audio sources…"
        captureContent = nil
        defer { isBusy = false }
        do {
            let content = try await shareableContent(forceRefresh: true)
            let ownPID = ProcessInfo.processInfo.processIdentifier
            var seenPIDs = Set<pid_t>()
            let apps = content.applications
                .filter { app in
                    app.processID != ownPID
                        && !app.applicationName.isEmpty
                        && seenPIDs.insert(app.processID).inserted
                }
                .map {
                    AudioSource(
                        id: "\($0.bundleIdentifier):\($0.processID)",
                        name: $0.applicationName,
                        processID: $0.processID
                    )
                }
                .sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }

            sources = [.all] + apps
            if !sources.contains(where: { $0.id == selectedSourceID }) {
                selectedSourceID = AudioSource.all.id
            }
            status = "Ready to record."
        } catch is CancellationError {
            status = "Ready to record."
        } catch {
            let normalized = Self.normalizeCaptureError(error)
            if case RecorderError.systemAudioDenied = normalized {
                hasSystemAudioPermission = false
            }
            status = "Could not load apps: \(normalized.localizedDescription)"
        }
    }

    func start() async {
        guard !isRecording, !isBusy else { return }
        isBusy = true
        stopNeedsRetry = false
        pendingFailure = nil
        microphonePermissionDenied = false
        status = "Checking permissions…"
        resetWaveforms()
        isMeteringAvailable = true

        var newSession: RecordingSession?
        var started = false
        do {
            guard CGPreflightScreenCaptureAccess() else {
                hasSystemAudioPermission = false
                throw RecorderError.systemAudioDenied
            }
            guard await requestMicrophoneAccess() else {
                microphonePermissionDenied = true
                throw RecorderError.microphoneDenied
            }

            try ensureMinimumDiskSpace()

            status = "Preparing audio capture…"
            let source = selectedSource
            let urls = try makeRecordingURLs(sourceName: source.name)
            recordingName = urls.final.deletingPathExtension().lastPathComponent

            let usedCachedContent = captureContent != nil
            do {
                let candidate = try await createAndStartSession(
                    source: source,
                    urls: urls,
                    forceRefresh: false
                )
                newSession = candidate
            } catch {
                let normalized = Self.normalizeCaptureError(error)
                if usedCachedContent,
                   (session?.canSafelyRelease ?? true),
                   Self.shouldRetryWithFreshShareableContent(for: normalized) {
                    session?.removeEmptyStagingFile()
                    session = nil
                    activeSessionID = nil
                    pendingFailure = nil
                    captureContent = nil
                    status = "Refreshing audio sources…"
                    let retryURLs = try makeRecordingURLs(sourceName: source.name)
                    recordingName = retryURLs.final.deletingPathExtension().lastPathComponent
                    let retried = try await createAndStartSession(
                        source: source,
                        urls: retryURLs,
                        forceRefresh: true
                    )
                    newSession = retried
                } else {
                    newSession = session
                    throw normalized
                }
            }

            accumulatedActiveDuration = 0
            activeSegmentStartedAt = .now
            elapsedSeconds = 0
            isRecording = true
            isPaused = false
            started = true
            beginRecordingActivity()
            status = isMeteringAvailable
                ? "Recording \(source.name)…"
                : "Recording \(source.name)… Level preview is unavailable."
            startTimer()
        } catch {
            let normalized = Self.normalizeCaptureError(error)
            captureContent = nil
            if case RecorderError.systemAudioDenied = normalized {
                hasSystemAudioPermission = false
            } else if case RecorderError.microphoneDenied = normalized {
                microphonePermissionDenied = true
            }
            if let activeSession = newSession ?? session, !activeSession.canSafelyRelease {
                session = activeSession
                isRecording = true
                isPaused = false
                stopNeedsRetry = true
                beginRecordingActivity()
                status = "Could not finish cancelling the failed start: \(normalized.localizedDescription) Press Stop again."
            } else {
                (newSession ?? session)?.removeEmptyStagingFile()
                session = nil
                activeSessionID = nil
                pendingFailure = nil
                isRecording = false
                isPaused = false
                stopNeedsRetry = false
                isMeteringAvailable = true
                endRecordingActivity()
                status = normalized.localizedDescription
            }
        }
        await finishBusyOperation(checkForStoppedCapture: started)
    }

    @discardableResult
    func stop() async -> Bool {
        guard isRecording, !isBusy, let currentSession = session else {
            return !isRecording
        }
        isBusy = true
        stopTimer()

        if currentSession.didFailToStart {
            status = "Cancelling failed start…"
            await currentSession.cancelAfterFailedStart()
            guard currentSession.canSafelyRelease else {
                stopNeedsRetry = true
                status = currentSession.captureIsStopped
                    ? "The failed recording is still closing. Press Stop again in a moment."
                    : "Still waiting for macOS to stop capture. Press Stop again in a moment."
                await finishBusyOperation(checkForStoppedCapture: false)
                return false
            }
            currentSession.removeEmptyStagingFile()
            status = "Ready to record."
        } else {
            status = "Finishing audio file…"
            do {
                let outputURL = try await currentSession.stopAndExport()
                do {
                    let namedURL = try applyRecordingName(to: outputURL)
                    lastSavedRecordingURL = namedURL
                    status = "Saved \(namedURL.lastPathComponent)"
                } catch {
                    lastSavedRecordingURL = outputURL
                    status = "Saved \(outputURL.lastPathComponent), but could not apply the name: \(error.localizedDescription)"
                }
            } catch {
                if !currentSession.canSafelyRelease {
                    stopNeedsRetry = true
                    status = currentSession.captureIsStopped
                        ? "The audio file is still closing. Press Stop again in a moment."
                        : "Could not stop capture: \(error.localizedDescription) Press Stop again."
                    await finishBusyOperation(checkForStoppedCapture: false)
                    return !isRecording
                }
                if currentSession.recoveryURL != nil {
                    status = "Could not finish the audio file: \(error.localizedDescription) Recovery files were kept."
                } else {
                    status = "Could not finish recording: \(error.localizedDescription)"
                }
            }

            if !currentSession.canSafelyRelease {
                stopNeedsRetry = true
                status = currentSession.captureIsStopped
                    ? "The audio file is still closing. Press Stop again in a moment."
                    : "Still waiting for macOS to stop capture. Press Stop again in a moment."
                await finishBusyOperation(checkForStoppedCapture: false)
                return false
            }
        }

        isRecording = false
        isPaused = false
        stopNeedsRetry = false
        isBusy = false
        pendingFailure = nil
        session = nil
        activeSessionID = nil
        accumulatedActiveDuration = 0
        activeSegmentStartedAt = nil
        resetWaveforms()
        endRecordingActivity()
        return true
    }

    func pause() {
        guard isRecording, !isPaused, !isBusy, !stopNeedsRetry,
              let currentSession = session else { return }
        guard currentSession.pause() else {
            status = "Could not pause yet. Try again."
            return
        }
        if let startedAt = activeSegmentStartedAt {
            accumulatedActiveDuration += startedAt.duration(to: .now).timeInterval
            activeSegmentStartedAt = nil
        }
        stopTimer()
        updateElapsedSeconds()
        resetWaveforms()
        isPaused = true
        status = "Paused"
    }

    func resume() {
        guard isRecording, isPaused, !isBusy, !stopNeedsRetry,
              let currentSession = session else { return }
        guard currentSession.resume() else {
            status = "Could not resume yet. Try again."
            return
        }
        activeSegmentStartedAt = .now
        isPaused = false
        status = "Recording \(selectedSource.name)…"
        startTimer()
    }

    func openRecordingsFolder() {
        do {
            let directory = try recordingsDirectory()
            if !NSWorkspace.shared.open(directory) {
                status = "Could not open the recordings folder."
            }
        } catch {
            status = "Could not open the recordings folder: \(error.localizedDescription)"
        }
    }

    func recordedFiles(in directory: URL? = nil) throws -> [RecordedFile] {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .contentModificationDateKey,
            .fileSizeKey
        ]
        return try FileManager.default.contentsOfDirectory(
            at: try directory ?? recordingsDirectory(),
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )
        .compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  transcribableAudioExtensions.contains(url.pathExtension.lowercased()) else {
                return nil
            }
            let transcriptURL = sidecarTranscriptURL(for: url)
            let legacyTranscriptURL = url.deletingLastPathComponent()
                .appendingPathComponent(
                    url.deletingPathExtension().lastPathComponent + " transcript"
                )
                .appendingPathExtension("txt")
            return RecordedFile(
                url: url,
                transcriptURL: FileManager.default.fileExists(atPath: transcriptURL.path)
                    ? transcriptURL
                    : (FileManager.default.fileExists(atPath: legacyTranscriptURL.path)
                        ? legacyTranscriptURL
                        : nil),
                modifiedAt: values.contentModificationDate ?? .distantPast,
                byteCount: values.fileSize ?? 0
            )
        }
        .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    func openRecordingFile(_ url: URL) {
        if !NSWorkspace.shared.open(url) {
            status = "Could not open \(url.lastPathComponent)."
        }
    }

    func revealRecordingFile(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func requestSystemAudioPermission() {
        guard !isRecording, !isBusy else { return }
        captureContent = nil
        let granted = CGRequestScreenCaptureAccess() || CGPreflightScreenCaptureAccess()
        hasSystemAudioPermission = granted
        if granted {
            systemAudioPermissionNeedsRestart = true
            status = "Permission enabled. Relaunch Record to apply it."
        } else {
            status = "Allow Record in System Settings, then click Relaunch."
            openSystemAudioSettings()
        }
    }

    func refreshSystemAudioPermission() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            microphonePermissionDenied = false
        }
        let granted = CGPreflightScreenCaptureAccess()
        if !hasSystemAudioPermission, granted {
            captureContent = nil
            systemAudioPermissionNeedsRestart = true
            status = "Permission enabled. Relaunch Record to apply it."
        } else if hasSystemAudioPermission, !granted {
            captureContent = nil
            systemAudioPermissionNeedsRestart = false
            status = "System Audio Recording permission was turned off."
        }
        hasSystemAudioPermission = granted
    }

    func openSystemAudioSettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    func openMicrophoneSettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    func relaunchAfterPermissionChange() {
        guard !isRecording, !isBusy else { return }
        do {
            try AppRelauncher.launchHelper(resetScreenCaptureBundleID: nil)
            NSApp.terminate(nil)
        } catch {
            status = error.localizedDescription
        }
    }

    func resetSystemAudioPermissionAndRelaunch() {
        guard !isRecording, !isBusy, isAdHocSigned else { return }
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else {
            status = "Could not identify Record to reset its permission."
            return
        }
        do {
            try AppRelauncher.launchHelper(resetScreenCaptureBundleID: bundleID)
            NSApp.terminate(nil)
        } catch {
            status = error.localizedDescription
        }
    }

    @discardableResult
    func handleLaunchPermissionArguments() -> Bool {
        if CommandLine.arguments.contains(AppRelauncher.permissionResetFailedArgument) {
            status = "Could not reset permission automatically. In System Settings → Screen & System Audio Recording, remove Record (-), add it again, then relaunch."
            return true
        }
        if CommandLine.arguments.contains(AppRelauncher.requestSystemAudioArgument),
           !hasSystemAudioPermission {
            requestSystemAudioPermission()
            return true
        }
        return false
    }

    private func createAndStartSession(
        source: AudioSource,
        urls: (staging: URL, final: URL),
        forceRefresh: Bool
    ) async throws -> RecordingSession {
        let content = try await shareableContent(forceRefresh: forceRefresh)
        guard let display = content.displays.first(where: {
            $0.displayID == CGMainDisplayID()
        }) ?? content.displays.first else {
            throw RecorderError.noDisplay
        }

        let filter: SCContentFilter
        if let processID = source.processID {
            guard let runningApp = NSRunningApplication(processIdentifier: processID),
                  !runningApp.isTerminated,
                  let app = content.applications.first(where: {
                      $0.processID == processID
                          && ($0.bundleIdentifier.isEmpty
                              || runningApp.bundleIdentifier == $0.bundleIdentifier)
                  }) else {
                throw RecorderError.appNoLongerRunning(source.name)
            }
            filter = SCContentFilter(
                display: display,
                including: [app],
                exceptingWindows: []
            )
        } else {
            let ownApps = content.applications.filter {
                $0.processID == ProcessInfo.processInfo.processIdentifier
            }
            filter = SCContentFilter(
                display: display,
                excludingApplications: ownApps,
                exceptingWindows: []
            )
        }

        let sessionID = UUID()
        let candidate = try RecordingSession(
            filter: filter,
            stagingURL: urls.staging,
            finalURL: urls.final,
            failureHandler: { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == sessionID else { return }
                    await self.handleUnexpectedFailure(error, for: sessionID)
                }
            },
            levelHandler: { [weak self] source, level in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == sessionID else { return }
                    self.receiveLevel(level, from: source)
                }
            }
        )
        activeSessionID = sessionID
        session = candidate
        isMeteringAvailable = candidate.isMeteringAvailable
        status = "Starting recording…"
        try await candidate.start()
        return candidate
    }

    private func handleUnexpectedFailure(_ error: Error, for sessionID: UUID) async {
        guard let currentSession = session, activeSessionID == sessionID else { return }
        if isBusy {
            pendingFailure = (sessionID, error)
            return
        }
        guard isRecording else { return }
        isBusy = true
        stopTimer()
        await finishAfterFailure(error, session: currentSession)
        await finishBusyOperation(checkForStoppedCapture: false)
    }

    private func finishAfterFailure(_ error: Error, session currentSession: RecordingSession) async {
        let recoveredURL = await currentSession.recoverAfterFailure()
        if !currentSession.canSafelyRelease {
            stopNeedsRetry = true
            status = currentSession.captureIsStopped
                ? "Recording stopped, but the audio file is still closing. Press Stop again in a moment."
                : "Recording error: \(error.localizedDescription) Could not stop capture; press Stop again."
            return
        }
        if let recoveredURL {
            let namedURL = (try? applyRecordingName(to: recoveredURL)) ?? recoveredURL
            lastSavedRecordingURL = namedURL
            status = "Recording stopped: \(error.localizedDescription) Saved \(namedURL.lastPathComponent)."
        } else if currentSession.recoveryURL != nil {
            status = "Recording stopped: \(error.localizedDescription) Recovery files were kept."
        } else {
            status = "Recording stopped: \(error.localizedDescription)"
        }
        isRecording = false
        isPaused = false
        stopNeedsRetry = false
        session = nil
        activeSessionID = nil
        pendingFailure = nil
        accumulatedActiveDuration = 0
        activeSegmentStartedAt = nil
        resetWaveforms()
        endRecordingActivity()
    }

    private func finishBusyOperation(checkForStoppedCapture: Bool) async {
        isBusy = false
        if let pending = pendingFailure {
            pendingFailure = nil
            if activeSessionID == pending.sessionID {
                await handleUnexpectedFailure(pending.error, for: pending.sessionID)
                return
            }
        }
        if checkForStoppedCapture,
           isRecording,
           let currentSession = session,
           let sessionID = activeSessionID,
           currentSession.captureIsStopped {
            await handleUnexpectedFailure(RecorderError.captureStoppedUnexpectedly, for: sessionID)
        }
    }

    private func beginRecordingActivity() {
        guard recordingActivity == nil else { return }
        recordingActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Recording meeting audio"
        )
    }

    private func endRecordingActivity() {
        if let activity = recordingActivity {
            ProcessInfo.processInfo.endActivity(activity)
            recordingActivity = nil
        }
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateElapsedSeconds()
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func updateElapsedSeconds() {
        let activeSegment = activeSegmentStartedAt?.duration(to: .now).timeInterval ?? 0
        let total = max(0, Int((accumulatedActiveDuration + activeSegment).rounded(.down)))
        if elapsedSeconds != total {
            elapsedSeconds = total
        }
    }

    private func resetWaveforms() {
        meetingWaveform = [Float](repeating: 0, count: meetingWaveform.count)
        microphoneWaveform = [Float](repeating: 0, count: microphoneWaveform.count)
    }

    private func receiveLevel(_ level: Float, from source: MeterSource) {
        guard isRecording, !isPaused else { return }
        switch source {
        case .meetingAudio:
            meetingWaveform.removeFirst()
            meetingWaveform.append(level)
        case .microphone:
            microphoneWaveform.removeFirst()
            microphoneWaveform.append(level)
        }
    }

    private func shareableContent(forceRefresh: Bool = false) async throws -> SCShareableContent {
        if !forceRefresh,
           let captureContent,
           captureContent.displays.contains(where: { $0.displayID == CGMainDisplayID() }) {
            return captureContent
        }
        let content = try await Self.loadCaptureSources()
        captureContent = content
        return content
    }

    nonisolated static func normalizeCaptureError(_ error: Error) -> Error {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain,
           let code = SCStreamError.Code(rawValue: nsError.code) {
            switch code {
            case .userDeclined:
                return RecorderError.systemAudioDenied
            default:
                break
            }
        }
        return error
    }

    nonisolated static func shouldRetryWithFreshShareableContent(for error: Error) -> Bool {
        if case RecorderError.noDisplay = error { return true }
        let nsError = error as NSError
        guard nsError.domain == SCStreamErrorDomain,
              let code = SCStreamError.Code(rawValue: nsError.code) else {
            return false
        }
        switch code {
        case .failedApplicationConnectionInvalid,
             .failedNoMatchingApplicationContext,
             .noDisplayList,
             .noCaptureSource,
             .noWindowList,
             .invalidParameter:
            return true
        default:
            return false
        }
    }

    static func loadCaptureSources(
        timeoutNanoseconds: UInt64 = 8_000_000_000,
        request: (@escaping @Sendable (Result<SCShareableContent, Error>) -> Void) -> Void = { completion in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
                if let content {
                    completion(.success(content))
                } else {
                    completion(.failure(error ?? RecorderError.noDisplay))
                }
            }
        }
    ) async throws -> SCShareableContent {
        do {
            return try await AsyncTimeout.runCallback(
                nanoseconds: timeoutNanoseconds,
                timeoutError: RecorderError.captureSourcesTimedOut,
                start: request
            )
        } catch {
            throw normalizeCaptureError(error)
        }
    }

    private func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            status = "Allow microphone access in the macOS prompt…"
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    private func ensureMinimumDiskSpace(minimumBytes: Int64 = 50_000_000) throws {
        let directory = try recordingsDirectory()
        let capacity = try directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage
        if let capacity, capacity < minimumBytes {
            throw RecorderError.insufficientDiskSpace
        }
    }

    private func recordingsDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base
            .appendingPathComponent("Meeting Audio", isDirectory: true)
            .appendingPathComponent("Recordings", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }

    private func makeRecordingURLs(sourceName: String) throws -> (staging: URL, final: URL) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let safeSource = sourceName.replacingOccurrences(of: "/", with: "-")
        let baseName = "Recording \(formatter.string(from: Date())) – \(safeSource)"
        let directory = try recordingsDirectory()
        var finalURL = directory.appendingPathComponent(baseName).appendingPathExtension("m4a")
        var stagingURL = finalURL
            .deletingPathExtension()
            .appendingPathExtension("recording.mp4")
        var suffix = 2
        while FileManager.default.fileExists(atPath: finalURL.path)
            || FileManager.default.fileExists(atPath: stagingURL.path) {
            finalURL = directory
                .appendingPathComponent("\(baseName) \(suffix)")
                .appendingPathExtension("m4a")
            stagingURL = finalURL
                .deletingPathExtension()
                .appendingPathExtension("recording.mp4")
            suffix += 1
        }
        return (stagingURL, finalURL)
    }

    nonisolated static func sanitizedRecordingName(
        _ proposedName: String,
        fallback: String
    ) -> String {
        var name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".m4a") {
            name.removeLast(4)
        }
        let invalidCharacters = CharacterSet.controlCharacters
            .union(CharacterSet(charactersIn: "/:"))
        name = name.unicodeScalars.map {
            invalidCharacters.contains($0) ? "-" : String($0)
        }.joined()
        name = name.trimmingCharacters(
            in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        )
        name = String(name.prefix(120))
        return name.isEmpty ? fallback : name
    }

    private func applyRecordingName(to outputURL: URL) throws -> URL {
        let fallback = outputURL.deletingPathExtension().lastPathComponent
        let baseName = Self.sanitizedRecordingName(recordingName, fallback: fallback)
        let directory = outputURL.deletingLastPathComponent()
        var destination = directory
            .appendingPathComponent(baseName)
            .appendingPathExtension("m4a")
        if destination.standardizedFileURL == outputURL.standardizedFileURL {
            return outputURL
        }

        var suffix = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = directory
                .appendingPathComponent("\(baseName) \(suffix)")
                .appendingPathExtension("m4a")
            suffix += 1
        }
        try FileManager.default.moveItem(at: outputURL, to: destination)
        recordingName = destination.deletingPathExtension().lastPathComponent
        return destination
    }
}

struct WaveformView: View {
    let samples: [Float]
    let color: Color

    var body: some View {
        Canvas { context, size in
            guard !samples.isEmpty else { return }
            let spacing: CGFloat = 2
            let totalSpacing = spacing * CGFloat(samples.count - 1)
            let barWidth = max(1, (size.width - totalSpacing) / CGFloat(samples.count))

            for (index, sample) in samples.enumerated() {
                let level = min(max(CGFloat(sample), 0), 1)
                let height = max(3, level * size.height)
                let rect = CGRect(
                    x: CGFloat(index) * (barWidth + spacing),
                    y: (size.height - height) / 2,
                    width: barWidth,
                    height: height
                )
                context.fill(
                    Path(roundedRect: rect, cornerRadius: min(2, barWidth / 2)),
                    with: .color(color.opacity(level > 0 ? 0.9 : 0.2))
                )
            }
        }
        .frame(height: 28)
        .padding(.horizontal, 6)
        .background(
            Color.primary.opacity(0.06),
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .stroke(color.opacity(0.18), lineWidth: 1)
        }
    }
}

struct AudioMeterRow: View {
    let label: String
    let samples: [Float]
    let color: Color
    let isRecording: Bool
    let isPaused: Bool
    let isAvailable: Bool

    private var state: String {
        guard isRecording else { return "Idle" }
        guard !isPaused else { return "Paused" }
        guard isAvailable else { return "Unavailable" }
        return samples.suffix(8).max() ?? 0 > 0.08 ? "Signal" : "Quiet"
    }

    private var isActive: Bool {
        isRecording && !isPaused && isAvailable
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(state)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            WaveformView(
                samples: samples,
                color: isActive ? color : .gray
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(state)
    }
}

struct NativeFileDragArea<Content: View>: View {
    let url: URL
    let toolTip: String?
    let onDoubleClick: (() -> Void)?
    @ViewBuilder let content: () -> Content

    init(
        url: URL,
        toolTip: String? = nil,
        onDoubleClick: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.url = url
        self.toolTip = toolTip
        self.onDoubleClick = onDoubleClick
        self.content = content
    }

    var body: some View {
        content()
            .overlay {
                NativeFileDragOverlay(
                    url: url,
                    toolTip: toolTip,
                    onDoubleClick: onDoubleClick
                )
            }
    }
}

private struct NativeFileDragOverlay: NSViewRepresentable {
    let url: URL
    let toolTip: String?
    let onDoubleClick: (() -> Void)?

    func makeNSView(context: Context) -> FileDragNSView {
        let view = FileDragNSView(url: url, onDoubleClick: onDoubleClick)
        view.toolTip = toolTip
        return view
    }

    func updateNSView(_ nsView: FileDragNSView, context: Context) {
        nsView.fileURL = url
        nsView.onDoubleClick = onDoubleClick
        nsView.toolTip = toolTip
    }
}

private final class FileDragNSView: NSView, NSDraggingSource {
    var fileURL: URL
    var onDoubleClick: (() -> Void)?

    private var mouseDownEvent: NSEvent?
    private var mouseDownPoint: NSPoint = .zero
    private var didStartDrag = false

    init(url: URL, onDoubleClick: (() -> Void)?) {
        self.fileURL = url
        self.onDoubleClick = onDoubleClick
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didStartDrag = false
    }

    override func mouseUp(with event: NSEvent) {
        if !didStartDrag, event.clickCount == 2 {
            onDoubleClick?()
        }
        mouseDownEvent = nil
        didStartDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, let startEvent = mouseDownEvent else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - mouseDownPoint.x, current.y - mouseDownPoint.y) >= 4 else {
            return
        }

        let standardized = fileURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardized.path) else { return }
        didStartDrag = true

        // Writing NSURL directly populates public.file-url and NSFilenamesPboardType
        // just like Finder, which Chrome, Safari, ChatGPT, and Electron drop targets require.
        let draggingItem = NSDraggingItem(pasteboardWriter: standardized as NSURL)
        let image = makeDragImage(for: standardized)
        let dragFrame = NSRect(
            x: current.x - image.size.width / 2,
            y: current.y - image.size.height / 2,
            width: image.size.width,
            height: image.size.height
        )
        draggingItem.setDraggingFrame(dragFrame, contents: image)
        beginDraggingSession(with: [draggingItem], event: startEvent, source: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if let ownMenu = super.menu(for: event) {
            return ownMenu
        }
        var ancestor = superview
        while let view = ancestor {
            if let ancestorMenu = view.menu(for: event) {
                return ancestorMenu
            }
            ancestor = view.superview
        }
        return nil
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        didStartDrag = false
        mouseDownEvent = nil
    }

    private func makeDragImage(for url: URL) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        let title = url.lastPathComponent as NSString
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ]
        let measured = title.size(withAttributes: attributes)
        let textWidth = min(ceil(measured.width), 220)
        let height: CGFloat = 28
        let horizontalPadding: CGFloat = 10
        let iconSize: CGFloat = 16
        let spacing: CGFloat = 6
        let width = horizontalPadding * 2 + iconSize + spacing + textWidth
        let size = NSSize(width: width, height: height)
        let appearance = effectiveAppearance

        return NSImage(size: size, flipped: true) { rect in
            appearance.performAsCurrentDrawingAppearance {
                let pill = NSBezierPath(
                    roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                    xRadius: 8,
                    yRadius: 8
                )
                NSColor.windowBackgroundColor.withAlphaComponent(0.95).setFill()
                pill.fill()
                NSColor.separatorColor.setStroke()
                pill.lineWidth = 1
                pill.stroke()

                let iconRect = NSRect(
                    x: horizontalPadding,
                    y: (height - iconSize) / 2,
                    width: iconSize,
                    height: iconSize
                )
                icon.draw(in: iconRect)

                let textHeight = ceil(measured.height)
                let textRect = NSRect(
                    x: horizontalPadding + iconSize + spacing,
                    y: (height - textHeight) / 2,
                    width: textWidth,
                    height: textHeight
                )
                title.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
            }
            return true
        }
    }
}

struct LastSavedRecordingCard: View {
    let url: URL
    let onOpen: () -> Void
    let onCopyFile: () -> Void
    let onCopyPath: () -> Void
    let onReveal: () -> Void
    let onTranscribe: () -> Void
    let onDismiss: () -> Void

    @State private var copiedToken: String?
    @State private var copyFeedbackTask: Task<Void, Never>?

    private var folderDisplayPath: String {
        MeetingRecorder.displayPath(for: url.deletingLastPathComponent())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                NativeFileDragArea(
                    url: url,
                    toolTip: "Drag into ChatGPT or another app, or double-click to open.\n\(url.path)",
                    onDoubleClick: onOpen
                ) {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Image(systemName: "waveform")
                            .font(.caption)
                            .foregroundStyle(.green)
                        Text(url.lastPathComponent)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        HStack(spacing: 2) {
                            Text("Drag")
                            Image(systemName: "arrow.up.forward.square")
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Saved recording \(url.lastPathComponent), draggable")

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Hide")
                .accessibilityLabel("Hide saved recording")
            }

            Text(folderDisplayPath)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(url.path)

            HStack(spacing: 8) {
                Button {
                    onCopyFile()
                    flashCopied("file")
                } label: {
                    Label(
                        copiedToken == "file" ? "Copied" : "Copy file",
                        systemImage: copiedToken == "file" ? "checkmark" : "doc.on.clipboard"
                    )
                    .font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .tint(copiedToken == "file" ? .green : nil)
                .help("Copy audio file so you can paste (⌘V) directly into ChatGPT or other apps")

                Button {
                    onCopyPath()
                    flashCopied("path")
                } label: {
                    Label(
                        copiedToken == "path" ? "Copied" : "Copy path",
                        systemImage: copiedToken == "path" ? "checkmark" : "doc.on.doc"
                    )
                    .font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .tint(copiedToken == "path" ? .green : nil)
                .help("Copy full path: \(url.path)")

                Spacer(minLength: 0)

                Button(action: onTranscribe) {
                    Image(systemName: "text.bubble")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Transcribe locally")
                .accessibilityLabel("Transcribe locally")

                Button(action: onReveal) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .accessibilityLabel("Show in Finder")
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.1), lineWidth: 1)
        }
        .contextMenu {
            Button("Open", action: onOpen)
            Button("Copy File (Paste into ChatGPT / Apps)") {
                onCopyFile()
                flashCopied("file")
            }
            Button("Copy Path") {
                onCopyPath()
                flashCopied("path")
            }
            Divider()
            Button("Transcribe", action: onTranscribe)
            Button("Show in Finder", action: onReveal)
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
        }
    }

    private func flashCopied(_ token: String) {
        copyFeedbackTask?.cancel()
        copiedToken = token
        copyFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            if copiedToken == token {
                copiedToken = nil
            }
        }
    }
}

struct RecordingsView: View {
    @ObservedObject var recorder: MeetingRecorder
    @ObservedObject var transcription: LocalTranscription
    let onBack: () -> Void
    let onTranscribe: (URL) -> Void
    @State private var files: [RecordedFile] = []
    @State private var errorMessage: String?
    @State private var copiedToken: String?
    @State private var copyFeedbackTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    onBack()
                } label: {
                    Label("Record", systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)

                Text("Recordings")
                    .font(.headline)
                Spacer()
                Button {
                    reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh files")
                .accessibilityLabel("Refresh files")

                Button("Open in Finder") { recorder.openRecordingsFolder() }
            }

            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(recorder.recordingsDirectoryDisplayPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                Button {
                    if let directory = recorder.recordingsDirectoryURL() {
                        recorder.copyPathToClipboard(directory)
                        flashCopied("folder-path")
                    }
                } label: {
                    Label(
                        copiedToken == "folder-path" ? "Copied" : "Copy path",
                        systemImage: copiedToken == "folder-path" ? "checkmark" : "doc.on.doc"
                    )
                    .font(.caption2)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(copiedToken == "folder-path" ? .green : .secondary)
                .help("Copy recordings folder path")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(0.05))
            )

            Text("Drag any audio row or transcript directly into ChatGPT or other apps, or copy its file (⌘V) or path.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let errorMessage {
                ContentUnavailableView(
                    "Could not load recordings",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
            } else if files.isEmpty {
                ContentUnavailableView(
                    "No recordings yet",
                    systemImage: "waveform",
                    description: Text("Your recordings and transcripts will appear here.")
                )
            } else {
                List(files) { file in
                    let fileCopyToken = "file:\(file.url.path)"
                    let pathCopyToken = "path:\(file.url.path)"

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            NativeFileDragArea(
                                url: file.url,
                                toolTip: file.isRecoveryFile
                                    ? "Untrimmed recovery capture (may include paused audio).\nDrag to share or double-click to open.\n\(file.url.path)"
                                    : "Drag into ChatGPT or another app, or double-click to open.\n\(file.url.path)",
                                onDoubleClick: { recorder.openRecordingFile(file.url) }
                            ) {
                                HStack(spacing: 8) {
                                    Image(systemName: "line.3.horizontal")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)

                                    Image(systemName: iconName(for: file.url))
                                        .font(.title3)
                                        .foregroundStyle(file.isRecoveryFile ? .orange : .secondary)
                                        .frame(width: 22)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(file.url.lastPathComponent)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if file.isRecoveryFile {
                                            Text("Recovery · untrimmed, may include paused audio")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.orange)
                                        }
                                        Text("\(file.modifiedAt.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: Int64(file.byteCount), countStyle: .file))")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer(minLength: 4)

                                    HStack(spacing: 3) {
                                        Text("Drag")
                                        Image(systemName: "arrow.up.forward.square")
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        Capsule()
                                            .fill(Color.primary.opacity(0.06))
                                    )
                                }
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel(
                                file.isRecoveryFile
                                    ? "Recovery recording \(file.url.lastPathComponent), untrimmed and may include paused audio, draggable"
                                    : "Recording \(file.url.lastPathComponent), draggable"
                            )

                            Button {
                                if recorder.copyFileToClipboard(file.url) {
                                    flashCopied(fileCopyToken)
                                }
                            } label: {
                                Image(
                                    systemName: copiedToken == fileCopyToken
                                        ? "checkmark"
                                        : "doc.on.clipboard"
                                )
                                .foregroundStyle(copiedToken == fileCopyToken ? .green : .secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Copy file (paste with ⌘V into ChatGPT or other apps)")
                            .accessibilityLabel("Copy \(file.url.lastPathComponent) file")

                            Button {
                                recorder.copyPathToClipboard(file.url)
                                flashCopied(pathCopyToken)
                            } label: {
                                Image(
                                    systemName: copiedToken == pathCopyToken
                                        ? "checkmark"
                                        : "doc.on.doc"
                                )
                                .foregroundStyle(copiedToken == pathCopyToken ? .green : .secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Copy path: \(file.url.path)")
                            .accessibilityLabel("Copy path for \(file.url.lastPathComponent)")

                            Button {
                                requestTranscription(file.url)
                            } label: {
                                Image(
                                    systemName: file.transcriptURL == nil
                                        ? "text.bubble"
                                        : "arrow.triangle.2.circlepath"
                                )
                            }
                            .buttonStyle(.borderless)
                            .disabled(transcription.isTranscribing)
                            .help(
                                file.transcriptURL != nil
                                    ? "Transcribe again"
                                    : (transcription.isReady
                                        ? "Transcribe locally"
                                        : "Set up local transcription")
                            )
                            .accessibilityLabel(
                                file.transcriptURL == nil
                                    ? "Transcribe \(file.url.lastPathComponent)"
                                    : "Transcribe \(file.url.lastPathComponent) again"
                            )

                            Button {
                                recorder.revealRecordingFile(file.url)
                            } label: {
                                Image(systemName: "magnifyingglass")
                            }
                            .buttonStyle(.borderless)
                            .help("Show in Finder")
                            .accessibilityLabel("Show \(file.url.lastPathComponent) in Finder")
                        }
                        .contextMenu {
                            Button("Open") { recorder.openRecordingFile(file.url) }
                            Button("Copy File (Paste into ChatGPT / Apps)") {
                                if recorder.copyFileToClipboard(file.url) {
                                    flashCopied(fileCopyToken)
                                }
                            }
                            Button("Copy Path") {
                                recorder.copyPathToClipboard(file.url)
                                flashCopied(pathCopyToken)
                            }
                            Divider()
                            if let transcriptURL = file.transcriptURL {
                                Button("Open transcript") {
                                    recorder.openRecordingFile(transcriptURL)
                                }
                                Button("Transcribe again") { requestTranscription(file.url) }
                                    .disabled(transcription.isTranscribing)
                            } else {
                                Button("Transcribe") { requestTranscription(file.url) }
                                    .disabled(transcription.isTranscribing)
                            }
                            Button("Show in Finder") { recorder.revealRecordingFile(file.url) }
                        }

                        if let transcriptURL = file.transcriptURL {
                            NativeFileDragArea(
                                url: transcriptURL,
                                toolTip: "Drag into ChatGPT or another app, or double-click to open.\n\(transcriptURL.path)",
                                onDoubleClick: { recorder.openRecordingFile(transcriptURL) }
                            ) {
                                HStack(spacing: 7) {
                                    Image(systemName: "doc.text.fill")
                                    Text(transcriptURL.lastPathComponent)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    Text("Drag")
                                    Image(systemName: "arrow.up.forward.square")
                                }
                                .font(.caption)
                                .foregroundStyle(.blue)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color.blue.opacity(0.09))
                                )
                                .contentShape(Rectangle())
                            }
                            .padding(.leading, 34)
                            .contextMenu {
                                Button("Open transcript") {
                                    recorder.openRecordingFile(transcriptURL)
                                }
                                Button("Copy File") {
                                    _ = recorder.copyFileToClipboard(transcriptURL)
                                }
                                Button("Copy Path") {
                                    recorder.copyPathToClipboard(transcriptURL)
                                }
                                Divider()
                                Button("Show in Finder") {
                                    recorder.revealRecordingFile(transcriptURL)
                                }
                                Button("Transcribe again") { requestTranscription(file.url) }
                                    .disabled(transcription.isTranscribing)
                            }
                            .accessibilityLabel("Transcript \(transcriptURL.lastPathComponent), draggable")
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.inset)
            }

            if transcription.isTranscribing {
                VStack(alignment: .leading, spacing: 5) {
                    ProgressView(value: transcription.transcriptionProgress)
                    HStack {
                        Text(transcription.status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int(transcription.transcriptionProgress * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button("Cancel") { transcription.cancelTranscription() }
                            .controlSize(.small)
                            .disabled(transcription.isCancellingTranscription)
                    }
                }
            } else if transcription.lastOutputURL != nil {
                Text(transcription.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 560, height: 400)
        .onAppear { reload() }
        .onDisappear { copyFeedbackTask?.cancel() }
        .onChange(of: transcription.isTranscribing) { wasTranscribing, isTranscribing in
            if wasTranscribing, !isTranscribing { reload() }
        }
    }

    private func reload() {
        do {
            files = try recorder.recordedFiles()
            errorMessage = nil
        } catch {
            files = []
            errorMessage = error.localizedDescription
        }
    }

    private func flashCopied(_ token: String) {
        copyFeedbackTask?.cancel()
        copiedToken = token
        copyFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            if copiedToken == token {
                copiedToken = nil
            }
        }
    }

    private func iconName(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp4":
            return "lifepreserver"
        default:
            return "waveform"
        }
    }

    private func requestTranscription(_ url: URL) {
        onTranscribe(url)
    }
}

struct ContentView: View {
    private enum Screen {
        case recorder
        case recordings
        case transcription(URL)
    }

    @ObservedObject var recorder: MeetingRecorder
    @ObservedObject var transcription: LocalTranscription
    let checkForUpdates: () -> Void
    @State private var screen = Screen.recorder
    @State private var didHandleLaunchPermissionAction = false

    private var canRelaunch: Bool {
        !recorder.isRecording
            && !recorder.isBusy
            && !transcription.isTranscribing
            && !transcription.isDownloading
    }

    var body: some View {
        Group {
            switch screen {
            case .recorder:
                recorderView
            case .recordings:
                RecordingsView(
                    recorder: recorder,
                    transcription: transcription,
                    onBack: { screen = .recorder },
                    onTranscribe: { screen = .transcription($0) }
                )
            case .transcription(let audioURL):
                TranscriptionView(
                    transcription: transcription,
                    audioURL: audioURL,
                    onBack: { screen = .recordings },
                    onFinished: {
                        if case .transcription = screen {
                            screen = .recordings
                        }
                    }
                )
            }
        }
        .task {
            if !didHandleLaunchPermissionAction {
                didHandleLaunchPermissionAction = true
                if recorder.handleLaunchPermissionArguments() {
                    return
                }
            }
            await recorder.reloadSources()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            recorder.refreshSystemAudioPermission()
        }
    }

    private var recorderView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if recorder.systemAudioPermissionNeedsRestart {
                HStack(spacing: 8) {
                    Label("Permission enabled", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Relaunch") { recorder.relaunchAfterPermissionChange() }
                        .controlSize(.small)
                        .disabled(!canRelaunch)
                }
            } else if !recorder.hasSystemAudioPermission {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(recorder.systemAudioPermissionHint)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button {
                            recorder.openSystemAudioSettings()
                        } label: {
                            Image(systemName: "gear")
                        }
                        .buttonStyle(.borderless)
                        .help("Open System Settings")
                        .accessibilityLabel("Open System Settings")
                    }

                    HStack(spacing: 6) {
                        Button("Allow") { recorder.requestSystemAudioPermission() }
                            .controlSize(.small)
                            .disabled(recorder.isRecording || recorder.isBusy)

                        Button("Relaunch") { recorder.relaunchAfterPermissionChange() }
                            .controlSize(.small)
                            .disabled(!canRelaunch)
                            .help("Relaunch Record after toggling System Audio Recording in System Settings")

                        if recorder.isAdHocSigned {
                            Button("Reset & Relaunch") {
                                recorder.resetSystemAudioPermissionAndRelaunch()
                            }
                            .controlSize(.small)
                            .disabled(!canRelaunch)
                            .help("Clear stale System Audio Recording permission from an older ad-hoc build and reopen Record")
                        }
                    }
                }
            }

            if recorder.microphonePermissionDenied {
                HStack(spacing: 8) {
                    Text("Microphone access is required.")
                        .font(.caption)
                    Spacer()
                    Button("Settings") { recorder.openMicrophoneSettings() }
                        .controlSize(.small)
                }
            }

            VStack(spacing: 8) {
                AudioMeterRow(
                    label: "Audio",
                    samples: recorder.meetingWaveform,
                    color: .green,
                    isRecording: recorder.isRecording,
                    isPaused: recorder.isPaused,
                    isAvailable: recorder.isMeteringAvailable
                )
                AudioMeterRow(
                    label: "Microphone",
                    samples: recorder.microphoneWaveform,
                    color: .blue,
                    isRecording: recorder.isRecording,
                    isPaused: recorder.isPaused,
                    isAvailable: recorder.isMeteringAvailable
                )
            }

            HStack(spacing: 8) {
                Picker("Source", selection: $recorder.selectedSourceID) {
                    ForEach(recorder.sources) { source in
                        Text(source.name).tag(source.id)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity)
                .help(
                    recorder.selectedSource.processID == nil
                        ? "Record all system audio"
                        : "Records all audio from this app; browser tabs cannot be separated"
                )
                .disabled(
                    recorder.isRecording
                        || recorder.isBusy
                        || !recorder.hasSystemAudioPermission
                        || recorder.systemAudioPermissionNeedsRestart
                )

                Button {
                    Task { await recorder.reloadSources() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh running apps")
                .accessibilityLabel("Refresh audio sources")
                .disabled(
                    recorder.isRecording
                        || recorder.isBusy
                        || !recorder.hasSystemAudioPermission
                        || recorder.systemAudioPermissionNeedsRestart
                )
            }

            if recorder.isRecording {
                HStack(spacing: 6) {
                    Label("Name", systemImage: "pencil")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Recording name", text: $recorder.recordingName)
                        .textFieldStyle(.roundedBorder)
                        .disabled(recorder.isBusy)
                        .accessibilityLabel("Recording name")
                }

                HStack(spacing: 8) {
                    Text(recorder.elapsedText)
                        .font(.system(.callout, design: .monospaced).weight(.medium))
                        .foregroundStyle(recorder.isPaused ? .secondary : .primary)
                        .accessibilityLabel("Recorded time")
                        .accessibilityValue(recorder.elapsedText)

                    Spacer()

                    Button {
                        if recorder.isPaused {
                            recorder.resume()
                        } else {
                            recorder.pause()
                        }
                    } label: {
                        Label(
                            recorder.isPaused ? "Resume" : "Pause",
                            systemImage: recorder.isPaused ? "play.fill" : "pause.fill"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(recorder.isBusy || recorder.stopNeedsRetry)

                    Button {
                        Task { await recorder.stop() }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.red)
                    .disabled(recorder.isBusy)
                }
            } else {
                HStack {
                    Spacer()
                    Button {
                        Task { await recorder.start() }
                    } label: {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(.red)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(
                        recorder.isBusy
                            || !recorder.hasSystemAudioPermission
                            || recorder.systemAudioPermissionNeedsRestart
                    )
                    .keyboardShortcut(.space, modifiers: [])
                    .help("Start recording")
                    .accessibilityLabel("Record")
                    Spacer()
                }

                if let savedURL = recorder.availableLastSavedRecordingURL {
                    LastSavedRecordingCard(
                        url: savedURL,
                        onOpen: { recorder.openRecordingFile(savedURL) },
                        onCopyFile: { _ = recorder.copyFileToClipboard(savedURL) },
                        onCopyPath: { recorder.copyPathToClipboard(savedURL) },
                        onReveal: { recorder.revealRecordingFile(savedURL) },
                        onTranscribe: { screen = .transcription(savedURL) },
                        onDismiss: { recorder.dismissLastSavedRecording() }
                    )
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(recorder.status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    screen = .recordings
                } label: {
                    Image(systemName: "folder")
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Show recordings (\(recorder.recordingsDirectoryDisplayPath))")
                .accessibilityLabel("Show recordings")

                Button(action: checkForUpdates) {
                    Image(systemName: "arrow.down.app")
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Check for updates")
                .accessibilityLabel("Check for updates")
            }
        }
        .padding(12)
        .frame(width: 300)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var recorder: MeetingRecorder?
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    func checkForUpdates() {
        updaterController.checkForUpdates(nil)
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if !flag {
            sender.windows.first?.makeKeyAndOrderFront(nil)
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let recorder, recorder.isRecording else { return .terminateNow }
        guard !recorder.isBusy else { return .terminateCancel }
        Task {
            let stopped = await recorder.stop()
            sender.reply(toApplicationShouldTerminate: stopped)
        }
        return .terminateLater
    }
}

struct MeetingAudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var recorder = MeetingRecorder()
    @StateObject private var transcription = LocalTranscription()

    var body: some Scene {
        WindowGroup {
            ContentView(
                recorder: recorder,
                transcription: transcription,
                checkForUpdates: appDelegate.checkForUpdates
            )
                .onAppear { appDelegate.recorder = recorder }
        }
        .windowResizability(.contentSize)
    }
}
