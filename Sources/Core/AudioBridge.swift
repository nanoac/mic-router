import AudioToolbox
import CoreAudio
import Foundation
import os.lock

/// Low-latency, zero-dependency CoreAudio passthrough bridge that copies audio from
/// any physical input device (e.g. 16 kHz USB webcam mic) to a virtual loopback output
/// device (e.g. 48 kHz MiRemoteV 2ch) without touching the system default input/output
/// and without creating a `CADefaultDeviceAggregate`.
public final class AudioBridge {
    public var onLog: ((String) -> Void)?
    public private(set) var isRunning = false
    public private(set) var sourceDeviceName: String?
    public private(set) var targetDeviceName: String?

    private var inputUnit: AudioUnit?
    private var outputUnit: AudioUnit?

    // Shared audio-thread state (no allocations or Swift ARC inside RT callbacks)
    private let state = BridgeRTState()

    public init() {}

    deinit {
        stop(fadeOut: false)
    }

    /// Starts bridging `sourceID` (input) -> `targetID` (output).
    @discardableResult
    public func start(source: AudioInputDevice, target: AudioInputDevice) -> Bool {
        if isRunning {
            stop(fadeOut: false)
        }

        // 1. Setup Input-only AUHAL bound to physical source device
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            onLog?("AudioBridge ERROR: HALOutput component not found")
            return false
        }

        var inUnit: AudioUnit?
        var status = AudioComponentInstanceNew(comp, &inUnit)
        guard status == noErr, let inAU = inUnit else {
            onLog?("AudioBridge ERROR: failed to create input AU (\(status))")
            return false
        }

