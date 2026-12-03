package import FlowModuleABI

/// What a subtitle decoder emits, and so which renderer draws it.
public enum SubtitleKind: Sendable, Hashable {
    /// `ASSEvent`s; text subtitles are all converted to ASS.
    case ass
    /// `BitmapEvent`s.
    case bitmap
}

public struct ASSEvent: Sendable, Hashable {
    public var pts: MediaTime
    /// `nil`: until the next event.
    public var duration: MediaTime?
    /// Matroska event line `ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`.
    public var line: String

    public init(pts: MediaTime, duration: MediaTime?, line: String) {
        self.pts = pts
        self.duration = duration
        self.line = line
    }
}

/// One bitmap of a `BitmapEvent`: premultiplied BGRA rows of `stride` bytes.
public struct BitmapRect: Sendable, Hashable {
    public var frame: PixelRect
    public var stride: Int
    public var pixels: [UInt8]

    public init(frame: PixelRect, stride: Int, pixels: [UInt8]) {
        self.frame = frame
        self.stride = stride
        self.pixels = pixels
    }
}

public struct BitmapEvent: Sendable, Hashable {
    public var pts: MediaTime
    /// `nil`: until the next event (always for PGS).
    public var duration: MediaTime?
    /// Coordinate space of `rects`.
    public var canvasSize: PixelSize
    /// Empty clears the screen.
    public var rects: [BitmapRect]

    public init(pts: MediaTime, duration: MediaTime?, canvasSize: PixelSize, rects: [BitmapRect]) {
        self.pts = pts
        self.duration = duration
        self.canvasSize = canvasSize
        self.rects = rects
    }
}

/// Where `SubtitleDecoder.decode` adds events, from Flow, which copies them. Valid during the call.
public struct SubtitleEventSink {
    private let vtable: FlowSubtitleEventSink

    package init(_ vtable: FlowSubtitleEventSink) {
        self.vtable = vtable
    }

    public func add(_ event: ASSEvent) {
        withFlowStr(event.line) { line in
            var flow = FlowASSEvent.empty()
            flow.pts = FlowTime(event.pts)
            flow.duration = FlowTime(event.duration)
            flow.line = line
            vtable.add_ass?(vtable.ctx, &flow)
        }
    }

    public func add(_ event: BitmapEvent) {
        withFlowRects(event.rects[...]) { rects in
            withUnsafeTemporaryAllocation(of: UnsafePointer<FlowBitmapRect>?.self, capacity: max(rects.count, 1)) { pointers in
                for index in rects.indices {
                    pointers[index] = UnsafePointer(rects.baseAddress.map { $0 + index })
                }
                var flow = FlowBitmapEvent.empty()
                flow.pts = FlowTime(event.pts)
                flow.duration = FlowTime(event.duration)
                flow.canvas_width = Int32(clamping: event.canvasSize.width)
                flow.canvas_height = Int32(clamping: event.canvasSize.height)
                flow.rects = rects.isEmpty ? nil : UnsafePointer(pointers.baseAddress)
                flow.rect_count = UInt32(rects.count)
                vtable.add_bitmap?(vtable.ctx, &flow)
            }
        }
    }

    /// `rects` as FlowBitmapRects for the length of `body`, each pointing into its own pixels.
    private func withFlowRects(_ rects: ArraySlice<BitmapRect>, _ body: (UnsafeMutableBufferPointer<FlowBitmapRect>) -> Void) {
        withUnsafeTemporaryAllocation(of: FlowBitmapRect.self, capacity: max(rects.count, 1)) { flow in
            func fill(_ index: Int) {
                guard index < rects.count else { return body(UnsafeMutableBufferPointer(rebasing: flow[0..<rects.count])) }
                let rect = rects[rects.startIndex + index]
                rect.pixels.withUnsafeBufferPointer { pixels in
                    var converted = FlowBitmapRect.empty()
                    converted.x = Int32(clamping: rect.frame.x)
                    converted.y = Int32(clamping: rect.frame.y)
                    converted.width = Int32(clamping: rect.frame.width)
                    converted.height = Int32(clamping: rect.frame.height)
                    converted.stride = Int32(clamping: rect.stride)
                    converted.pixels = pixels.baseAddress
                    flow[index] = converted
                    fill(index + 1)
                }
            }
            fill(0)
        }
    }
}

/// Makes subtitle decoders for the formats it supports.
public protocol SubtitleDecoderFactory: Sendable {
    associatedtype Product: SubtitleDecoder
    var id: String { get }
    func support(for format: SubtitleFormat) -> DecoderSupport
    /// Control plane. Throw to fall back to the next factory.
    func make(_ format: SubtitleFormat) throws -> Product
}

