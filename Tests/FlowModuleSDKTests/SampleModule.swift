import CoreVideo
import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Synchronization

// A module written with the SDK, for the SDK's tests: a `sample` media source, a demuxer of its media, and decoders that
// make their output from the packet bytes. It logs what tests check through `TestHost.logs`.
//
// Media at sample://media (also sample://broken, sample://opener): "SAMPLE" then the packet count per track (4). Packets
// cycle video (track 0), audio (1), subtitles (2); each is 2 bytes, [index, track], at index / 25 s.

let sampleEntry: ModuleEntryPoint = { FlowModuleSDK.entry(SampleModule.self, host: $0, module: $1, error: $2) }

final class SampleModule: FlowModule {
    static let uses: Set<Capability> = Capability.all.union(["x-unknown-to-flow"])

    let host: ModuleHost

    init(host: ModuleHost) throws {
        guard host.capabilities.contains(.mediaDemuxer) else { throw ModuleError(.incompatible, "Flow lacks media.demuxer") }
        self.host = host
        host.log(.info, "capabilities \(host.capabilities.count)")
    }

    deinit {
        host.log(.info, "deinit")
    }

    func activate(_ components: ComponentRegistry) throws {
        registered("source") { try components.register(SampleSourceFactory()) }
        registered("demuxer") { try components.register(SampleDemuxerFactory(host: host)) }
        registered("video") { try components.register(SampleVideoDecoderFactory(host: host)) }
        registered("audio") { try components.register(SampleAudioDecoderFactory()) }
        registered("subtitle") { try components.register(SampleSubtitleDecoderFactory()) }
        if let directory = try? host.storageDirectory() { host.log(.debug, "storage \(directory.path(percentEncoded: false))") }
    }

    func deactivate() {
        host.log(.info, "deactivate")
    }

    /// Logs `register <kind>` with the code it failed with, or 0.
    private func registered(_ kind: String, _ register: () throws -> Void) {
        do {
            try register()
            host.log(.info, "register \(kind) 0")
        } catch let error as ModuleError {
            host.log(.error, "register \(kind) \(error.code.rawValue) \(error.message)")
        } catch {
            host.log(.error, "register \(kind) \(error)")
        }
    }
}

// MARK: Media source

struct SampleSourceFactory: MediaSourceFactory {
    let id = "com.example.sample.source"
    let schemes: Set<String> = ["sample"]

    func open(_ url: URL) throws -> SampleSource {
        guard url.host() != "fail" else { throw ModuleError(.failed, "cannot open \(url.absoluteString)") }
        return SampleSource(url: url)
    }
}

final class SampleSource: MediaSource {
    let url: URL
    private let cancelled = Atomic<Bool>(false)

    init(url: URL) {
        self.url = url
    }

    var bytes: [UInt8] { Array("SAMPLE".utf8) + [4] }
    var isSeekable: Bool { true }
    var length: Int64? { Int64(bytes.count) }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard !cancelled.load(ordering: .relaxed) else { throw ModuleError(.failed, "cancelled") }
        guard offset < bytes.count else { return 0 }
        let count = min(buffer.count, bytes.count - Int(offset))
        buffer.copyBytes(from: bytes[Int(offset)..<Int(offset) + count])
        return count
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }
}

// MARK: Demuxer

/// Whether `source` holds sample media, and its packet count per track.
private func header(_ source: some MediaSource) -> Int? {
    var bytes = [UInt8](repeating: 0, count: 7)
    guard let count = try? bytes.withUnsafeMutableBytes({ try source.read(into: $0, at: 0) }), count == 7,
          bytes[0..<6].elementsEqual("SAMPLE".utf8)
    else { return nil }
    return Int(bytes[6])
}

struct SampleDemuxerFactory: DemuxerFactory {
    let id = "com.example.sample.demuxer"
    let host: ModuleHost

    func probe(_ source: HostMediaSource) -> ProbeScore {
        header(source) == nil ? .unsupported : .certain
    }

    func make(_ source: HostMediaSource, opener: MediaOpener) throws -> SampleDemuxer {
        guard let count = header(source) else { throw ModuleError(.failed, "not sample media") }
        if source.url.host() == "opener" {
            let opened = try opener.open(URL(string: "sample://media")!)
            host.log(.info, "opened \(opened.length ?? -1) bytes")
            do {
                _ = try opener.open(URL(string: "sample://fail")!)
            } catch {
                host.log(.info, "open failed: \(error.message)")
            }
        }
        return SampleDemuxer(source: source, packetsPerTrack: count, broken: source.url.host() == "broken", host: host)
    }
}

/// Bytes a packet points into.
final class PacketStorage: Sendable {
    // Immutable after init; freed in deinit.
    nonisolated(unsafe) let bytes: UnsafeMutableRawBufferPointer

