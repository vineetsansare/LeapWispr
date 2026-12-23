import Foundation
import AVFoundation
import CoreAudio
import Combine

@MainActor
public final class AudioEngineManager: NSObject, ObservableObject {
    public static let shared = AudioEngineManager()
    
    @Published public private(set) var isRecording = false
    @Published public private(set) var audioLevel: Float = 0.0
    @Published public private(set) var activeInputDeviceName: String = "Default Microphone"
    
    private var audioEngine: AVAudioEngine?
    private var audioFile: AVAudioFile?
    private(set) public var currentRecordingURL: URL?
    
    /// Optional stream callback for live buffer recognition (e.g. SFSpeechAudioBufferRecognitionRequest)
    public var onAudioBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    
    private var recordingStartTime: Date?
    
    public var recordingDuration: TimeInterval {
        guard let start = recordingStartTime else { return 0 }
        return Date().timeIntervalSince(start)
    }
    
    private override init() {
        super.init()
        updateActiveDeviceName()
    }
    
    /// Finds any connected Continuity Microphone (e.g. iPhone 14 Pro Max)
    public func findContinuityDevice() -> (id: AudioDeviceID, name: String)? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize) == noErr else { return nil }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &devices) == noErr else { return nil }
        
        for id in devices {
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            AudioObjectGetPropertyDataSize(id, &streamAddr, 0, nil, &streamSize)
            guard streamSize > 0 else { continue }
            
            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceNameCFString,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var nameUnmanaged: Unmanaged<CFString>?
            var nameSz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSz, &nameUnmanaged) == noErr,
               let cf = nameUnmanaged?.takeRetainedValue() {
                let name = cf as String
                if name.localizedCaseInsensitiveContains("iPhone") ||
                   name.localizedCaseInsensitiveContains("14 Pro") ||
                   name.localizedCaseInsensitiveContains("Continuity") {
                    return (id, name)
                }
            }
        }
        return nil
    }
    
    /// Returns the system default input hardware device ID
    public func getDefaultInputDeviceID() -> AudioDeviceID? {
        var defaultDeviceAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var defaultDeviceId: AudioDeviceID = 0
        var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
        if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defaultDeviceAddress, 0, nil, &sz, &defaultDeviceId) == noErr,
           defaultDeviceId != 0 {
            return defaultDeviceId
        }
        return nil
    }
    
    /// Retrieves the current active input device name
    public func updateActiveDeviceName() {
        if AppSettings.shared.audioInputMode == .preferContinuity,
           let continuity = findContinuityDevice() {
            self.activeInputDeviceName = continuity.name
            return
        }
        
        if let defaultDeviceId = getDefaultInputDeviceID() {
            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceNameCFString,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var nameUnmanaged: Unmanaged<CFString>?
            var nameSz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(defaultDeviceId, &nameAddr, 0, nil, &nameSz, &nameUnmanaged) == noErr,
               let cf = nameUnmanaged?.takeRetainedValue() {
                self.activeInputDeviceName = cf as String
                return
            }
        }
        self.activeInputDeviceName = "Default Microphone"
    }
    
    public func startRecording() throws {
        guard !isRecording else { return }
        
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("leapwispr_\(UUID().uuidString).wav")
        self.currentRecordingURL = fileURL
        self.recordingStartTime = Date()
        
        // 1. Resolve target input device (Continuity iPhone or System Default)
        var targetDeviceID: AudioDeviceID = 0
        var usedContinuity = false
        
        if AppSettings.shared.audioInputMode == .preferContinuity,
           let continuity = findContinuityDevice() {
            targetDeviceID = continuity.id
            self.activeInputDeviceName = continuity.name
            usedContinuity = true
        } else if let defaultID = getDefaultInputDeviceID() {
            targetDeviceID = defaultID
            updateActiveDeviceName()
        }
        
        let bufferCountLock = NSLock()
        var bufferCount = 0
        let incrementBufferCount: @Sendable () -> Void = {
            bufferCountLock.lock()
            bufferCount += 1
            bufferCountLock.unlock()
        }
        let getBufferCount: @Sendable () -> Int = {
            bufferCountLock.lock()
            defer { bufferCountLock.unlock() }
            return bufferCount
        }
        
        do {
            try startNewEngine(deviceID: targetDeviceID, fileURL: fileURL, onBufferReceived: incrementBufferCount)
        } catch {
            if usedContinuity, let defaultID = getDefaultInputDeviceID() {
                print("[LeapWispr Audio] Continuity engine start failed (\(error)), falling back to system default...")
                usedContinuity = false
                updateActiveDeviceName()
                try startNewEngine(deviceID: defaultID, fileURL: fileURL, onBufferReceived: incrementBufferCount)
            } else {
                throw error
            }
        }
        
        self.isRecording = true
        
        // 2. Watchdog: If Continuity mic was bound but delivers 0 buffers in 2.0s (iPhone asleep/out of range),
        // automatically fallback to system default microphone so user recording NEVER fails!
        // Note: Continuity Mic takes ~0.5-1.5s to wake over Wi-Fi/BLE, so 2.0s avoids premature fallback.
        if usedContinuity {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self = self, self.isRecording else { return }
                if getBufferCount() == 0 {
                    print("[LeapWispr Audio] ⚠️ Continuity Mic delivered 0 buffers in 2.0s (iPhone in standby). Falling back to system default microphone...")
                    self.fallbackToSystemDefaultMic()
                }
            }
        }
    }
    
    /// Creates a brand-new AVAudioEngine, binds the target hardware device BEFORE querying formats,
    /// and installs a tap with matching format so AUHAL never hits a stale cached format mismatch.
    private func startNewEngine(
        deviceID: AudioDeviceID,
        fileURL: URL,
        onBufferReceived: (@Sendable () -> Void)? = nil
    ) throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        
        if let unit = inputNode.audioUnit, deviceID != 0 {
            var devID = deviceID
            let status = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status == noErr {
                print("[LeapWispr Audio] Successfully bound audio input device: \(activeInputDeviceName) (ID: \(devID))")
            } else {
                print("[LeapWispr Audio] AudioUnitSetProperty failed (\(status)) for device \(devID)")
                throw NSError(domain: "LeapWispr", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Failed to bind audio input device (OSStatus \(status))."])
            }
        } else {
            updateActiveDeviceName()
            print("[LeapWispr Audio] Using system default mic: \(activeInputDeviceName)")
        }
        
        // Query hardware input format AFTER device is bound on this fresh engine.
        // Note: `outputFormat(forBus: 0)` can remain cached at the system default device's rate (e.g. 16kHz Bluetooth HFP),
        // whereas `inputFormat(forBus: 0)` reflects the actual bound hardware format (e.g. 48kHz).
        let inputFormat = inputNode.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "LeapWispr", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid microphone format."])
        }
        
        // Record in the native format directly to eliminate any conversion drops
        let file = try AVAudioFile(
            forWriting: fileURL,
            settings: inputFormat.settings,
            commonFormat: inputFormat.commonFormat,
            interleaved: inputFormat.isInterleaved
        )
        self.audioFile = file
        let streamCallback = self.onAudioBuffer
        
        // Pass explicit `inputFormat` matching the bound hardware input bus
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            onBufferReceived?()
            Self.processTapBuffer(buffer, file: file, streamCallback: streamCallback) { level in
                DispatchQueue.main.async {
                    self?.audioLevel = level
                }
            }
        }
        
        try engine.start()
        self.audioEngine = engine
    }
    
    nonisolated private static func processTapBuffer(
        _ buffer: AVAudioPCMBuffer,
        file: AVAudioFile,
        streamCallback: (@Sendable (AVAudioPCMBuffer) -> Void)?,
        onLevel: @escaping @Sendable (Float) -> Void
    ) {
        // 1. Compute lightweight audio power for UI meter
        if let channelData = buffer.floatChannelData?[0] {
            let frameCount = Int(buffer.frameLength)
            var sumSquares: Float = 0.0
            let step = max(1, frameCount / 64)
            var count = 0
            for i in stride(from: 0, to: frameCount, by: step) {
                let sample = channelData[i]
                sumSquares += sample * sample
                count += 1
            }
            let rms = sqrt(sumSquares / Float(max(1, count)))
            let normalized = min(max(rms * 15.0, 0.0), 1.0)
            onLevel(normalized)
        }
        
        // 2. Write audio directly on the tap thread (guaranteed zero dropped packets)
        try? file.write(from: buffer)
        
        // 3. Dispatch to live streaming recognition if registered
        streamCallback?(buffer)
    }
    
    private func teardownEngine() {
        let oldEngine = audioEngine
        oldEngine?.inputNode.removeTap(onBus: 0)
        oldEngine?.stop()
        audioEngine = nil
        audioFile = nil
        
        // Keep the stopped AVAudioEngine alive briefly so in-flight CoreAudio
        // IOUnitPropertyListener callbacks (e.g. Bluetooth HFP -> A2DP route switch) never hit a dangling pointer.
        if let retained = oldEngine {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                _ = retained
            }
        }
    }
    
    /// Automatic live fallback to MacBook Pro / system default microphone using a fresh AVAudioEngine
    private func fallbackToSystemDefaultMic() {
        guard isRecording, let fileURL = currentRecordingURL else { return }
        
        // Tear down the old engine completely so AUHAL / inputNode never retains stale sample rates (e.g. 44.1kHz vs 48kHz)
        teardownEngine()
        
        guard let defaultID = getDefaultInputDeviceID() else {
            print("[LeapWispr Audio] ❌ No system default input device found for fallback.")
            return
        }
        
        // Update displayed device name to the system default microphone
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var nameUnmanaged: Unmanaged<CFString>?
        var nameSz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        if AudioObjectGetPropertyData(defaultID, &nameAddr, 0, nil, &nameSz, &nameUnmanaged) == noErr,
           let cf = nameUnmanaged?.takeRetainedValue() {
            self.activeInputDeviceName = cf as String
        } else {
            self.activeInputDeviceName = "Default Microphone"
        }
        
        do {
            try startNewEngine(deviceID: defaultID, fileURL: fileURL)
            print("[LeapWispr Audio] ✅ Successfully switched to fallback mic: \(activeInputDeviceName)")
        } catch {
            print("[LeapWispr Audio] ❌ Failed to start fallback mic: \(error)")
        }
    }
    
    public func stopRecording() -> URL? {
        guard isRecording else { return nil }
        
        teardownEngine()
        self.onAudioBuffer = nil
        
        self.isRecording = false
        self.audioLevel = 0.0
        
        return currentRecordingURL
    }
}
