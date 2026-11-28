import AudioToolbox
import CoreAudio
import Foundation

struct IOConfig: Equatable {
    var inputUID: String?      // nil / "" = system default
    var outputUID: String?
    var inputChannel: Int      // 0-based first channel on the input device
    var stereoInput: Bool      // false: mono (Helix 1-in/2-out), true: channel pair (2-in/2-out)
    var bufferFrames: UInt32
}

/// Plain C-style state shared with the real-time thread. No Swift objects, no allocation.
struct RenderContext {
    var hal: AudioUnit?
    var plugin: AudioUnit?
    var inputList: UnsafeMutablePointer<AudioBufferList>?
    var inputChannels: UInt32 = 0     // channels delivered by the (aggregate) device
    var firstChannel: UInt32 = 0      // absolute index of the guitar channel in that list
    var pluginInputChannels: UInt32 = 1
    var maxFrames: UInt32 = 0
}

private let maxFramesPerSlice: UInt32 = 4096

@inline(__always)
private func zero(_ list: UnsafeMutableAudioBufferListPointer, frames: UInt32) {
    for i in 0..<list.count {
        if let data = list[i].mData { memset(data, 0, Int(frames) * MemoryLayout<Float32>.size) }
    }
}

/// AUHAL output callback: pull the device input, then let Helix render straight into the output buffers.
private let halRenderCallback: AURenderCallback = { refCon, ioActionFlags, inTimeStamp, _, inNumberFrames, ioData in
    let ctx = refCon.assumingMemoryBound(to: RenderContext.self)
    guard let ioData else { return noErr }
    let out = UnsafeMutableAudioBufferListPointer(ioData)
    guard let hal = ctx.pointee.hal, let plugin = ctx.pointee.plugin, inNumberFrames <= ctx.pointee.maxFrames else {
        zero(out, frames: inNumberFrames)
        return noErr
    }

    if let input = ctx.pointee.inputList, ctx.pointee.inputChannels > 0 {
        let inList = UnsafeMutableAudioBufferListPointer(input)
        for i in 0..<inList.count { inList[i].mDataByteSize = inNumberFrames * 4 }
        if AudioUnitRender(hal, ioActionFlags, inTimeStamp, 1, inNumberFrames, input) != noErr {
            zero(inList, frames: inNumberFrames)
        }
    }

    var flags = AudioUnitRenderActionFlags()
    if AudioUnitRender(plugin, &flags, inTimeStamp, 0, inNumberFrames, ioData) != noErr {
        zero(out, frames: inNumberFrames)
    }
    return noErr
}

/// Helix input callback: hand it the selected device channel(s).
let pluginInputCallback: AURenderCallback = { refCon, _, _, _, inNumberFrames, ioData in
    let ctx = refCon.assumingMemoryBound(to: RenderContext.self)
    guard let ioData else { return noErr }
    let dst = UnsafeMutableAudioBufferListPointer(ioData)
    let bytes = Int(inNumberFrames) * MemoryLayout<Float32>.size

    guard let input = ctx.pointee.inputList, ctx.pointee.inputChannels > 0 else {
        zero(dst, frames: inNumberFrames)
        return noErr
    }
    let src = UnsafeMutableAudioBufferListPointer(input)
    let stereo = ctx.pointee.pluginInputChannels == 2
    for i in 0..<dst.count {
        let ch = min(Int(ctx.pointee.firstChannel) + (stereo ? i : 0), src.count - 1)
        guard let s = src[ch].mData else { continue }
        if let d = dst[i].mData {
            memcpy(d, s, bytes)
        } else {
            dst[i].mData = s
        }
        dst[i].mDataByteSize = UInt32(bytes)
    }
    return noErr
}

/// Runs one AUHAL (on a single device, or on a private aggregate when input ≠ output) with Helix in between.
final class AudioIO {
    struct RunningInfo: Equatable {
        var inputUID: String?
        var outputUID: String
        var sampleRate: Double
        var bufferFrames: UInt32
        var description: String
    }

    private let plugin: PluginHost
    private let ctx: UnsafeMutablePointer<RenderContext>
    private var hal: AudioUnit?
    private var aggregate: AudioDeviceID?
    private var ioDevice: AudioDeviceID = 0
    private var rateListener: AudioObjectPropertyListenerBlock?
    private(set) var running: RunningInfo?

    /// Called on the main queue when the running device's sample rate changes under us.
    var onSampleRateChange: (() -> Void)?

    init(plugin: PluginHost) {
        self.plugin = plugin
        ctx = .allocate(capacity: 1)
        ctx.initialize(to: RenderContext())
        ctx.pointee.plugin = plugin.unit
        ctx.pointee.maxFrames = maxFramesPerSlice
    }

    deinit {
        stop()
        ctx.deinitialize(count: 1)
        ctx.deallocate()
    }

    /// Initializes Helix without audio running (so its state and UI are available right away).
    func preparePlugin(sampleRate: Double, stereoInput: Bool) throws {
        try plugin.prepare(sampleRate: sampleRate, inputChannels: stereoInput ? 2 : 1,
                           maxFrames: maxFramesPerSlice, renderContext: ctx)
    }

    /// Plug-in input/output devices as they would be resolved now (for change detection).
    static func resolvedUIDs(for config: IOConfig) -> (input: String?, output: String?) {
        (HAL.resolve(uid: config.inputUID, input: true)?.uid, HAL.resolve(uid: config.outputUID, input: false)?.uid)
    }

