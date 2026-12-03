import CoreVideo
import FlowModuleABI
import Foundation
import Testing

struct FlowModuleABITests {
    static let header = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .appending(path: "../../Sources/FlowModuleABI/include/flow_module.h")
        .standardizedFileURL

    /// A module's translation unit: an entry point that fills the module.
    static let entry = """
    #include "flow_module.h"
    static const FlowStr uses[] = {FLOW_STR(FLOW_CAP_VIDEO_DECODER)};
    int32_t flow_module_v0(const FlowHost *host, FlowModule *module, FlowError *error) {
        (void)host;
        (void)error;
        module->uses = uses;
        module->use_count = 1;
        return FLOW_OK;
    }
    FlowModuleEntry entry = flow_module_v0;
    """

    @Test(arguments: [
        ["clang", "-x", "c", "-std=c11"],
        ["clang++", "-x", "c++", "-std=c++11"],
    ])
    func compilesPedantically(_ language: [String]) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "entry.c")
        try Self.entry.write(to: source, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/xcrun")
        process.arguments = language + [
            "-fsyntax-only", "-pedantic", "-Werror", "-Wall", "-Wextra",
            "-I", Self.header.deletingLastPathComponent().path, source.path,
        ]
        let output = Pipe()
        process.standardError = output
        try process.run()
        let diagnostics = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(diagnostics)")
    }

    /// Every struct but FlowStr and FlowTime starts with `uint32_t size`, so it can grow.
    @Test func structsStartWithSize() throws {
        let text = try String(contentsOf: Self.header, encoding: .utf8)
        let structs = text.matches(of: /typedef struct (\w+) \{\n\s*([^\n]+)\n/)
        #expect(structs.count > 20)
        for match in structs where !["FlowStr", "FlowTime"].contains(match.output.1) {
            #expect(match.output.2 == "uint32_t size;", "\(match.output.1)")
        }
    }

    @Test func capabilitiesAreDomainAndComponent() {
        let capabilities = [
            FLOW_CAP_MEDIA_SOURCE, FLOW_CAP_MEDIA_DEMUXER, FLOW_CAP_VIDEO_DECODER, FLOW_CAP_AUDIO_DECODER,
            FLOW_CAP_SUBTITLES_DECODER,
        ]
        for capability in capabilities {
            #expect(capability.wholeMatch(of: /[a-z]+(\.[a-z0-9-]+){1,2}/) != nil, "\(capability)")
        }
        #expect(Set(capabilities).count == capabilities.count)
    }

    @Test(arguments: [
        (FLOW_PIXEL_FORMAT_NV12, "420v"), (FLOW_PIXEL_FORMAT_P010, "x420"), (FLOW_PIXEL_FORMAT_NV16, "422v"),
        (FLOW_PIXEL_FORMAT_P210, "x422"), (FLOW_PIXEL_FORMAT_NV24, "444v"), (FLOW_PIXEL_FORMAT_P410, "x444"),
        (FLOW_PIXEL_FORMAT_GRAY, "L008"), (FLOW_PIXEL_FORMAT_GRAY10, "L010"), (FLOW_PIXEL_FORMAT_YUV420P, "y420"),
        (FLOW_PIXEL_FORMAT_YUV422P, "Fy22"), (FLOW_PIXEL_FORMAT_YUV444P, "Fy44"), (FLOW_PIXEL_FORMAT_YUV420P10, "Fx20"),
        (FLOW_PIXEL_FORMAT_YUV422P10, "Fx22"), (FLOW_PIXEL_FORMAT_YUV444P10, "Fx44"),
    ])
    func pixelFormatIsItsFourCC(_ format: UInt32, _ fourCC: String) {
        #expect(format == fourCC.utf8.reduce(0) { $0 << 8 | UInt32($1) })
    }

    @Test func pixelFormatsAreCoreVideoTypes() {
        #expect(FLOW_PIXEL_FORMAT_NV12 == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_P010 == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_NV16 == kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_P210 == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_NV24 == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_P410 == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)
        #expect(FLOW_PIXEL_FORMAT_GRAY == kCVPixelFormatType_OneComponent8)
        #expect(FLOW_PIXEL_FORMAT_GRAY10 == kCVPixelFormatType_OneComponent10)
        #expect(FLOW_PIXEL_FORMAT_YUV420P == kCVPixelFormatType_420YpCbCr8Planar)
    }

    @Test func swiftSeesTheABI() {
        #expect(FLOW_MODULE_ABI_MAJOR == 0)
        // Swift defines the entry with @_cdecl, so it sees only the pointer type.
        let entry: FlowModuleEntry? = nil
        #expect(entry == nil)
    }
}
