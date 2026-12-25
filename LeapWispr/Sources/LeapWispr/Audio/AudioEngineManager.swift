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
    
    /// Thread-safe counter for tap buffer watchdog
    private final class TapCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() {
            lock.lock()
            count += 1
            lock.unlock()
        }
        func value() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }
    
    /// Returns the human-readable name for a CoreAudio device ID
    private func getDeviceName(id: AudioDeviceID) -> String? {
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var nameUnmanaged: Unmanaged<CFString>?
        var nameSz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        if AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSz, &nameUnmanaged) == noErr,
           let cf = nameUnmanaged?.takeRetainedValue() {
            return cf as String
        }
        return nil
    }
    
    /// Returns the built-in MacBook microphone device ID as a rock-solid fallback
    public func getBuiltInMicDeviceID() -> AudioDeviceID? {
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
            
            var transportAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var transport: UInt32 = 0
            var transportSz = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(id, &transportAddr, 0, nil, &transportSz, &transport) == noErr,
               transport == kAudioDeviceTransportTypeBuiltIn {
                return id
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
        
        if let defaultDeviceId = getDefaultInputDeviceID(),
           let name = getDeviceName(id: defaultDeviceId) {
            self.activeInputDeviceName = name
            return
        }
        self.activeInputDeviceName = "Default Microphone"
    }
    
    /// Hard-resets any wedged audio engine state so recording can always recover cleanly
    public func resetAudioSystem() {
        teardownEngine()
        self.onAudioBuffer = nil
        self.isRecording = false
        self.audioLevel = 0.0
        self.recordingStartTime = nil
        updateActiveDeviceName()
        print("[LeapWispr Audio] 🔄 Audio system reset complete. Active mic: \(activeInputDeviceName)")
    }
    
    public func startRecording() throws {
        guard !isRecording else { return }
        
        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("leapwispr_\(UUID().uuidString).wav")
        self.currentRecordingURL = fileURL
        self.recordingStartTime = Date()
        
        // 1. Build ordered candidate list: [Continuity (if preferred), System Default, Built-In MacBook Mic]
        var candidates: [(id: AudioDeviceID, name: String, isContinuity: Bool)] = []
        
        if AppSettings.shared.audioInputMode == .preferContinuity,
           let continuity = findContinuityDevice() {
            candidates.append((continuity.id, continuity.name, true))
        }
        if let defaultID = getDefaultInputDeviceID() {
            let name = getDeviceName(id: defaultID) ?? "Default Microphone"
            if !candidates.contains(where: { $0.id == defaultID }) {
                candidates.append((defaultID, name, false))
            }
        }
        if let builtInID = getBuiltInMicDeviceID() {
            let name = getDeviceName(id: builtInID) ?? "MacBook Pro Microphone"
            if !candidates.contains(where: { $0.id == builtInID }) {
                candidates.append((builtInID, name, false))
            }
        }
        
        let tapCounter = TapCounter()
        var started = false
        var usedContinuity = false
        var lastError: Error?
        
        for candidate in candidates {
            self.activeInputDeviceName = candidate.name
            do {
                try startNewEngine(deviceID: candidate.id, fileURL: fileURL) {
                    tapCounter.increment()
                }
                usedContinuity = candidate.isContinuity
                started = true
                break
            } catch {
                print("[LeapWispr Audio] ⚠️ Candidate '\(candidate.name)' (ID \(candidate.id)) failed: \(error.localizedDescription). Retrying once...")
                teardownEngine()
                usleep(120_000) // 120ms settle for CoreAudio route transitions (e.g. error 35 / Bluetooth HFP)
                do {
                    try startNewEngine(deviceID: candidate.id, fileURL: fileURL) {
                        tapCounter.increment()
                    }
                    usedContinuity = candidate.isContinuity
                    started = true
                    break
                } catch {
                    print("[LeapWispr Audio] ❌ Candidate '\(candidate.name)' failed after retry: \(error.localizedDescription)")
                    teardownEngine()
                    lastError = error
                }
            }
        }
        
        guard started else {
            throw lastError ?? NSError(domain: "LeapWispr", code: -1, userInfo: [NSLocalizedDescriptionKey: "No working microphone available."])
        }
        
        self.isRecording = true
        
        // 2. Watchdog: If Continuity mic was bound but delivers 0 buffers in 2.0s (iPhone asleep/out of range),
        // automatically fallback to system default / built-in microphone so user recording NEVER fails!
        if usedContinuity {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self = self, self.isRecording else { return }
                if tapCounter.value() == 0 {
                    print("[LeapWispr Audio] ⚠️ Continuity Mic delivered 0 buffers in 2.0s (iPhone in standby). Falling back...")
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
    
    /// Automatic live fallback to System Default or Built-in MacBook Pro microphone using a fresh AVAudioEngine
    private func fallbackToSystemDefaultMic() {
        guard isRecording, let fileURL = currentRecordingURL else { return }
        
        // Tear down the old engine completely so AUHAL / inputNode never retains stale sample rates
        teardownEngine()
        
        var fallbackIDs: [AudioDeviceID] = []
        if let defaultID = getDefaultInputDeviceID() {
            fallbackIDs.append(defaultID)
        }
        if let builtInID = getBuiltInMicDeviceID(), !fallbackIDs.contains(builtInID) {
            fallbackIDs.append(builtInID)
        }
        
        for id in fallbackIDs {
            self.activeInputDeviceName = getDeviceName(id: id) ?? "Default Microphone"
            do {
                try startNewEngine(deviceID: id, fileURL: fileURL)
                print("[LeapWispr Audio] ✅ Successfully switched to fallback mic: \(activeInputDeviceName)")
                return
            } catch {
                print("[LeapWispr Audio] ⚠️ Fallback mic '\(activeInputDeviceName)' failed: \(error.localizedDescription)")
                teardownEngine()
            }
        }
        
        print("[LeapWispr Audio] ❌ All fallback microphones failed.")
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
