//
//  SpeculativeDecodingTests.swift
//  MLX Code Tests
//
//  Speculative decoding: draft compatibility rules, stats plumbing from the generator to MLXService, and an
//  opt-in benchmark against real local models:
//
//    TEST_RUNNER_MLXCODE_INTEGRATION=1 TEST_RUNNER_MLXCODE_MODEL_PATH=<main> TEST_RUNNER_MLXCODE_DRAFT_PATH=<draft>
//
//  The benchmark prints decode tokens/s with and without the draft (median of 3 greedy runs) and checks the text
//  is identical, since speculative decoding must not change the main model's greedy output.
//

import XCTest
@testable import MLX_Code

final class SpeculativeDecodingTests: XCTestCase {

    func testTokenizerCompatibilityNeedsIdenticalNonEmptyEncodings() {
        XCTAssertTrue(MLXService.tokenizersCompatible(main: [1, 2, 3], draft: [1, 2, 3]))
        XCTAssertFalse(MLXService.tokenizersCompatible(main: [1, 2, 3], draft: [1, 2, 4]))
        XCTAssertFalse(MLXService.tokenizersCompatible(main: [], draft: []))
    }

    func testDraftTokensAreClamped() {
        XCTAssertEqual(MLXService.clampDraftTokens(0), 1)
        XCTAssertEqual(MLXService.clampDraftTokens(5), 5)
        XCTAssertEqual(MLXService.clampDraftTokens(99), 16)
    }

    func testGenerationStatsRates() {
        let s = GenerationStats(promptTokens: 10, generatedTokens: 100, promptSeconds: 0.5, generateSeconds: 4,
                                proposedDraftTokens: 80, acceptedDraftTokens: 60)
        XCTAssertEqual(s.tokensPerSecond, 25)
        XCTAssertEqual(s.acceptanceRate ?? 0, 0.75, accuracy: 1e-9)
        XCTAssertNil(GenerationStats(promptTokens: 1, generatedTokens: 1, promptSeconds: 0, generateSeconds: 0).acceptanceRate)
    }

    func testServiceKeepsStatsFromTheLastGeneration() async throws {
        let stats = GenerationStats(promptTokens: 5, generatedTokens: 2, promptSeconds: 0.1, generateSeconds: 0.1,
                                    proposedDraftTokens: 4, acceptedDraftTokens: 3)
        let (service, _) = AIKitTestSupport.mockService([.chunk("hi"), .chunk("!"), .stats(stats)])
        let text = try await service.chatCompletion(messages: [.user("x")])
        XCTAssertEqual(text, "hi!", "stats never leak into the reply text")
        let recorded = await service.lastGenerationStats
        XCTAssertEqual(recorded, stats)
    }

    func testDraftNeedsALoadedMainModel() async {
        let service = MLXService(generator: MockInferenceGenerator(events: []), model: MLXModel(name: "m", path: "/dev/null/m", isDownloaded: true))
        do {
            try await service.loadDraftModel(MLXModel(name: "d", path: "/dev/null/d", isDownloaded: true))
            XCTFail("expected noModelLoaded: the mock has no real container to pair a draft with")
        } catch {
            XCTAssertEqual(error.localizedDescription, MLXServiceError.noModelLoaded.localizedDescription)
        }
    }

    // MARK: - Opt-in benchmark with real models

    func testBenchmarkSpeculativeDecoding() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MLXCODE_INTEGRATION"] == "1", let mainPath = env["MLXCODE_MODEL_PATH"], let draftPath = env["MLXCODE_DRAFT_PATH"] else {
            throw XCTSkip("Set MLXCODE_INTEGRATION=1, MLXCODE_MODEL_PATH and MLXCODE_DRAFT_PATH to benchmark")
        }
        let service = MLXService.shared
        try await service.loadModel(MLXModel(name: "main", path: mainPath, isDownloaded: true))
        let messages: [Message] = [.user("Write a Swift function that returns the n-th Fibonacci number iteratively, with a doc comment and three XCTest cases.")]
        let params = ModelParameters(temperature: 0, maxTokens: 256)

        func run(_ label: String) async throws -> (tps: Double, text: String, acceptance: Double?) {
            _ = try await service.chatCompletion(messages: [.user("Say ok.")], parameters: ModelParameters(temperature: 0, maxTokens: 8)) // warm-up
            var rates: [Double] = []
            var text = ""
            var acceptance: Double?
            for _ in 0..<3 {
                text = try await service.chatCompletion(messages: messages, parameters: params)
                let last = await service.lastGenerationStats
                let stats = try XCTUnwrap(last)
                rates.append(stats.tokensPerSecond)
                acceptance = stats.acceptanceRate
            }
            let median = rates.sorted()[1]
            print("SPECULATIVE-BENCH \(label): median \(String(format: "%.1f", median)) tok/s over \(rates.map { String(format: "%.1f", $0) }) acceptance \(acceptance.map { String(format: "%.0f%%", $0 * 100) } ?? "-")")
            return (median, text, acceptance)
        }

        let baseline = try await run("main only")
        let n = Int(env["MLXCODE_DRAFT_TOKENS"] ?? "") ?? 4
        try await service.loadDraftModel(MLXModel(name: "draft", path: draftPath, isDownloaded: true), numDraftTokens: n)
        let speculative = try await run("main + draft (\(n) draft tokens)")
        print("SPECULATIVE-BENCH speedup: \(String(format: "%.2f", speculative.tps / baseline.tps))x")
        XCTAssertNotNil(speculative.acceptance, "the speculative path ran")
        XCTAssertEqual(speculative.text, baseline.text, "greedy output must not change")
        await service.unloadModel()
    }
}
