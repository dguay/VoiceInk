import Foundation
import Testing
@testable import VoiceInk

struct CohereMetalKernelsTests {
    @Test(arguments: [([], false), (["Kernels.metal"], false), (["Kernels.metal", "Alignment.metal"], true)])
    func gpuEngineNeedsItsKernelSourcesInTheBuild(shipped: [String], expected: Bool) throws {
        let resources = FileManager.default.temporaryDirectory
            .appendingPathComponent("CohereMetalKernelsTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: resources) }
        let package = resources.appendingPathComponent(
            "cohere-metal_CohereMetal.bundle/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        for name in shipped {
            try Data("// kernel".utf8).write(to: package.appendingPathComponent(name))
        }

        #expect(CohereMetalSupport.hasBundledKernels(in: resources) == expected)
    }

    /// A build without the kernels must not offer a GPU download it can never run.
    @Test func gpuBundleIsOfferedOnlyWhenTheKernelsShipped() {
        guard !CohereMetalSupport.hasBundledKernels(in: Bundle.main.resourceURL) else { return }
        #expect(CohereMetalSupport.bundle(for: CohereMetalModelCatalog.cohereTranscribe2.modelName) == nil)
        #expect(CohereMetalSupport.preferredEngine(for: CohereMetalModelCatalog.cohereTranscribe2.modelName) == .standard)
    }
}
