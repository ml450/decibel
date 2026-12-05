import CoreAudio
import Foundation

enum Transport: String {
    case builtIn, bluetooth, usb, hdmi, displayPort, airPlay, thunderbolt, virtual, aggregate, other

    init(code: UInt32) {
        switch code {
        case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: self = .bluetooth
        case kAudioDeviceTransportTypeUSB: self = .usb
        case kAudioDeviceTransportTypeHDMI: self = .hdmi
        case kAudioDeviceTransportTypeDisplayPort: self = .displayPort
        case kAudioDeviceTransportTypeAirPlay: self = .airPlay
        case kAudioDeviceTransportTypeThunderbolt: self = .thunderbolt
        case kAudioDeviceTransportTypeVirtual: self = .virtual
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: self = .aggregate
        default: self = .other
        }
    }

    var label: String {
        switch self {
        case .builtIn: "Built-in"
        case .bluetooth: "Bluetooth"
        case .usb: "USB"
        case .hdmi: "HDMI"
        case .displayPort: "DisplayPort"
        case .airPlay: "AirPlay"
        case .thunderbolt: "Thunderbolt"
        case .virtual: "Virtual"
        case .aggregate: "Aggregate"
        case .other: "Other"
        }
    }
}

struct OutputDevice: Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: Transport
}

/// Where a device's volume in dB comes from.
enum VolumeSource: Equatable {
    /// The device's own volume curve, as macOS reports it.
    case macOS
    /// The device has a volume slider but no usable dB curve; a typical curve is assumed.
    case typicalCurve
    /// Read from the hardware itself (the SteelSeries GameHub's wheel), since macOS can't set it.
    case hardware
    /// No volume control Decibel can see, so full volume is assumed (the estimate may be too high).
    case fixed
}

struct VolumeInfo: Equatable {
    /// 0…1 as shown by the system volume slider.
    var scalar: Double
    /// Attenuation relative to the device's maximum (≤ 0). nil when the volume is at zero.
    var decibels: Double?
    var muted: Bool
    var hasControl: Bool
    var source: VolumeSource = .macOS

    static let unity = VolumeInfo(scalar: 1, decibels: 0, muted: false, hasControl: false, source: .fixed)
    var isSilent: Bool { muted || decibels == nil }
}

/// Follows the system default output device.
final class OutputDeviceMonitor {
    var onChange: ((OutputDevice?) -> Void)?
    /// Called when output devices are connected or disconnected.
    var onDevicesChange: (() -> Void)?
    private(set) var current: OutputDevice?
    private var listeners: [AudioObjectPropertyListenerBlock] = []

    func start() {
        var address = CA.address(kAudioHardwarePropertyDefaultOutputDevice)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block)

