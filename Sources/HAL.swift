import CoreAudio
import Foundation

struct AudioDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
}

/// Thin helpers over the CoreAudio HAL C API.
enum HAL {
    static let aggregateUIDPrefix = "local.helixhost.aggregate"
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    // MARK: Devices

    static func allDevices() -> [AudioDevice] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(device(for:)).filter { !$0.uid.hasPrefix(aggregateUIDPrefix) }
    }

    static func device(for id: AudioDeviceID) -> AudioDevice? {
        guard let uid = string(id, kAudioDevicePropertyDeviceUID),
              let name = string(id, kAudioObjectPropertyName) else { return nil }
        return AudioDevice(id: id, uid: uid, name: name,
                           inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
                           outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput))
    }

    static func defaultDevice(input: Bool) -> AudioDevice? {
        var addr = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return device(for: id)
    }

    /// Device with the given UID if it is present (and has channels in that direction), otherwise the system default.
    static func resolve(uid: String?, input: Bool) -> AudioDevice? {
        if let uid, !uid.isEmpty,
           let dev = allDevices().first(where: { $0.uid == uid }),
           (input ? dev.inputChannels : dev.outputChannels) > 0 {
            return dev
        }
        return defaultDevice(input: input)
    }

    // MARK: Properties

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func nominalSampleRate(_ id: AudioObjectID) -> Double {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate)
        return rate
    }

    @discardableResult
    static func setNominalSampleRate(_ id: AudioObjectID, _ rate: Double) -> Bool {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var value = Float64(rate)
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &value) == noErr
    }

    static func supportsSampleRate(_ id: AudioObjectID, _ rate: Double) -> Bool {
        var addr = address(kAudioDevicePropertyAvailableNominalSampleRates)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ranges) == noErr else { return false }
        return ranges.contains { rate >= $0.mMinimum && rate <= $0.mMaximum }
    }

    @discardableResult
    static func setBufferFrameSize(_ id: AudioObjectID, _ frames: UInt32) -> Bool {
        var addr = address(kAudioDevicePropertyBufferFrameSize)
        var value = frames
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    static func bufferFrameSize(_ id: AudioObjectID) -> UInt32 {
        var addr = address(kAudioDevicePropertyBufferFrameSize)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return value
    }

    // MARK: Aggregate device

    /// Builds a private (invisible to other apps) aggregate device so that input and output
    /// can live on different hardware. Output device goes first so its outputs are channels 1/2;
    /// the input device's inputs follow the output device's own inputs.
    static func createAggregate(output: AudioDevice, input: AudioDevice) -> AudioDeviceID? {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Helix Host I/O",
            kAudioAggregateDeviceUIDKey: "\(aggregateUIDPrefix).\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceMainSubDeviceKey: output.uid,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: output.uid],
                [kAudioSubDeviceUIDKey: input.uid, kAudioSubDeviceDriftCompensationKey: 1],
            ],
        ]
        var id = AudioDeviceID(0)
        guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &id) == noErr, id != 0 else { return nil }

        // The HAL builds the aggregate asynchronously; wait until its streams show up.
        let expectedInputs = output.inputChannels + input.inputChannels
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline,
              channelCount(id, scope: kAudioObjectPropertyScopeOutput) < output.outputChannels
                || channelCount(id, scope: kAudioObjectPropertyScopeInput) < expectedInputs {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return id
    }

    static func destroyAggregate(_ id: AudioDeviceID) {
        AudioHardwareDestroyAggregateDevice(id)
    }
}
