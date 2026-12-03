import FlowModuleABI
public import FlowModuleSDK

/// An event a subtitle decoder added.
public enum SubtitleEvent: Sendable, Hashable {
    case ass(ASSEvent)
    case bitmap(BitmapEvent)
}

/// A `FlowSubtitleDecoderFactory` the module registered.
public final class TestSubtitleDecoderFactory: Sendable {
    public let id: String
    private let factory: ModuleObject<FlowSubtitleDecoderFactory>

    init(id: String, vtable: FlowSubtitleDecoderFactory, lifetime: ModuleLifetime) throws(ModuleError) {
        try require([("support", vtable.support != nil), ("make", vtable.make != nil)], in: "FlowSubtitleDecoderFactory")
        self.id = id
        factory = ModuleObject(vtable, lifetime: lifetime)
    }

    public func support(for format: SubtitleFormat) -> DecoderSupport {
        let vtable = factory.vtable
        let arena = ABIArena()
        var reason = FlowError.empty()
        let code = vtable.support?(vtable.ctx, arena.subtitleFormat(format), &reason) ?? FLOW_SUPPORT_NONE
        return DecoderSupport(code, reason: HostState.takeMessage(&reason))
    }

    public func make(_ format: SubtitleFormat) throws(ModuleError) -> TestSubtitleDecoder {
        let vtable = factory.vtable
        let arena = ABIArena()
        var decoder = FlowSubtitleDecoder.empty()
        try checked { vtable.make?(vtable.ctx, arena.subtitleFormat(format), &decoder, $0) ?? FLOW_ERROR_FAILED }
        return try TestSubtitleDecoder(decoder, factory: factory)
    }
}

/// A `FlowSubtitleDecoder` the module made; destroyed when released.
public final class TestSubtitleDecoder {
    public let kind: SubtitleKind
    /// `nil` for bitmap subtitles.
    public let assHeader: String?
    private let vtable: FlowSubtitleDecoder
    private let factory: ModuleObject<FlowSubtitleDecoderFactory>

    init(_ vtable: FlowSubtitleDecoder, factory: ModuleObject<FlowSubtitleDecoderFactory>) throws(ModuleError) {
        // Checked before any stored property, so a throw runs no deinit.
        let kind: SubtitleKind? = switch vtable.kind?(vtable.ctx) {
        case FLOW_SUBTITLE_ASS: .ass
        case FLOW_SUBTITLE_BITMAP: .bitmap
        default: nil
        }
        do throws(ModuleError) {
            try require([("decode", vtable.decode != nil), ("flush", vtable.flush != nil)], in: "FlowSubtitleDecoder")
            guard kind != nil else { throw ModuleError(.failed, "subtitle kind is neither ASS nor bitmap") }
        } catch {
            vtable.destroy?(vtable.ctx)
            throw error
        }
        // swiftlint:disable:next force_unwrapping - Checked above.
        self.kind = kind!
        assHeader = kind == .ass ? vtable.ass_header?(vtable.ctx).optionalString : nil
        self.vtable = vtable
        self.factory = factory
    }

    deinit {
        vtable.destroy?(vtable.ctx)
    }

    /// The events the packet added, copied as Flow copies them.
    public func decode(_ packet: TestPacket) throws(ModuleError) -> [SubtitleEvent] {
        let vtable = vtable
        var events: [SubtitleEvent] = []
        try withUnsafeMutablePointer(to: &events) { events throws(ModuleError) in
            var sink = FlowSubtitleEventSink.empty()
            sink.ctx = UnsafeMutableRawPointer(events)
            sink.add_ass = { ctx, event in
                guard let ctx, let event else { return }
                let ass = FlowASSEvent(reading: event)
                guard let pts = ass.pts.mediaTime else { return }
                ctx.assumingMemoryBound(to: [SubtitleEvent].self).pointee
                    .append(.ass(ASSEvent(pts: pts, duration: ass.duration.mediaTime, line: ass.line.string)))
            }
            sink.add_bitmap = { ctx, event in
                guard let ctx, let event, let bitmap = BitmapEvent(FlowBitmapEvent(reading: event)) else { return }
                ctx.assumingMemoryBound(to: [SubtitleEvent].self).pointee.append(.bitmap(bitmap))
            }
            try packet.withFlowPacket { packet throws(ModuleError) in
                try checked { vtable.decode?(vtable.ctx, packet, &sink, $0) ?? FLOW_ERROR_FAILED }
            }
        }
        return events
    }

    public func flush() {
        vtable.flush?(vtable.ctx)
    }
}

extension BitmapEvent {
    /// `nil` without a time; rects without pixels are left out, as Flow leaves them.
    init?(_ event: FlowBitmapEvent) {
        guard let pts = event.pts.mediaTime else { return nil }
        var rects: [BitmapRect] = []
        if let list = event.rects {
            for index in 0..<Int(event.rect_count) {
                guard let pointer = list[index] else { continue }
                let rect = FlowBitmapRect(reading: pointer)
                guard let pixels = rect.pixels, rect.width > 0, rect.height > 0, Int(rect.stride) >= Int(rect.width) * 4 else { continue }
                rects.append(BitmapRect(
                    frame: PixelRect(x: Int(rect.x), y: Int(rect.y), width: Int(rect.width), height: Int(rect.height)),
                    stride: Int(rect.stride),
                    pixels: Array(UnsafeBufferPointer(start: pixels, count: Int(rect.stride) * Int(rect.height)))
                ))
            }
        }
        self.init(
            pts: pts,
            duration: event.duration.mediaTime,
            canvasSize: PixelSize(width: Int(max(event.canvas_width, 0)), height: Int(max(event.canvas_height, 0))),
            rects: rects
        )
    }
}