        var enableIO: UInt32 = 1
        var disableIO: UInt32 = 0
        status = AudioUnitSetProperty(inAU, kAudioOutputUnitProperty_EnableIO,
                                      kAudioUnitScope_Input, 1, &enableIO, UInt32(MemoryLayout<UInt32>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            onLog?("AudioBridge ERROR: enable input IO failed (\(status))")
            return false
        }
        status = AudioUnitSetProperty(inAU, kAudioOutputUnitProperty_EnableIO,
                                      kAudioUnitScope_Output, 0, &disableIO, UInt32(MemoryLayout<UInt32>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            onLog?("AudioBridge ERROR: disable input-unit output IO failed (\(status))")
            return false
        }

        var srcDevID = source.id
        status = AudioUnitSetProperty(inAU, kAudioOutputUnitProperty_CurrentDevice,
                                      kAudioUnitScope_Global, 0, &srcDevID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            onLog?("AudioBridge ERROR: bind input device '\(source.name)' failed (\(status))")
            return false
        }

        var hwInFormat = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioUnitGetProperty(inAU, kAudioUnitProperty_StreamFormat,
                                      kAudioUnitScope_Input, 1, &hwInFormat, &propSize)
        guard status == noErr, hwInFormat.mSampleRate > 0, hwInFormat.mChannelsPerFrame > 0 else {
            AudioComponentInstanceDispose(inAU)
            onLog?("AudioBridge ERROR: get hardware input format failed (\(status))")
            return false
        }

        // Request interleaved Float32 at native sample rate & native channel count to avoid format rejection
        var clientInFormat = makeFloat32InterleavedFormat(
            sampleRate: hwInFormat.mSampleRate,
            channels: hwInFormat.mChannelsPerFrame
        )
        status = AudioUnitSetProperty(inAU, kAudioUnitProperty_StreamFormat,
                                      kAudioUnitScope_Output, 1, &clientInFormat,
                                      UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            onLog?("AudioBridge ERROR: set client input format failed (\(status))")
            return false
        }

        // 2. Setup Output-only AUHAL bound to virtual target device (e.g. MiRemoteV 2ch)
        var outUnit: AudioUnit?
        status = AudioComponentInstanceNew(comp, &outUnit)
        guard status == noErr, let outAU = outUnit else {
            AudioComponentInstanceDispose(inAU)
            onLog?("AudioBridge ERROR: failed to create output AU (\(status))")
            return false
        }

        status = AudioUnitSetProperty(outAU, kAudioOutputUnitProperty_EnableIO,
                                      kAudioUnitScope_Output, 0, &enableIO, UInt32(MemoryLayout<UInt32>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: enable output IO failed (\(status))")
            return false
        }
        status = AudioUnitSetProperty(outAU, kAudioOutputUnitProperty_EnableIO,
                                      kAudioUnitScope_Input, 1, &disableIO, UInt32(MemoryLayout<UInt32>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: disable output-unit input IO failed (\(status))")
            return false
        }

        var dstDevID = target.id
        status = AudioUnitSetProperty(outAU, kAudioOutputUnitProperty_CurrentDevice,
                                      kAudioUnitScope_Global, 0, &dstDevID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: bind output device '\(target.name)' failed (\(status))")
            return false
        }

        var hwOutFormat = AudioStreamBasicDescription()
        propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioUnitGetProperty(outAU, kAudioUnitProperty_StreamFormat,
                                      kAudioUnitScope_Output, 0, &hwOutFormat, &propSize)
        guard status == noErr, hwOutFormat.mSampleRate > 0, hwOutFormat.mChannelsPerFrame > 0 else {
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: get hardware output format failed (\(status))")
            return false
        }

        var clientOutFormat = makeFloat32InterleavedFormat(
            sampleRate: hwOutFormat.mSampleRate,
            channels: hwOutFormat.mChannelsPerFrame
        )
        status = AudioUnitSetProperty(outAU, kAudioUnitProperty_StreamFormat,
                                      kAudioUnitScope_Input, 0, &clientOutFormat,
                                      UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: set client output format failed (\(status))")
            return false
        }

        // 3. Configure RT state & callbacks
        state.configure(
            inputUnit: inAU,
            inSampleRate: hwInFormat.mSampleRate,
            inChannels: Int(hwInFormat.mChannelsPerFrame),
            outSampleRate: hwOutFormat.mSampleRate,
            outChannels: Int(hwOutFormat.mChannelsPerFrame)
        )

        let refCon = Unmanaged.passUnretained(state).toOpaque()

        var inCallback = AURenderCallbackStruct(
            inputProc: bridgeInputCallback,
            inputProcRefCon: refCon
        )
        status = AudioUnitSetProperty(inAU, kAudioOutputUnitProperty_SetInputCallback,
                                      kAudioUnitScope_Global, 0, &inCallback,
                                      UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: set input callback failed (\(status))")
            return false
        }

        var outCallback = AURenderCallbackStruct(
            inputProc: bridgeOutputCallback,
            inputProcRefCon: refCon
        )
        status = AudioUnitSetProperty(outAU, kAudioUnitProperty_SetRenderCallback,
                                      kAudioUnitScope_Input, 0, &outCallback,
                                      UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: set output callback failed (\(status))")
            return false
        }

        // 4. Initialize & start both units (output first so it drains immediately as input arrives)
        status = AudioUnitInitialize(inAU)
        guard status == noErr else {
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: init input AU failed (\(status))")
            return false
        }
        status = AudioUnitInitialize(outAU)
        guard status == noErr else {
            AudioUnitUninitialize(inAU)
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: init output AU failed (\(status))")
            return false
        }

        status = AudioOutputUnitStart(outAU)
        guard status == noErr else {
            AudioUnitUninitialize(inAU)
            AudioUnitUninitialize(outAU)
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: start output AU failed (\(status))")
            return false
        }

        status = AudioOutputUnitStart(inAU)
        guard status == noErr else {
            AudioOutputUnitStop(outAU)
            AudioUnitUninitialize(inAU)
            AudioUnitUninitialize(outAU)
            AudioComponentInstanceDispose(inAU)
            AudioComponentInstanceDispose(outAU)
            onLog?("AudioBridge ERROR: start input AU failed (\(status))")
            return false
        }

        self.inputUnit = inAU
        self.outputUnit = outAU
        self.sourceDeviceName = source.name
        self.targetDeviceName = target.name
        self.isRunning = true

        onLog?(String(
            format: "AudioBridge started: '%@' (%.0fHz/%dch) -> '%@' (%.0fHz/%dch)",
            source.name, hwInFormat.mSampleRate, hwInFormat.mChannelsPerFrame,
            target.name, hwOutFormat.mSampleRate, hwOutFormat.mChannelsPerFrame
        ))
        return true
    }

    public func stop(fadeOut: Bool = true) {
        guard isRunning else { return }
        isRunning = false

        if fadeOut {
            // Trigger 6ms fade-out ramp inside output callback so there is zero click
            state.beginFadeOut()
            Thread.sleep(forTimeInterval: 0.012)
        }

        if let inAU = inputUnit {
            AudioOutputUnitStop(inAU)
            AudioUnitUninitialize(inAU)
            AudioComponentInstanceDispose(inAU)
            inputUnit = nil
        }
        if let outAU = outputUnit {
            AudioOutputUnitStop(outAU)
            AudioUnitUninitialize(outAU)
            AudioComponentInstanceDispose(outAU)
            outputUnit = nil
        }

        let stats = state.snapshotStats()
        onLog?("AudioBridge stopped (inFrames=\(stats.inFrames), outFrames=\(stats.outFrames))")
        sourceDeviceName = nil
        targetDeviceName = nil
    }

    private func makeFloat32InterleavedFormat(sampleRate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        let bytesPerSample = UInt32(MemoryLayout<Float>.size)
        let bytesPerFrame = bytesPerSample * channels
        return AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }
}

// MARK: - Real-Time Audio State & Callbacks

private final class BridgeRTState {
    private let ringCapacity = 32768 // power of 2
    private let ringMask = 32767
    private let ring: UnsafeMutablePointer<Float>
    private let scratchCapacity = 8192
    private let scratch: UnsafeMutablePointer<Float>

    private var lock = os_unfair_lock_s()
    private var readPos: UInt64 = 0
    private var writePos: UInt64 = 0
    private var fracPos: Double = 0.0

    var inputUnit: AudioUnit?
    var inSampleRate: Double = 48000
    var inChannels: Int = 1
    var outSampleRate: Double = 48000
    var outChannels: Int = 2
    var ratio: Double = 1.0
    var maxLatencySamples: UInt64 = 2400

    private var fadeGain: Float = 0.0
    private var fadeStep: Float = 0.004
    private var fadingOut: Bool = false

    private var totalInFrames: UInt64 = 0
    private var totalOutFrames: UInt64 = 0

    init() {
        ring = .allocate(capacity: ringCapacity)
        ring.initialize(repeating: 0, count: ringCapacity)
        scratch = .allocate(capacity: scratchCapacity)
        scratch.initialize(repeating: 0, count: scratchCapacity)
    }

    deinit {
        ring.deallocate()
        scratch.deallocate()
    }

    func configure(inputUnit: AudioUnit, inSampleRate: Double, inChannels: Int,
                   outSampleRate: Double, outChannels: Int) {
        os_unfair_lock_lock(&lock)
        self.inputUnit = inputUnit
        self.inSampleRate = inSampleRate
        self.inChannels = max(1, inChannels)
        self.outSampleRate = outSampleRate
        self.outChannels = max(1, outChannels)
        self.ratio = inSampleRate / outSampleRate
        // Cap queued latency at ~75ms of input audio to prevent drift buildup
        self.maxLatencySamples = max(512, UInt64(inSampleRate * 0.075))
        self.readPos = 0
        self.writePos = 0
        self.fracPos = 0.0
        self.fadeGain = 0.0
        // ~6ms ramp
        self.fadeStep = Float(1.0 / max(1.0, outSampleRate * 0.006))
        self.fadingOut = false
        self.totalInFrames = 0
        self.totalOutFrames = 0
        os_unfair_lock_unlock(&lock)
    }

    func beginFadeOut() {
        os_unfair_lock_lock(&lock)
        fadingOut = true
        os_unfair_lock_unlock(&lock)
    }

    func snapshotStats() -> (inFrames: UInt64, outFrames: UInt64) {
        os_unfair_lock_lock(&lock)
        let res = (totalInFrames, totalOutFrames)
        os_unfair_lock_unlock(&lock)
        return res
    }

    func renderInput(ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                     inTimeStamp: UnsafePointer<AudioTimeStamp>,
                     inNumberFrames: UInt32) -> OSStatus {
        guard let inAU = inputUnit else { return noErr }
        let frames = Int(inNumberFrames)
        let channels = inChannels
        let neededSamples = frames * channels
        guard neededSamples > 0, neededSamples <= scratchCapacity else { return noErr }

        var bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
                mNumberChannels: UInt32(channels),
                mDataByteSize: UInt32(neededSamples * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(scratch)
            )
        )

        let status = AudioUnitRender(inAU, ioActionFlags, inTimeStamp, 1, inNumberFrames, &bufferList)
        guard status == noErr else { return status }

        os_unfair_lock_lock(&lock)
        let invCh = 1.0 / Float(channels)
        var wp = writePos
        for f in 0..<frames {
            var mono: Float = 0
            let base = f * channels
            for c in 0..<channels {
                mono += scratch[base + c]
            }
            ring[Int(wp) & ringMask] = mono * invCh
            wp &+= 1
        }
        writePos = wp
        totalInFrames &+= UInt64(frames)

        // Drop oldest samples if buffer ever grows beyond max latency cap
        let avail = writePos &- readPos
        if avail > maxLatencySamples {
            let targetKeep = maxLatencySamples / 2
            readPos = writePos &- targetKeep
            fracPos = 0.0
        }
        os_unfair_lock_unlock(&lock)
        return noErr
    }

    func renderOutput(inNumberFrames: UInt32, ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let ioData else { return noErr }
        let frames = Int(inNumberFrames)
        let outCh = outChannels
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        guard let firstBuf = abl.first, let rawData = firstBuf.mData else { return noErr }
        let outPtr = rawData.assumingMemoryBound(to: Float.self)

        os_unfair_lock_lock(&lock)
        let step = ratio
        var rp = readPos
        let wp = writePos
        var fp = fracPos
        var gain = fadeGain
        let gStep = fadeStep
        let isOut = fadingOut

        for f in 0..<frames {
            var sample: Float = 0.0
            let avail = wp &- rp
            if avail >= 2 {
                let s0 = ring[Int(rp) & ringMask]
                let s1 = ring[Int(rp &+ 1) & ringMask]
                let t = Float(fp)
                sample = s0 + (s1 - s0) * t

                fp += step
                let advance = UInt64(fp)
                if advance > 0 {
                    fp -= Double(advance)
                    let maxAdv = avail &- 1
                    rp &+= min(advance, maxAdv)
                }
            } else if avail == 1 {
                sample = ring[Int(rp) & ringMask]
            }

            if isOut {
                gain = max(0.0, gain - gStep)
            } else if gain < 1.0 {
                gain = min(1.0, gain + gStep)
            }

            let outSample = sample * gain
            let base = f * outCh
            for c in 0..<outCh {
                outPtr[base + c] = outSample
            }
        }

        readPos = rp
        fracPos = fp
        fadeGain = gain
        totalOutFrames &+= UInt64(frames)
        os_unfair_lock_unlock(&lock)
        return noErr
    }
}

private func bridgeInputCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let state = Unmanaged<BridgeRTState>.fromOpaque(inRefCon).takeUnretainedValue()
    return state.renderInput(ioActionFlags: ioActionFlags, inTimeStamp: inTimeStamp, inNumberFrames: inNumberFrames)
}

private func bridgeOutputCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let state = Unmanaged<BridgeRTState>.fromOpaque(inRefCon).takeUnretainedValue()
    return state.renderOutput(inNumberFrames: inNumberFrames, ioData: ioData)
}