    init(_ values: [UInt8]) {
        bytes = .allocate(byteCount: values.count, alignment: 1)
        bytes.copyBytes(from: values)
    }

    deinit {
        bytes.deallocate()
    }
}

final class SampleDemuxer: Demuxer {
    static let video = VideoFormat(
        codec: "sample", codecTag: 0x7361_6D70, profile: 1, bitDepth: 10, chromaFormat: .yuv420, chromaBitDepth: 10,
        size: PixelSize(width: 64, height: 48),
        color: ColorInfo(primaries: 9, transfer: 16, matrix: 9, range: .full, chromaLocation: 2),
        hdr: HDRMetadata(
            displayPrimaries: [SIMD2(0.708, 0.292), SIMD2(0.170, 0.797), SIMD2(0.131, 0.046), SIMD2(0.3127, 0.3290)],
            displayLuminance: 0.005...1000, maxCLL: 1000, maxFALL: 400
        ),
        geometry: FrameGeometry(rotation: 90, mirrored: true, pixelAspectRatio: Rational(4, 3)),
        frameRate: Rational(25, 1), reorderDepth: 1, extradata: [1, 2, 3]
    )
    static let audio = AudioFormat(codec: "sample-pcm", sampleRate: 48_000, channelCount: 2, channelMask: 3, blockAlign: 8)
    static let subtitle = SubtitleFormat(codec: "sample-ass", size: PixelSize(width: 640, height: 480), extradata: Array("[Script Info]".utf8))

    static let tracks: [Track] = [
        Track(index: 0, format: .video(SampleDemuxer.video), duration: MediaTime(value: 1, timescale: 1), isDefault: true, language: "en", title: "Sample"),
        Track(index: 1, format: .audio(SampleDemuxer.audio)),
        Track(index: 2, format: .subtitle(SampleDemuxer.subtitle)),
    ]
    var tracks: [Track] { Self.tracks }
    let attachments = [Attachment(name: "font.ttf", mimeType: "font/ttf", data: Array("ttf".utf8))]
    private let source: HostMediaSource
    private let packetsPerTrack: Int
    private let broken: Bool
    private let host: ModuleHost
    private var next = 0
    private var read = 0
    private var enabled: Set<Int> = []
    private let cancelled = Atomic<Bool>(false)

    init(source: HostMediaSource, packetsPerTrack: Int, broken: Bool, host: ModuleHost) {
        self.source = source
        self.packetsPerTrack = packetsPerTrack
        self.broken = broken
        self.host = host
    }

    func setEnabledTracks(_ indices: Set<Int>) {
        enabled = indices
    }

    func readPacket() throws -> Packet? {
        guard !cancelled.load(ordering: .relaxed) else { throw ModuleError(.failed, "cancelled") }
        guard !broken || read < 2 else { throw ModuleError(.failed, "broken stream") }
        while next < packetsPerTrack * 3 {
            let index = next / 3, track = next % 3
            next += 1
            guard enabled.contains(track) else { continue }
            read += 1
            let storage = PacketStorage([UInt8(index), UInt8(track)])
            return Packet(
                trackIndex: track, pts: MediaTime(value: Int64(index), timescale: 25), duration: MediaTime(value: 1, timescale: 25),
                isKeyframe: true, bytes: UnsafeRawBufferPointer(storage.bytes), owner: host.makeReference(to: storage),
                trim: SampleTrim(start: track == 1 && index == 0 ? 2 : 0)
            )
        }
        return nil
    }

    func seek(to time: MediaTime, mode: SeekMode) throws {
        let index = Int(time.value * 25 / Int64(time.timescale))
        guard index <= packetsPerTrack else { throw ModuleError(.failed, "seek past the end") }
        next = max(index, 0) * 3
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }
}

// MARK: Video decoder

struct SampleVideoDecoderFactory: VideoDecoderFactory {
    let id = "com.example.sample.video"
    let host: ModuleHost

    func support(for format: VideoFormat, accepting: Set<VideoPixelFormat>) -> DecoderSupport {
        guard format.codec.hasPrefix("sample") else { return .none(reason: "only sample") }
        return accepting.contains(.nv12) ? .software : .none(reason: "NV12 is not accepted")
    }

    func make(_ configuration: VideoDecoderConfiguration, sink: FrameSink) throws -> SampleVideoDecoder {
        host.log(.info, "held \(configuration.heldFrames) background \(configuration.background)")
        // sample-bad: a layout the display never accepts, which Flow refuses.
        return try SampleVideoDecoder(configuration.format, output: configuration.format.codec == "sample-bad" ? .p010 : .nv12, sink: sink)
    }
}

/// Holds back one frame, with a count on its packet's owner, as a decoder that reorders does.
final class SampleVideoDecoder: VideoDecoder {
    let outputFormat: VideoPixelFormat
    let outputDelay = 1
    private let sink: FrameSink
    private let pool: CVPixelBufferPool
    private var held: (frame: VideoFrame, owner: HostReference?)?