    func start(config: IOConfig) throws {
        stop()

        guard let output = HAL.resolve(uid: config.outputUID, input: false) else {
            throw HostError.osStatus("No audio output device", -1)
        }
        let input = HAL.resolve(uid: config.inputUID, input: true)

        // Pick the device the AUHAL will drive.
        var inputOffset = 0
        if let input, input.uid != output.uid {
            let rate = HAL.nominalSampleRate(output.id)
            if HAL.nominalSampleRate(input.id) != rate, HAL.supportsSampleRate(input.id, rate) {
                HAL.setNominalSampleRate(input.id, rate)
            }
            guard let agg = HAL.createAggregate(output: output, input: input) else {
                throw HostError.osStatus("Creating aggregate device", -1)
            }
            aggregate = agg
            ioDevice = agg
            inputOffset = output.inputChannels
        } else {
            ioDevice = output.id
        }

        HAL.setBufferFrameSize(ioDevice, config.bufferFrames)
        let sampleRate = HAL.nominalSampleRate(ioDevice)
        let deviceInputs = UInt32(input == nil ? 0 : HAL.channelCount(ioDevice, scope: kAudioObjectPropertyScopeInput))

        // Input routing.
        let maxLocal = max(0, (input?.inputChannels ?? 0) - 1)
        let wantStereo = config.stereoInput && (input?.inputChannels ?? 0) >= 2
        let local = min(max(0, config.inputChannel), wantStereo ? maxLocal - 1 : maxLocal)
        let pluginInputs: UInt32 = wantStereo ? 2 : 1

        try plugin.prepare(sampleRate: sampleRate, inputChannels: pluginInputs, maxFrames: maxFramesPerSlice, renderContext: ctx)

        // Device input buffers.
        if deviceInputs > 0 {
            let list = AudioBufferList.allocate(maximumBuffers: Int(deviceInputs))
            for i in 0..<list.count {
                list[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: maxFramesPerSlice * 4,
                                      mData: UnsafeMutableRawPointer.allocate(byteCount: Int(maxFramesPerSlice) * 4, alignment: 16))
            }
            ctx.pointee.inputList = list.unsafeMutablePointer
        }
        ctx.pointee.inputChannels = deviceInputs
        ctx.pointee.firstChannel = UInt32(inputOffset + local)
        ctx.pointee.pluginInputChannels = pluginInputs

        do {
            try startHAL(device: ioDevice, sampleRate: sampleRate, inputChannels: deviceInputs)
        } catch {
            stop()
            throw error
        }

        let frames = HAL.bufferFrameSize(ioDevice)
        let inName = input.map { "\($0.name) [\(wantStereo ? "\(local + 1)+\(local + 2)" : "\(local + 1)")]" } ?? "no input"
        running = RunningInfo(
            inputUID: input?.uid, outputUID: output.uid, sampleRate: sampleRate, bufferFrames: frames,
            description: "\(inName) → \(output.name) · \(Self.format(rate: sampleRate)) · \(frames) smp")
        installRateListener()
    }

    private func startHAL(device: AudioDeviceID, sampleRate: Double, inputChannels: UInt32) throws {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw HostError.osStatus("Finding AUHAL", -1) }
        var unit: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &unit), "Opening AUHAL")
        guard let unit else { throw HostError.osStatus("Opening AUHAL", -1) }
        hal = unit
        ctx.pointee.hal = unit

        let u32 = UInt32(MemoryLayout<UInt32>.size)
        var enableIn: UInt32 = inputChannels > 0 ? 1 : 0
        var enableOut: UInt32 = 1
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableIn, u32), "Enabling input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enableOut, u32), "Enabling output")

        var dev = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "Selecting audio device")

        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var outFormat = floatFormat(sampleRate: sampleRate, channels: 2)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &outFormat, asbdSize),
                  "Setting output format")
        if inputChannels > 0 {
            var inFormat = floatFormat(sampleRate: sampleRate, channels: inputChannels)
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &inFormat, asbdSize),
                      "Setting input format")
        }

        var maxFrames = maxFramesPerSlice
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, u32)

        var callback = AURenderCallbackStruct(inputProc: halRenderCallback, inputProcRefCon: UnsafeMutableRawPointer(ctx))
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Setting render callback")

        try check(AudioUnitInitialize(unit), "Initializing AUHAL")
        try check(AudioOutputUnitStart(unit), "Starting audio")
    }

    func stop() {
        removeRateListener()
        if let hal {
            AudioOutputUnitStop(hal)
            AudioUnitUninitialize(hal)
            AudioComponentInstanceDispose(hal)
        }
        hal = nil
        ctx.pointee.hal = nil

        if let list = ctx.pointee.inputList {
            for buffer in UnsafeMutableAudioBufferListPointer(list) { buffer.mData?.deallocate() }
            free(list)
        }
        ctx.pointee.inputList = nil
        ctx.pointee.inputChannels = 0

        if let aggregate { HAL.destroyAggregate(aggregate) }
        aggregate = nil
        ioDevice = 0
        running = nil
    }

    // MARK: Sample-rate changes (e.g. from Audio MIDI Setup)

    private func installRateListener() {
        var addr = HAL.address(kAudioDevicePropertyNominalSampleRate)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, let running = self.running, self.ioDevice != 0 else { return }
            if HAL.nominalSampleRate(self.ioDevice) != running.sampleRate { self.onSampleRateChange?() }
        }
        if AudioObjectAddPropertyListenerBlock(ioDevice, &addr, .main, block) == noErr { rateListener = block }
    }

    private func removeRateListener() {
        guard let block = rateListener, ioDevice != 0 else { return }
        var addr = HAL.address(kAudioDevicePropertyNominalSampleRate)
        AudioObjectRemovePropertyListenerBlock(ioDevice, &addr, .main, block)
        rateListener = nil
    }

    private static func format(rate: Double) -> String {
        rate.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(rate / 1000)) kHz" : String(format: "%.1f kHz", rate / 1000)
    }
}
