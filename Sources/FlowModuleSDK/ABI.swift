package import FlowModuleABI
import Synchronization

// Helpers for flow_module.h's structs, shared with FlowModuleSDKTesting.

/// A `flow_module.h` struct that starts with `uint32_t size` and grows only at the end.
package protocol ABIStruct {
    init()
    var size: UInt32 { get set }
}

extension ABIStruct {
    /// Zeroed with `size` set to C's `sizeof`, for a struct this side writes or the callee fills.
    package static func empty() -> Self {
        var value = Self()
        value.size = UInt32(MemoryLayout<Self>.stride)
        return value
    }

    /// A struct the other side wrote: only the fields within its `size`, the rest zero, so one built against an older
    /// header reads as it meant.
    package init(reading pointer: UnsafePointer<Self>) {
        self.init()
        let size = min(Int(UnsafeRawPointer(pointer).load(as: UInt32.self)), MemoryLayout<Self>.size)
        withUnsafeMutableBytes(of: &self) { bytes in
            bytes.baseAddress?.copyMemory(from: pointer, byteCount: size)
        }
    }

    /// Fills a struct the caller passed: only the fields within the `size` it set.
    package func write(to pointer: UnsafeMutablePointer<Self>) {
        let size = min(Int(UnsafeRawPointer(pointer).load(as: UInt32.self)), MemoryLayout<Self>.size)
        guard size > MemoryLayout<UInt32>.size else { return }
        withUnsafeBytes(of: self) { bytes in
            let offset = MemoryLayout<UInt32>.size
            // swiftlint:disable:next force_unwrapping - A struct's bytes have an address.
            (UnsafeMutableRawPointer(pointer) + offset).copyMemory(from: bytes.baseAddress! + offset, byteCount: size - offset)
        }
    }
}

extension FlowError: ABIStruct {}
extension FlowHost: ABIStruct {}
extension FlowHDRMetadata: ABIStruct {}
extension FlowVideoFormat: ABIStruct {}
extension FlowAudioFormat: ABIStruct {}
extension FlowSubtitleFormat: ABIStruct {}
extension FlowTrack: ABIStruct {}
extension FlowAttachment: ABIStruct {}
extension FlowPacket: ABIStruct {}
extension FlowVideoFrame: ABIStruct {}
extension FlowMediaSource: ABIStruct {}
extension FlowMediaSourceFactory: ABIStruct {}
extension FlowMediaOpener: ABIStruct {}
extension FlowDemuxer: ABIStruct {}
extension FlowDemuxerFactory: ABIStruct {}
extension FlowFrameSink: ABIStruct {}
extension FlowVideoDecoder: ABIStruct {}
extension FlowVideoDecoderConfiguration: ABIStruct {}
extension FlowVideoDecoderFactory: ABIStruct {}
extension FlowPCMFormat: ABIStruct {}
extension FlowPCMSink: ABIStruct {}
extension FlowAudioDecoder: ABIStruct {}
extension FlowAudioDecoderConfiguration: ABIStruct {}
extension FlowAudioDecoderFactory: ABIStruct {}
extension FlowASSEvent: ABIStruct {}
extension FlowBitmapRect: ABIStruct {}
extension FlowBitmapEvent: ABIStruct {}
extension FlowSubtitleEventSink: ABIStruct {}
extension FlowSubtitleDecoder: ABIStruct {}
extension FlowSubtitleDecoderFactory: ABIStruct {}
extension FlowComponentInfo: ABIStruct {}
extension FlowComponentRegistry: ABIStruct {}
extension FlowModuleABI.FlowModule: ABIStruct {}

extension FlowStr {
    /// The text, invalid UTF-8 repaired; empty for none.
    package var string: String {
        guard let data, length > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: data, count: Int(clamping: length)), as: UTF8.self)
    }

    /// `nil` for empty.
    package var optionalString: String? {
        length > 0 ? string : nil
    }
}

/// Text as FlowStr for the length of `body`.
package func withFlowStr<Result>(_ text: String, _ body: (FlowStr) throws -> Result) rethrows -> Result {
    var text = text
    return try text.withUTF8 { bytes in
        try bytes.withMemoryRebound(to: CChar.self) { try body(FlowStr(data: $0.baseAddress, length: UInt64($0.count))) }
    }
}

/// Copies of values that a struct handed across the ABI points to, freed with the arena: what a demuxer's tracks point
/// to stays valid until the demuxer is destroyed, for example.
// @unchecked Sendable: the copies are immutable once made, and `allocations` is guarded.
package final class ABIArena: @unchecked Sendable {
    /// Addresses, which unlike pointers are Sendable.
    private let allocations = Mutex<[UInt]>([])

    package init() {}

    deinit {
        allocations.withLock { $0.forEach { UnsafeMutableRawPointer(bitPattern: $0)?.deallocate() } }
    }

    private func allocate<Element>(_ type: Element.Type, count: Int) -> UnsafeMutablePointer<Element> {
        let pointer = UnsafeMutablePointer<Element>.allocate(capacity: max(count, 1))
        let address = UInt(bitPattern: pointer)
        allocations.withLock { $0.append(address) }
        return pointer
    }

    /// A copy of `values`; `nil` for none.
    package func copy<Element>(_ values: [Element]) -> UnsafePointer<Element>? {
        guard !values.isEmpty else { return nil }
        let pointer = allocate(Element.self, count: values.count)
        pointer.initialize(from: values, count: values.count)
        return UnsafePointer(pointer)
    }

    /// A copy of `value`.
    package func copy<Element>(_ value: Element) -> UnsafePointer<Element> {
        let pointer = allocate(Element.self, count: 1)
        pointer.initialize(to: value)
        return UnsafePointer(pointer)
    }

    /// A copy of `text`; empty for `nil`.
    package func str(_ text: String?) -> FlowStr {
        guard let text, !text.isEmpty else { return FlowStr() }
        let bytes = Array(text.utf8)
        let pointer = allocate(CChar.self, count: bytes.count)
        for (index, byte) in bytes.enumerated() {
            pointer[index] = CChar(bitPattern: byte)
        }
        return FlowStr(data: pointer, length: UInt64(bytes.count))
    }
}

extension FlowTime {
    package static let none = FlowTime(value: 0, timescale: 0)

    package init(_ time: MediaTime?) {
        self = time.map { FlowTime(value: $0.value, timescale: $0.timescale) } ?? .none
    }

    /// `nil` for none, including a negative timescale.
    package var mediaTime: MediaTime? {
        timescale > 0 ? MediaTime(value: value, timescale: timescale) : nil
    }
}

/// `ctx` of an object this side made: the object `Unmanaged` points to.
@inline(__always)
package func contextObject<Object: AnyObject>(_ ctx: UnsafeMutableRawPointer?, as type: Object.Type) -> Object {
    // swiftlint:disable:next force_unwrapping - This side set ctx; the other passes back what it was given.
    Unmanaged<Object>.fromOpaque(ctx!).takeUnretainedValue()
}

/// Releases the count `ctx` holds on the object it points to: the `destroy` of every object this side makes.
package func releaseContext(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    Unmanaged<AnyObject>.fromOpaque(ctx).release()
}