    init(_ format: VideoFormat, output: VideoPixelFormat, sink: FrameSink) throws {
        outputFormat = output
        self.sink = sink
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: output.rawValue, kCVPixelBufferWidthKey: format.size.width,
            kCVPixelBufferHeightKey: format.size.height, kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard let pool else { throw ModuleError(.failed, "no pool") }
        self.pool = pool
    }

    deinit {
        held?.owner?.release()
    }

    func decode(_ packet: Packet) throws {
        let first = packet.bytes.first ?? 0
        if first == UInt8(ascii: "E") { throw ModuleError(.failed, "corrupt packet") }
        if first == UInt8(ascii: "R") { throw ModuleError(.resetRequired, "lost the session") }
        guard !packet.isDiscardable, let pts = packet.pts else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { throw ModuleError(.failed, "no pixel buffer") }
        pushHeld()
        packet.owner?.retain()
        held = (
            VideoFrame(
                pixelBuffer: buffer, pts: pts, duration: packet.duration,
                color: ColorInfo(primaries: 9, transfer: 16, matrix: 9, range: .full, chromaLocation: 2),
                geometry: FrameGeometry(rotation: 90, mirrored: true, pixelAspectRatio: Rational(4, 3)), generation: packet.generation
            ),
            packet.owner
        )
    }

    func drain() throws {
        pushHeld()
    }

    func flush() {
        held?.owner?.release()
        held = nil
    }

    private func pushHeld() {
        guard let held else { return }
        sink.push(held.frame)
        held.owner?.release()
        self.held = nil
    }
}

// MARK: Audio decoder

struct SampleAudioDecoderFactory: AudioDecoderFactory {
    let id = "com.example.sample.audio"

    func support(for format: AudioFormat) -> DecoderSupport {
        format.codec == "sample-pcm" ? .software : .none(reason: "only sample-pcm")
    }

    func make(_ format: AudioFormat, output: PCMFormat, sink: PCMSink) throws -> SampleAudioDecoder {
        guard (1...8).contains(output.channelCount) else { throw ModuleError(.failed, "1 to 8 channels") }
        return SampleAudioDecoder(channels: output.channelCount, sink: sink)
    }

    func passthroughFormat(for format: AudioFormat) -> PCMFormat? {
        format.codec == "eac3" ? PCMFormat(sampleRate: 192_000, channelCount: 2, passthrough: "eac3") : nil
    }
}

/// Four frames of `bytes[0] / 255` per packet, less its start trim.
final class SampleAudioDecoder: AudioDecoder {
    private let channels: Int
    private let sink: PCMSink

    init(channels: Int, sink: PCMSink) {
        self.channels = channels
        self.sink = sink
    }

    func decode(_ packet: Packet) throws {
        guard !packet.isDiscardable else { return }
        let frames = 4 - min(Int(packet.trim.start), 4)
        let samples = [Float](repeating: Float(packet.bytes.first ?? 0) / 255, count: frames * channels)
        samples.withUnsafeBufferPointer { sink.write($0, pts: packet.pts) }
    }

    func drain() throws {
        [Float](repeating: 0, count: channels).withUnsafeBufferPointer { sink.write($0, pts: nil) }
    }

    func flush() {}
}

// MARK: Subtitle decoder

struct SampleSubtitleDecoderFactory: SubtitleDecoderFactory {
    let id = "com.example.sample.subtitle"

    func support(for format: SubtitleFormat) -> DecoderSupport {
        ["sample-ass", "sample-bitmap"].contains(format.codec) ? .software : .none(reason: "only sample-ass and sample-bitmap")
    }

    func make(_ format: SubtitleFormat) throws -> SampleSubtitleDecoder {
        SampleSubtitleDecoder(kind: format.codec == "sample-bitmap" ? .bitmap : .ass)
    }
}

final class SampleSubtitleDecoder: SubtitleDecoder {
    let kind: SubtitleKind

    init(kind: SubtitleKind) {
        self.kind = kind
    }

    var assHeader: String? { kind == .ass ? "[Script Info]\nScriptType: v4.00+\n" : nil }

    func decode(_ packet: Packet, into events: SubtitleEventSink) throws {
        guard let pts = packet.pts else { return }
        switch kind {
        case .ass:
            events.add(ASSEvent(pts: pts, duration: packet.duration, line: "0,0,Default,,0,0,0,,Sample"))
        case .bitmap:
            let rect = BitmapRect(frame: PixelRect(x: 10, y: 20, width: 2, height: 2), stride: 8, pixels: [UInt8](repeating: 255, count: 16))
            events.add(BitmapEvent(pts: pts, duration: nil, canvasSize: PixelSize(width: 640, height: 480), rects: [rect]))
        }
    }

    func flush() {}
}
