import FlowModuleSDK
import FlowModuleSDKTesting
import Foundation
import Testing

/// Registers against Flow's rules and logs each result: video twice under one id, subtitles outside `uses`. Keeps its
/// registry, as a module may.
final class RuleModule: FlowModule {
    static let uses: Set<Capability> = [.mediaDemuxer, .videoDecoder, .audioDecoder]
    @MainActor static var registry: ComponentRegistry?

    let host: ModuleHost

    init(host: ModuleHost) {
        self.host = host
    }

    func activate(_ components: ComponentRegistry) throws {
        Self.registry = components
        log("demuxer") { try components.register(SampleDemuxerFactory(host: host)) }
        log("video") { try components.register(SampleVideoDecoderFactory(host: host)) }
        log("video again") { try components.register(SampleVideoDecoderFactory(host: host)) }
        log("audio") { try components.register(SampleAudioDecoderFactory()) }
        log("subtitle") { try components.register(SampleSubtitleDecoderFactory()) }
    }

    private func log(_ what: String, _ register: () throws -> Void) {
        do {
            try register()
            host.log(.info, "\(what): ok")
        } catch {
            host.log(.info, "\(what): \(error)")
        }
    }
}

/// Fails to activate.
final class FailingModule: FlowModule {
    static let uses: Set<Capability> = []

    init(host: ModuleHost) {}

    func activate(_ components: ComponentRegistry) throws {
        throw CocoaError(.featureUnsupported)
    }
}

@MainActor
struct ModuleTests {
    @Test func entryListsUsesAndSeesFlowsCapabilities() throws {
        let host = try TestHost(entry: sampleEntry)
        #expect(host.uses == Capability.all.union(["x-unknown-to-flow"]))
        #expect(host.logs == [TestHost.LogEntry(.info, "capabilities 5")])
        #expect(!host.isActive)
    }

    @Test func entryFailureCarriesTheModulesCodeAndMessage() {
        #expect(throws: ModuleError(.incompatible, "Flow lacks media.demuxer")) {
            try TestHost(entry: sampleEntry, capabilities: [.videoDecoder])
        }
    }

    @Test func activateRegistersEveryComponent() throws {
        let host = try TestHost(entry: sampleEntry)
        try host.activate()
        #expect(host.mediaSources.map(\.id) == ["com.example.sample.source"])
        #expect(host.mediaSources.first?.schemes == ["sample"])
        #expect(host.demuxers.map(\.id) == ["com.example.sample.demuxer"])
        #expect(host.videoDecoders.map(\.id) == ["com.example.sample.video"])
        #expect(host.audioDecoders.map(\.id) == ["com.example.sample.audio"])
        #expect(host.subtitleDecoders.map(\.id) == ["com.example.sample.subtitle"])
        for kind in ["source", "demuxer", "video", "audio", "subtitle"] {
            #expect(host.logs.contains(TestHost.LogEntry(.info, "register \(kind) 0")), "\(kind)")
        }
    }

    @Test func registersOnlyCapabilitiesFlowLists() throws {
        let host = try TestHost(entry: sampleEntry, capabilities: Capability.all.subtracting([.audioDecoder]))
        try host.activate()
        #expect(host.audioDecoders.isEmpty)
        #expect(host.videoDecoders.count == 1)
        #expect(host.logs.contains(TestHost.LogEntry(.error, "register audio -5 audio.decoder is not used by both Flow and the module")))
    }

    @Test func registrationFollowsFlowsRules() throws {
        let host = try TestHost(entry: { FlowModuleSDK.entry(RuleModule.self, host: $0, module: $1, error: $2) })
        try host.activate()
        #expect(host.logs.map(\.message) == [
            "demuxer: ok",
            "video: ok",
            "video again: ok",
            "audio: ok",
            "subtitle: subtitles.decoder is not used by both Flow and the module (-5)",
        ])
        // As in Flow, factory ids need not be unique.
        #expect(host.videoDecoders.count == 2)

        host.deactivate()
        #expect(host.demuxers.isEmpty)
        #expect(throws: ModuleError(.revoked, "the module is deactivated")) {
            try RuleModule.registry?.register(SampleAudioDecoderFactory())
        }
        #expect(host.audioDecoders.isEmpty)
    }

    @Test func activateFailureCarriesTheModulesError() throws {
        let host = try TestHost(entry: { FlowModuleSDK.entry(FailingModule.self, host: $0, module: $1, error: $2) })
        #expect(throws: ModuleError.self) { try host.activate() }
        #expect(!host.isActive)
    }

    @Test func reactivationRegistersAgain() throws {
        let host = try TestHost(entry: sampleEntry)
        try host.activate()
        host.deactivate()
        #expect(host.videoDecoders.isEmpty)
        #expect(host.logs.last == TestHost.LogEntry(.info, "deactivate"))
        try host.activate()
        #expect(host.videoDecoders.count == 1)
    }

    @Test func storageDirectoryIsTheHosts() throws {
        let storage = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: storage) }
        let host = try TestHost(entry: sampleEntry, storage: storage)
        try host.activate()
        #expect(host.logs.contains(TestHost.LogEntry(.debug, "storage \(storage.path(percentEncoded: false))")))
        #expect(FileManager.default.fileExists(atPath: storage.path(percentEncoded: false)))

        let without = try TestHost(entry: sampleEntry)
        try without.activate()
        #expect(!without.logs.contains { $0.message.hasPrefix("storage") })
    }

    /// Destroyed only once retired and every object made from the module is released; the module's `deinit` runs then.
    @Test func retiredModuleIsDestroyedAfterItsObjects() throws {
        let host = try TestHost(entry: sampleEntry)
        try host.activate()
        var demuxer: TestDemuxer? = try host.demuxers[0].make(host.mediaSources[0].open(#require(URL(string: "sample://media"))))
        demuxer?.setEnabledTracks([0])
        var packet = try demuxer?.readPacket()
        #expect(host.liveReferences == 1)
        host.retire()
        #expect(!host.isActive)
        #expect(!host.isDestroyed)
        demuxer = nil
        #expect(!host.isDestroyed)
        packet = nil
        #expect(packet == nil)
        #expect(host.liveReferences == 0)
        #expect(host.isDestroyed)
        #expect(host.logs.last == TestHost.LogEntry(.info, "deinit"))
        #expect(throws: ModuleError(.failed, "the module is retired")) { try host.activate() }
    }
}
