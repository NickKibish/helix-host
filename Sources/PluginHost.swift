import AppKit
import AudioToolbox
import AudioToolbox.AUCocoaUIView

enum HostError: LocalizedError {
    case pluginNotFound
    case osStatus(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .pluginNotFound:
            return "Helix Native (Audio Unit) is not installed. Expected it in /Library/Audio/Plug-Ins/Components."
        case let .osStatus(what, status):
            return "\(what) failed (OSStatus \(status) \(fourCCString(status)))"
        }
    }
}

@inline(__always)
func check(_ status: OSStatus, _ what: String) throws {
    if status != noErr { throw HostError.osStatus(what, status) }
}

func fourCC(_ s: String) -> UInt32 {
    s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
}

func fourCCString(_ status: OSStatus) -> String {
    let v = UInt32(bitPattern: status)
    let chars = [24, 16, 8, 0].map { UInt8((v >> $0) & 0xFF) }
    guard chars.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return "" }
    return "'" + String(decoding: chars, as: UTF8.self) + "'"
}

func floatFormat(sampleRate: Double, channels: UInt32) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: sampleRate,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: AudioFormatFlags(kAudioFormatFlagsNativeFloatPacked) | AudioFormatFlags(kAudioFormatFlagIsNonInterleaved),
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
        mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
}

/// Owns the Helix Native AUv2 instance: format setup, state (ClassInfo) and its Cocoa view.
final class PluginHost {
    let unit: AudioUnit
    let name: String
    private(set) var sampleRate: Double = 0
    private(set) var inputChannels: UInt32 = 0
    private(set) var isInitialized = false

    init() throws {
        guard let (component, name) = Self.findHelix() else { throw HostError.pluginNotFound }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance), "Opening Helix Native")
        guard let instance else { throw HostError.pluginNotFound }
        unit = instance
        self.name = name
    }

    deinit {
        if isInitialized { AudioUnitUninitialize(unit) }
        AudioComponentInstanceDispose(unit)
    }

    private static func findHelix() -> (AudioComponent, String)? {
        // Exact Helix Native AU codes first: aumf / 6HPA / LSIX.
        var exact = AudioComponentDescription(componentType: fourCC("aumf"), componentSubType: fourCC("6HPA"),
                                              componentManufacturer: fourCC("LSIX"), componentFlags: 0, componentFlagsMask: 0)
        if let c = AudioComponentFindNext(nil, &exact) { return (c, componentName(c) ?? "Helix Native") }

        // Fallback: any component whose name contains "Helix Native".
        var any = AudioComponentDescription()
        var current: AudioComponent?
        while let c = AudioComponentFindNext(current, &any) {
            current = c
            if let n = componentName(c), n.localizedCaseInsensitiveContains("Helix Native") { return (c, n) }
        }
        return nil
    }

    private static func componentName(_ c: AudioComponent) -> String? {
        var name: Unmanaged<CFString>?
        guard AudioComponentCopyName(c, &name) == noErr, let name else { return nil }
        return name.takeRetainedValue() as String
    }

    /// (Re)initializes the unit for the given sample rate and input channel count.
    /// `renderContext` is handed to the input callback, which pulls audio from the device buffers.
    func prepare(sampleRate: Double, inputChannels: UInt32, maxFrames: UInt32,
                 renderContext: UnsafeMutablePointer<RenderContext>) throws {
        if isInitialized, sampleRate == self.sampleRate, inputChannels == self.inputChannels { return }
        if isInitialized {
            AudioUnitUninitialize(unit)
            isInitialized = false
        }

        var frames = maxFrames
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                       &frames, UInt32(MemoryLayout<UInt32>.size)), "Setting max frames")

        var inFormat = floatFormat(sampleRate: sampleRate, channels: inputChannels)
        var outFormat = floatFormat(sampleRate: sampleRate, channels: 2)
        let asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &inFormat, asbdSize),
                  "Setting Helix input format")
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &outFormat, asbdSize),
                  "Setting Helix output format")

        var callback = AURenderCallbackStruct(inputProc: pluginInputCallback, inputProcRefCon: UnsafeMutableRawPointer(renderContext))
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "Setting Helix input callback")

        try check(AudioUnitInitialize(unit), "Initializing Helix Native")
        self.sampleRate = sampleRate
        self.inputChannels = inputChannels
        isInitialized = true
    }

    // MARK: State

    /// Full plug-in state (current preset, I/O settings…) as the host would store it in a project file.
    func stateData() -> Data? {
        var plist: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &plist, &size) == noErr,
              let object = plist?.takeRetainedValue() else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
    }

    @discardableResult
    func restoreState(_ data: Data) -> Bool {
        guard let object = try? PropertyListSerialization.propertyList(from: data, format: nil) else { return false }
        var plist = object as CFPropertyList
        let status = withUnsafePointer(to: &plist) {
            AudioUnitSetProperty(unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                                 $0, UInt32(MemoryLayout<CFPropertyList>.size))
        }
        guard status == noErr else { return false }
        // Tell any listeners (the plug-in's own view) that every parameter may have changed.
        var any = AudioUnitParameter(mAudioUnit: unit, mParameterID: kAUParameterListener_AnyParameter,
                                     mScope: kAudioUnitScope_Global, mElement: 0)
        AUParameterListenerNotify(nil, nil, &any)
        return true
    }

    // MARK: View

    func makeView() -> NSView? {
        var size: UInt32 = 0
        var writable = DarwinBoolean(false)
        guard AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, &size, &writable) == noErr,
              size >= UInt32(MemoryLayout<AudioUnitCocoaViewInfo>.size) else { return nil }

        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioUnitCocoaViewInfo>.alignment)
        defer { raw.deallocate() }
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, raw, &size) == noErr else { return nil }

        let info = raw.load(as: AudioUnitCocoaViewInfo.self)
        let bundleURL = info.mCocoaAUViewBundleLocation.takeRetainedValue() as URL
        let className = info.mCocoaAUViewClass.takeRetainedValue() as String

        guard let bundle = Bundle(url: bundleURL), bundle.load(),
              let factoryClass = bundle.classNamed(className) as? NSObject.Type,
              let factory = factoryClass.init() as? AUCocoaUIBase else { return nil }
        return factory.uiView(forAudioUnit: unit, with: .zero)
    }
}