/// Every method runs on the Subtitle thread.
public protocol SubtitleDecoder: AnyObject {
    /// Stable; picks the renderer.
    var kind: SubtitleKind { get }
    /// Stable: styles and script info of a text track; `nil` for bitmap subtitles.
    var assHeader: String? { get }
    /// Adds the packet's events, possibly none. Throw only when decoding cannot go on; Flow then turns the track off.
    func decode(_ packet: Packet, into events: SubtitleEventSink) throws
    /// Drops pending state (seek); keeps resources.
    func flush()
}

// MARK: Bridges

/// A subtitle decoder as the FlowSubtitleDecoder Flow calls; `ctx` holds it until `destroy`.
class SubtitleDecoderBridge {
    let host: ModuleHost
    let kind: SubtitleKind
    /// Valid until `destroy`.
    let assHeader: FlowStr
    private let arena = ABIArena()

    init(kind: SubtitleKind, assHeader: String?, host: ModuleHost) {
        self.host = host
        self.kind = kind
        self.assHeader = arena.str(assHeader)
    }

    func decode(_ packet: Packet, into events: SubtitleEventSink) throws { preconditionFailure("abstract") }
    func flush() { preconditionFailure("abstract") }

    static func vtable(_ decoder: some SubtitleDecoder, host: ModuleHost) -> FlowSubtitleDecoder {
        var flow = FlowSubtitleDecoder.empty()
        flow.ctx = Unmanaged.passRetained(TypedSubtitleDecoderBridge(decoder, host: host) as SubtitleDecoderBridge).toOpaque()
        flow.kind = { ctx in
            switch contextObject(ctx, as: SubtitleDecoderBridge.self).kind {
            case .ass: FLOW_SUBTITLE_ASS
            case .bitmap: FLOW_SUBTITLE_BITMAP
            }
        }
        flow.ass_header = { ctx in contextObject(ctx, as: SubtitleDecoderBridge.self).assHeader }
        flow.decode = { ctx, packet, events, failure in
            let bridge = contextObject(ctx, as: SubtitleDecoderBridge.self)
            do {
                guard let packet, let events else { throw ModuleError(.failed, "no packet or events") }
                try bridge.decode(Packet(FlowPacket(reading: packet), host: bridge.host), into: SubtitleEventSink(FlowSubtitleEventSink(reading: events)))
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.flush = { ctx in contextObject(ctx, as: SubtitleDecoderBridge.self).flush() }
        flow.destroy = releaseContext
        return flow
    }
}

private final class TypedSubtitleDecoderBridge<Product: SubtitleDecoder>: SubtitleDecoderBridge {
    let decoder: Product

    init(_ decoder: Product, host: ModuleHost) {
        self.decoder = decoder
        super.init(kind: decoder.kind, assHeader: decoder.assHeader, host: host)
    }

    override func decode(_ packet: Packet, into events: SubtitleEventSink) throws { try decoder.decode(packet, into: events) }
    override func flush() { decoder.flush() }
}

/// A subtitle decoder factory as the FlowSubtitleDecoderFactory Flow calls; `ctx` holds it until `destroy`.
class SubtitleDecoderFactoryBridge {
    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func support(for format: SubtitleFormat) -> DecoderSupport { preconditionFailure("abstract") }
    func make(_ format: SubtitleFormat) throws -> FlowSubtitleDecoder { preconditionFailure("abstract") }

    static func vtable(_ factory: some SubtitleDecoderFactory, host: ModuleHost) -> FlowSubtitleDecoderFactory {
        var flow = FlowSubtitleDecoderFactory.empty()
        flow.ctx = Unmanaged.passRetained(TypedSubtitleDecoderFactoryBridge(factory, host: host) as SubtitleDecoderFactoryBridge).toOpaque()
        flow.support = { ctx, format, reason in
            let bridge = contextObject(ctx, as: SubtitleDecoderFactoryBridge.self)
            guard let format else { return DecoderSupport.none(reason: "no format").report(into: reason, host: bridge.host) }
            return bridge.support(for: SubtitleFormat(FlowSubtitleFormat(reading: format))).report(into: reason, host: bridge.host)
        }
        flow.make = { ctx, format, decoder, failure in
            let bridge = contextObject(ctx, as: SubtitleDecoderFactoryBridge.self)
            do {
                guard let format, let decoder else { throw ModuleError(.failed, "no format or decoder") }
                try bridge.make(SubtitleFormat(FlowSubtitleFormat(reading: format))).write(to: decoder)
                return FLOW_OK
            } catch {
                return bridge.host.fail(failure, error)
            }
        }
        flow.destroy = releaseContext
        return flow
    }
}

private final class TypedSubtitleDecoderFactoryBridge<Factory: SubtitleDecoderFactory>: SubtitleDecoderFactoryBridge {
    let factory: Factory

    init(_ factory: Factory, host: ModuleHost) {
        self.factory = factory
        super.init(host: host)
    }

    override func support(for format: SubtitleFormat) -> DecoderSupport { factory.support(for: format) }

    override func make(_ format: SubtitleFormat) throws -> FlowSubtitleDecoder {
        try SubtitleDecoderBridge.vtable(factory.make(format), host: host)
    }
}
