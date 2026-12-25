import CoreAudio
import Foundation

struct AudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
    let deviceID: AudioDeviceID
    let uid: String
    let name: String
    let isDefault: Bool

    var id: String { uid }
}

/// Read-only CoreAudio enumeration of macOS audio input devices.
/// Never modifies the system default input device.
enum AudioInputDevices {

    static func availableInputDevices() -> [AudioInputDevice] {
        let defaultID = defaultInputDeviceID()
        let deviceIDs = allDeviceIDs()
        var devices: [AudioInputDevice] = []
        devices.reserveCapacity(deviceIDs.count)

        for deviceID in deviceIDs {
            guard isConnected(deviceID), inputChannelCount(for: deviceID) > 0,
                  let uid = stringProperty(kAudioDevicePropertyDeviceUID, on: deviceID),
                  !uid.isEmpty,
                  let name = stringProperty(kAudioObjectPropertyName, on: deviceID),
                  !name.isEmpty
            else { continue }
            devices.append(AudioInputDevice(
                deviceID: deviceID,
                uid: uid,
                name: name,
                isDefault: deviceID == defaultID
            ))
        }

        // Put the system default first, then sort the rest alphabetically.
        return devices.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    static func defaultInputDevice() -> AudioInputDevice? {
        availableInputDevices().first(where: \.isDefault)
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return availableInputDevices().first(where: { $0.uid == trimmed })?.deviceID
    }

    /// Resolves a stored device UID to an active CoreAudio device ID.
    /// Returns nil when `uid` is empty (use system default) or if that device is currently unavailable.
    static func resolvedDeviceID(forUID uid: String) -> AudioDeviceID? {
        deviceID(forUID: uid)
    }

    /// True when the requested input device can be opened without silently falling back to a different microphone.
    /// An empty UID means the system default (available whenever any input device is connected); a non-empty UID
    /// is available only while that specific device is connected.
    static func isInputDeviceAvailable(
        uid: String,
        in devices: [AudioInputDevice] = availableInputDevices()
    ) -> Bool {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return !devices.isEmpty
        }
        return devices.contains { $0.uid == trimmed }
    }

    private static func defaultInputDeviceID() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return status == noErr ? deviceID : kAudioObjectUnknown
    }

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids)
        return status == noErr ? ids : []
    }

    private static func isConnected(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let result = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive)
        return result != noErr || alive != 0
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, buffer) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(buffer.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, on deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr,
              let cfString = value?.takeRetainedValue() else { return nil }
        return cfString as String
    }
}

/// Live list of macOS audio input devices for Settings, updated automatically when devices connect/disconnect
/// or the system default input changes.
@MainActor
final class AudioInputDeviceCatalog: ObservableObject {
    @Published private(set) var devices: [AudioInputDevice] = []
    @Published private(set) var defaultDeviceName: String?

    nonisolated(unsafe) private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var observing = false

    private nonisolated static let devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private nonisolated static let defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    init() {
        refresh()
    }

    deinit {
        if observing, let block = listenerBlock {
            var devAddr = Self.devicesAddress
            var defAddr = Self.defaultInputAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devAddr, DispatchQueue.main, block)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, DispatchQueue.main, block)
        }
    }

    func refresh() {
        let latest = AudioInputDevices.availableInputDevices()
        if latest != devices { devices = latest }
        let defaultName = latest.first(where: \.isDefault)?.name
        if defaultName != defaultDeviceName { defaultDeviceName = defaultName }
    }

    func startObserving() {
        refresh()
        guard !observing else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        var devAddr = Self.devicesAddress
        var defAddr = Self.defaultInputAddress
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectAddPropertyListenerBlock(systemObject, &devAddr, DispatchQueue.main, block)
        AudioObjectAddPropertyListenerBlock(systemObject, &defAddr, DispatchQueue.main, block)
        listenerBlock = block
        observing = true
    }

    func stopObserving() {
        guard observing, let block = listenerBlock else { return }
        var devAddr = Self.devicesAddress
        var defAddr = Self.defaultInputAddress
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectRemovePropertyListenerBlock(systemObject, &devAddr, DispatchQueue.main, block)
        AudioObjectRemovePropertyListenerBlock(systemObject, &defAddr, DispatchQueue.main, block)
        listenerBlock = nil
        observing = false
    }
}