        var devices = CA.address(kAudioHardwarePropertyDevices)
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.onDevicesChange?() }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devices, .main, devicesBlock)

        listeners = [block, devicesBlock]
        refresh()
    }

    /// UIDs of every device that can currently play audio.
    static func connectedOutputUIDs() -> Set<String> {
        Set(outputDeviceIDs().compactMap { CA.string($0, kAudioDevicePropertyDeviceUID) })
    }

    /// Every device that can currently play audio.
    static func outputDevices() -> [OutputDevice] { outputDeviceIDs().map(device) }

    private static func outputDeviceIDs() -> [AudioDeviceID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = CA.address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.filter { id in
            var streams = CA.address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)
            var streamSize: UInt32 = 0
            return AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &streamSize) == noErr && streamSize > 0
        }
    }

    /// The outputs macOS's Sound menu offers: visible, and allowed to be the default output.
    static func selectableOutputs() -> [OutputDevice] {
        outputDeviceIDs().filter { id in
            let hidden: UInt32 = CA.get(id, CA.address(kAudioDevicePropertyIsHidden)) ?? 0
            let canBeDefault: UInt32 = CA.get(id, CA.address(kAudioDevicePropertyDeviceCanBeDefaultDevice,
                                                              scope: kAudioDevicePropertyScopeOutput)) ?? 1
            return hidden == 0 && canBeDefault != 0
        }
        .map(device)
    }

    /// Plays everything through this device from now on, as picking it in Sound does.
    static func setDefaultOutput(_ id: AudioDeviceID) {
        var device = id
        var address = CA.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                   UInt32(MemoryLayout<AudioDeviceID>.size), &device)
    }

    func refresh() {
        let device = Self.defaultOutputDevice()
        guard device != current else { return }
        current = device
        onChange?(device)
    }

    static func defaultOutputDevice() -> OutputDevice? {
        guard let id: AudioDeviceID = CA.get(AudioObjectID(kAudioObjectSystemObject),
                                             CA.address(kAudioHardwarePropertyDefaultOutputDevice)),
              id != kAudioObjectUnknown
        else { return nil }
        return device(id)
    }

    static func device(_ id: AudioDeviceID) -> OutputDevice {
        let uid = CA.string(id, kAudioDevicePropertyDeviceUID) ?? "device-\(id)"
        let name = CA.string(id, kAudioObjectPropertyName) ?? "Unknown Output"
        let transport: UInt32 = CA.get(id, CA.address(kAudioDevicePropertyTransportType)) ?? 0
        return OutputDevice(id: id, uid: uid, name: name, transport: Transport(code: transport))
    }

    static func volume(of id: AudioDeviceID) -> VolumeInfo {
        let scope = kAudioDevicePropertyScopeOutput
        let muted = isMuted(id)

        func has(_ element: AudioObjectPropertyElement) -> Bool {
            var a = CA.address(kAudioDevicePropertyVolumeScalar, scope: scope, element: element)
            return AudioObjectHasProperty(id, &a)
        }
        let elements: [AudioObjectPropertyElement] =
            has(kAudioObjectPropertyElementMain) ? [kAudioObjectPropertyElementMain] : [1, 2].filter(has)
        guard !elements.isEmpty else {
            // Fixed-level outputs (HDMI, some USB DACs, the Arctis GameHub): treat as full volume.
            return VolumeInfo(scalar: 1, decibels: 0, muted: muted, hasControl: false, source: .fixed)
        }

        var scalars: [Double] = []
        var dbs: [Double] = []
        var span: Double?
        for element in elements {
            guard let s: Float32 = CA.get(id, CA.address(kAudioDevicePropertyVolumeScalar, scope: scope, element: element))
            else { continue }
            scalars.append(Double(s))
            let curve = Curve(id, element: element)
            if let db = curve?.decibels(s) { dbs.append(db) }
            span = span ?? curve?.span
        }
        guard !scalars.isEmpty else {
            return VolumeInfo(scalar: 1, decibels: 0, muted: muted, hasControl: false, source: .fixed)
        }

        let scalar = scalars.max() ?? 1
        let trusted = dbs.count == scalars.count
        let decibels: Double?
        if scalar < 0.0001 {
            decibels = nil
        } else if trusted, let loudest = dbs.max() {
            decibels = min(0, loudest)
        } else {
            decibels = typicalDecibels(Double(scalar), span: span)
        }
        return VolumeInfo(scalar: scalar, decibels: decibels, muted: muted, hasControl: true,
                          source: trusted ? .macOS : .typicalCurve)
    }

    /// For sliders without a believable dB curve: linear in dB across the device's range (or 64 dB),
    /// which is what Apple's own outputs do (MacBook speakers: half way = −31.8 of −63.5 dB).
    static func typicalDecibels(_ scalar: Double, span: Double?) -> Double {
        let db = -(span ?? 64) * (1 - min(1, max(0, scalar)))
        return db == 0 ? 0 : db   // no "−0.0"
    }

    /// A device's scalar → dB conversion, kept only if it makes sense: some drivers (BlackHole) report a
    /// range but convert 0.5 to "+0.5 dB", which would read as louder than full volume.
    struct Curve {
        let id: AudioDeviceID
        let element: AudioObjectPropertyElement
        let range: AudioValueRange

        var span: Double { Double(range.mMaximum - range.mMinimum) }

        init?(_ id: AudioDeviceID, element: AudioObjectPropertyElement) {
            let scope = kAudioDevicePropertyScopeOutput
            guard let range: AudioValueRange = CA.get(id, CA.address(kAudioDevicePropertyVolumeRangeDecibels, scope: scope, element: element)),
                  range.mMinimum.isFinite, range.mMaximum.isFinite, range.mMaximum - range.mMinimum >= 6 else { return nil }
            self.id = id
            self.element = element
            self.range = range
            guard let full = convert(1), let half = convert(0.5),
                  Self.isSane(full: full, half: half, range: (Double(range.mMinimum), Double(range.mMaximum))) else { return nil }
        }

        /// Full volume lands on the top of the range, and half way is quieter than that but still inside it.
        static func isSane(full: Double, half: Double, range: (min: Double, max: Double)) -> Bool {
            abs(full - range.max) <= 0.5 && half < range.max - 1 && half >= range.min - 0.5
        }

        /// dB below the device's maximum.
        func decibels(_ scalar: Float32) -> Double? {
            convert(scalar).map { $0 - Double(range.mMaximum) }
        }

        private func convert(_ scalar: Float32) -> Double? {
            var a = CA.address(kAudioDevicePropertyVolumeScalarToDecibels, scope: kAudioDevicePropertyScopeOutput, element: element)
            guard AudioObjectHasProperty(id, &a) else { return nil }
            var value = scalar
            var size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr, value.isFinite else { return nil }
            return Double(value)
        }
    }

    /// Sets the output volume (0…1, as the system slider); unmutes when turning it up.
    static func setVolume(of id: AudioDeviceID, to scalar: Double) {
        let scope = kAudioDevicePropertyScopeOutput
        var value = Float32(min(1, max(0, scalar)))
        func set(_ element: AudioObjectPropertyElement) -> Bool {
            var a = CA.address(kAudioDevicePropertyVolumeScalar, scope: scope, element: element)
            var settable: DarwinBoolean = false
            guard AudioObjectHasProperty(id, &a),
                  AudioObjectIsPropertySettable(id, &a, &settable) == noErr, settable.boolValue else { return false }
            return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
        }
        if !set(kAudioObjectPropertyElementMain) {
            _ = set(1)
            _ = set(2)
        }
        if value > 0, isMuted(id) {
            var a = CA.address(kAudioDevicePropertyMute, scope: scope, element: kAudioObjectPropertyElementMain)
            var off: UInt32 = 0
            AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off)
        }
    }

    static func setMuted(_ muted: Bool, of id: AudioDeviceID) {
        var value: UInt32 = muted ? 1 : 0
        for element in [kAudioObjectPropertyElementMain, 1, 2] {
            var a = CA.address(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: element)
            var settable: DarwinBoolean = false
            guard AudioObjectHasProperty(id, &a),
                  AudioObjectIsPropertySettable(id, &a, &settable) == noErr, settable.boolValue else { continue }
            AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
            if element == kAudioObjectPropertyElementMain { return }
        }
    }

    static func isMuted(_ id: AudioDeviceID) -> Bool {
        for element in [kAudioObjectPropertyElementMain, 1] {
            if let m: UInt32 = CA.get(id, CA.address(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: element)) {
                return m != 0
            }
        }
        return false
    }
}

/// Small CoreAudio property helpers.
enum CA {
    static func address(_ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func get<T>(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> T? {
        var a = address
        guard AudioObjectHasProperty(id, &a) else { return nil }
        var size = UInt32(MemoryLayout<T>.size)
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        defer { ptr.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, ptr) == noErr else { return nil }
        return ptr.load(as: T.self)
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
