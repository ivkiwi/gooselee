import CryptoKit
import Darwin
import Foundation
import GuesliCore

struct ONNXGigaAMTranscriptionResult: Sendable {
    let text: String
    let duration: TimeInterval
    let processingTime: TimeInterval
}

enum ONNXGigaAMChunking {
    static let sampleRate = 16_000

    static func mergeTranscripts(_ transcripts: [String]) -> String {
        var chunks = transcripts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard var merged = chunks.first?.split(separator: " ").map(String.init) else { return "" }
        chunks.removeFirst()

        for chunk in chunks {
            let words = chunk.split(separator: " ").map(String.init)
            let overlap = suffixPrefixOverlap(merged, words)
            merged.append(contentsOf: words.dropFirst(overlap))
        }
        return merged.joined(separator: " ")
    }

    private static func suffixPrefixOverlap(_ left: [String], _ right: [String]) -> Int {
        let limit = min(40, left.count, right.count)
        guard limit > 0 else { return 0 }
        for count in stride(from: limit, through: 1, by: -1) {
            let lhs = left.suffix(count).map(normalizedWord)
            let rhs = right.prefix(count).map(normalizedWord)
            if !lhs.contains(""), lhs == rhs { return count }
        }
        return 0
    }

    private static func normalizedWord(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

enum ONNXGigaAMModelStore {
    static let backendIdentifier = "gigaam_v3"
    static let modelID = "istupakov/gigaam-v3-onnx:e2e-ctc-int8"
    static let cacheRelativePath = "Models/gigaam-v3-onnx-e2e-ctc-int8"
    static let downloadedModelSizeLabel = "~219 MB"

    struct DownloadArtifact: Sendable {
        let url: URL
        let expectedSHA256: String
        let minimumBytes: Int64
    }

    static let modelArtifact = DownloadArtifact(
        url: URL(string: "https://huggingface.co/istupakov/gigaam-v3-onnx/resolve/322c3b29492673eb7d0b434bfa9dfb8653e34d02/v3_e2e_ctc.int8.onnx?download=true")!,
        expectedSHA256: "2e3fcb7a7b66030336fd10c2fcfb033bd1dc7e1bf238fe5cfd83b1d0cfc9d28e",
        minimumBytes: 224_000_000
    )
    static let vocabularyArtifact = DownloadArtifact(
        url: URL(string: "https://huggingface.co/istupakov/gigaam-v3-onnx/resolve/322c3b29492673eb7d0b434bfa9dfb8653e34d02/v3_e2e_ctc_vocab.txt?download=true")!,
        expectedSHA256: "142de7570b3de5b3035ce111a89c228e80e6085273731d944093ddf24fa539cd",
        minimumBytes: 1_900
    )
    static let onnxASRWheelArtifact = DownloadArtifact(
        url: URL(string: "https://files.pythonhosted.org/packages/6a/60/2fa469a2ee674c35ab48821a1039762ae7b9d0b88188ac1012e779477f76/onnx_asr-0.12.0-py3-none-any.whl")!,
        expectedSHA256: "5e7ceca454609819ea7833f61e2302e0c8f6ece4f8a78b66c5daba53cb51de4a",
        minimumBytes: 3_900_000
    )
    static let preprocessorSHA256 = "919c3bc8a434b6e733e5fe5dcd247974d0a7b1f2bc5b6995b6ad55f7225e014d"

    static func cacheDirectory(fileManager: FileManager = .default) -> URL {
        GuesliPaths.defaultSupportDirectoryURL(
            appName: AppIdentity.supportDirectoryName,
            fileManager: fileManager
        ).appendingPathComponent(cacheRelativePath, isDirectory: true)
    }

    static func modelURL(fileManager: FileManager = .default) -> URL {
        cacheDirectory(fileManager: fileManager).appendingPathComponent("v3_e2e_ctc.int8.onnx")
    }

    static func vocabularyURL(fileManager: FileManager = .default) -> URL {
        cacheDirectory(fileManager: fileManager).appendingPathComponent("v3_e2e_ctc_vocab.txt")
    }

    static func preprocessorURL(fileManager: FileManager = .default) -> URL {
        cacheDirectory(fileManager: fileManager).appendingPathComponent("gigaam_v3.onnx")
    }

    static func isAvailableLocally(fileManager: FileManager = .default) -> Bool {
        isCompleteModelDirectory(cacheDirectory(fileManager: fileManager), fileManager: fileManager)
    }

    static func isCompleteModelDirectory(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        fileMeetsMinimum(directory.appendingPathComponent("v3_e2e_ctc.int8.onnx"), bytes: 224_000_000, fileManager: fileManager)
            && fileMeetsMinimum(directory.appendingPathComponent("v3_e2e_ctc_vocab.txt"), bytes: 1_900, fileManager: fileManager)
            && fileMeetsMinimum(directory.appendingPathComponent("gigaam_v3.onnx"), bytes: 40_000, fileManager: fileManager)
    }

    static func deleteModelFiles(fileManager: FileManager = .default) throws {
        let directory = cacheDirectory(fileManager: fileManager)
        guard fileManager.fileExists(atPath: directory.path) else { return }
        GuesliPaths.preconditionSafeForTestWrite(directory)
        try fileManager.removeItem(at: directory)
    }

    static func downloadIfNeeded(progress: ((Double, String?) -> Void)? = nil) async throws -> URL {
        let finalDirectory = cacheDirectory()
        if isAvailableLocally() {
            progress?(1, nil)
            return finalDirectory
        }

        let fileManager = FileManager.default
        let root = finalDirectory.deletingLastPathComponent()
        GuesliPaths.preconditionSafeForTestWrite(root)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let partial = root.appendingPathComponent("onnx-gigaam.partial-\(UUID().uuidString)", isDirectory: true)
        let extraction = root.appendingPathComponent("onnx-gigaam.extract-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fileManager.removeItem(at: partial)
            try? fileManager.removeItem(at: extraction)
        }
        try fileManager.createDirectory(at: partial, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: extraction, withIntermediateDirectories: true)

        let model = partial.appendingPathComponent("v3_e2e_ctc.int8.onnx")
        progress?(0.01, "Downloading GigaAM E2E CTC INT8...")
        try await downloadWithRetry(from: modelArtifact.url, to: model) { fraction in
            progress?(0.01 + 0.93 * fraction, "Downloading GigaAM E2E CTC INT8...")
        }
        try validateDownloadedArtifact(modelArtifact, at: model, fileManager: fileManager)

        let vocabulary = partial.appendingPathComponent("v3_e2e_ctc_vocab.txt")
        try await downloadWithRetry(from: vocabularyArtifact.url, to: vocabulary)
        try validateDownloadedArtifact(vocabularyArtifact, at: vocabulary, fileManager: fileManager)

        let wheel = partial.appendingPathComponent("onnx_asr-0.12.0-py3-none-any.whl")
        progress?(0.95, "Installing GigaAM preprocessor...")
        try await downloadWithRetry(from: onnxASRWheelArtifact.url, to: wheel)
        try validateDownloadedArtifact(onnxASRWheelArtifact, at: wheel, fileManager: fileManager)
        try extractWheel(wheel, to: extraction)
        let extractedPreprocessor = extraction
            .appendingPathComponent("onnx_asr/preprocessors/data/gigaam_v3.onnx")
        let preprocessor = partial.appendingPathComponent("gigaam_v3.onnx")
        guard sha256Hex(for: extractedPreprocessor) == preprocessorSHA256 else {
            throw modelError(4, "GigaAM preprocessor checksum mismatch.")
        }
        try fileManager.copyItem(at: extractedPreprocessor, to: preprocessor)
        try fileManager.removeItem(at: wheel)

        guard isCompleteModelDirectory(partial, fileManager: fileManager) else {
            throw modelError(5, "GigaAM ONNX model did not finish installing.")
        }
        GuesliPaths.preconditionSafeForTestWrite(finalDirectory)
        try? fileManager.removeItem(at: finalDirectory)
        try fileManager.moveItem(at: partial, to: finalDirectory)
        progress?(1, nil)
        return finalDirectory
    }

    static func validateDownloadedArtifact(
        _ artifact: DownloadArtifact,
        at url: URL,
        fileManager: FileManager = .default
    ) throws {
        guard fileMeetsMinimum(url, bytes: artifact.minimumBytes, fileManager: fileManager) else {
            try? fileManager.removeItem(at: url)
            throw modelError(2, "Downloaded file is truncated: \(artifact.url.lastPathComponent)")
        }
        let actual = sha256Hex(for: url)
        guard actual == artifact.expectedSHA256 else {
            try? fileManager.removeItem(at: url)
            throw modelError(3, "Checksum mismatch for \(artifact.url.lastPathComponent); downloaded file deleted.")
        }
    }

    static func fileMeetsMinimum(_ url: URL, bytes: Int64, fileManager: FileManager) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return false }
        return size.int64Value >= bytes
    }

    private static func sha256Hex(for url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func extractWheel(_ wheel: URL, to directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", wheel.path, directory.path]
        let errorPipe = Pipe()
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let data = try? errorPipe.fileHandleForReading.readToEnd()
            let detail = data.flatMap { String(data: $0, encoding: .utf8) } ?? "unknown error"
            throw modelError(6, "Could not extract GigaAM preprocessor: \(detail)")
        }
    }

    static func modelError(_ code: Int, _ description: String) -> NSError {
        NSError(domain: "ONNXGigaAMModelStore", code: code, userInfo: [NSLocalizedDescriptionKey: description])
    }
}

/// A GigaAM RNNT model downloaded as pinned ONNX files and run by the ONNX helper.
struct ONNXGigaAMRNNTModelStore: Sendable {
    typealias DownloadArtifact = ONNXGigaAMModelStore.DownloadArtifact

    let backendIdentifier: String
    let modelID: String
    let label: String
    let cacheRelativePath: String
    let downloadedModelSizeLabel: String
    let artifacts: [DownloadArtifact]

    private static func v4ReleaseArtifact(_ name: String, sha256: String, bytes: Int64) -> DownloadArtifact {
        DownloadArtifact(
            url: URL(string: "https://github.com/ivkiwi/gooselee/releases/download/gigaam-v4-rnnt-onnx-1/\(name)")!,
            expectedSHA256: sha256,
            minimumBytes: bytes
        )
    }

    private static func multilingualV2Artifact(_ name: String, sha256: String, bytes: Int64) -> DownloadArtifact {
        DownloadArtifact(
            url: URL(string: "https://huggingface.co/istupakov/gigaam-multilingual-v2-onnx/resolve/17927d665c404e35936459843eba21c2307b150a/\(name)?download=true")!,
            expectedSHA256: sha256,
            minimumBytes: bytes
        )
    }

    private static let v4Preprocessor = v4ReleaseArtifact(
        "gigaam_v4_preprocessor.onnx",
        sha256: "b62e6c6df7f1c769e447b98bff9d8c471a5fc5738cea100fd807f3b1f60ea1f6",
        bytes: 79_440
    )

    /// INT8 encoder plus the greedy RNNT `advance` graph, exported by scripts/export_gigaam_v4_onnx.py.
    /// Artifacts: encoder, decoder, preprocessor, vocabulary.
    static let v4 = ONNXGigaAMRNNTModelStore(
        backendIdentifier: "gigaam_v4",
        modelID: "ai-sage/GigaAM-v4:rnnt-e2e-int8",
        label: "GigaAM v4 RNNT",
        cacheRelativePath: "Models/gigaam-v4-rnnt-onnx-int8",
        downloadedModelSizeLabel: "~255 MB",
        artifacts: [
            v4ReleaseArtifact(
                "v4_rnnt_encoder.int8.onnx",
                sha256: "71dc51bab169e4e51e242037bb4740d9171112a51cb39f5e86225da9eef08513",
                bytes: 241_601_162
            ),
            v4ReleaseArtifact(
                "v4_rnnt_advance.onnx",
                sha256: "559ac5a56145e906d05b3334f143db7f1847025fe5cb1312ae97e6886e8a146a",
                bytes: 12_753_376
            ),
            v4Preprocessor,
            v4ReleaseArtifact(
                "v4_rnnt_e2e_vocab.txt",
                sha256: "4af4f59269ff664ea6a55838b12fa0cb5e07bd5e019202b4d38b3fbc9275e923",
                bytes: 9_982
            ),
        ]
    )

    /// istupakov's onnx-asr export of the E2E head; its log-mel frontend matches GigaAM v4.
    /// Artifacts: encoder, decoder, preprocessor, vocabulary, joint.
    static let multilingualV2 = ONNXGigaAMRNNTModelStore(
        backendIdentifier: "gigaam_multilingual_v2",
        modelID: "istupakov/gigaam-multilingual-v2-onnx:e2e-rnnt-int8",
        label: "GigaAM Multilingual v2",
        cacheRelativePath: "Models/gigaam-multilingual-v2-rnnt-onnx-int8",
        downloadedModelSizeLabel: "~790 MB",
        artifacts: [
            multilingualV2Artifact(
                "multilingual_v2_rnnt_encoder.int8.onnx",
                sha256: "46e0f8c91474a861696f97ee9c8fd1b72ffa12ef7cb4f8aa15b3bbb06bd335a4",
                bytes: 780_869_687
            ),
            multilingualV2Artifact(
                "multilingual_v2_rnnt_e2e_decoder.int8.onnx",
                sha256: "4b6b6340a9049fb71622142d610f257e6ede4753f3a4488d6d8979e7df14cd20",
                bytes: 5_998_462
            ),
            v4Preprocessor,
            multilingualV2Artifact(
                "multilingual_v2_rnnt_e2e_vocab.txt",
                sha256: "0d6873073f5ba056dcd2ecd57654f27ff84c2474c7b399b6d39a9dfecdf533f1",
                bytes: 40_401
            ),
            multilingualV2Artifact(
                "multilingual_v2_rnnt_e2e_joint.int8.onnx",
                sha256: "d207290bbbe8f1288a07e1fe7238e5b455b727e781024affc8bc6c35c420f0a3",
                bytes: 1_766_674
            ),
        ]
    )

    func cacheDirectory(fileManager: FileManager = .default) -> URL {
        GuesliPaths.defaultSupportDirectoryURL(
            appName: AppIdentity.supportDirectoryName,
            fileManager: fileManager
        ).appendingPathComponent(cacheRelativePath, isDirectory: true)
    }

    func helperArguments(modelDirectory: URL) -> [String] {
        let paths = artifacts.map { modelDirectory.appendingPathComponent($0.url.lastPathComponent).path }
        var arguments = ["--model", paths[0], "--decoder", paths[1], "--preprocessor", paths[2], "--vocab", paths[3]]
        if paths.count > 4 { arguments += ["--joint", paths[4]] }
        return arguments
    }

    func isAvailableLocally(fileManager: FileManager = .default) -> Bool {
        isCompleteModelDirectory(cacheDirectory(fileManager: fileManager), fileManager: fileManager)
    }

    func isCompleteModelDirectory(_ directory: URL, fileManager: FileManager = .default) -> Bool {
        artifacts.allSatisfy {
            ONNXGigaAMModelStore.fileMeetsMinimum(
                directory.appendingPathComponent($0.url.lastPathComponent),
                bytes: $0.minimumBytes,
                fileManager: fileManager
            )
        }
    }

    func deleteModelFiles(fileManager: FileManager = .default) throws {
        let directory = cacheDirectory(fileManager: fileManager)
        guard fileManager.fileExists(atPath: directory.path) else { return }
        GuesliPaths.preconditionSafeForTestWrite(directory)
        try fileManager.removeItem(at: directory)
    }

    func downloadIfNeeded(progress: ((Double, String?) -> Void)? = nil) async throws -> URL {
        let finalDirectory = cacheDirectory()
        if isAvailableLocally() {
            progress?(1, nil)
            return finalDirectory
        }

        let fileManager = FileManager.default
        let root = finalDirectory.deletingLastPathComponent()
        GuesliPaths.preconditionSafeForTestWrite(root)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let partial = root.appendingPathComponent("onnx-\(backendIdentifier).partial-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: partial) }
        try fileManager.createDirectory(at: partial, withIntermediateDirectories: true)

        let totalBytes = Double(artifacts.reduce(0) { $0 + $1.minimumBytes })
        let status = "Downloading \(label) INT8..."
        var completedFraction = 0.0
        progress?(0.01, status)
        for artifact in artifacts {
            let destination = partial.appendingPathComponent(artifact.url.lastPathComponent)
            let base = completedFraction
            let weight = Double(artifact.minimumBytes) / totalBytes
            try await downloadWithRetry(from: artifact.url, to: destination) { fraction in
                progress?(0.01 + 0.98 * (base + weight * fraction), status)
            }
            try ONNXGigaAMModelStore.validateDownloadedArtifact(artifact, at: destination, fileManager: fileManager)
            completedFraction += weight
        }

        guard isCompleteModelDirectory(partial, fileManager: fileManager) else {
            throw ONNXGigaAMModelStore.modelError(5, "\(label) ONNX model did not finish installing.")
        }
        GuesliPaths.preconditionSafeForTestWrite(finalDirectory)
        try? fileManager.removeItem(at: finalDirectory)
        try fileManager.moveItem(at: partial, to: finalDirectory)
        progress?(1, nil)
        return finalDirectory
    }
}

/// Language conditioning for GigaAM Multilingual v2; the helper averages the one-hot language slots.
enum GigaAMMultilingualLanguage: String, CaseIterable, Sendable {
    case russianEnglish = "ru-en"
    case auto

    static let defaultLanguage: Self = .russianEnglish

    var label: String {
        switch self {
        case .russianEnglish: return String(localized: "Russian + English")
        case .auto: return String(localized: "Auto-detect")
        }
    }

    /// Slot ids from the model's language_slots config: auto 0, ru 1, en 2.
    var helperSlots: String {
        switch self {
        case .russianEnglish: return "1,2"
        case .auto: return "0"
        }
    }

    static func resolved(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? defaultLanguage
    }
}

/// Which GigaAM ONNX model a transcriber and its helper process run.
enum ONNXGigaAMVariant: Sendable {
    case v3
    case rnnt(ONNXGigaAMRNNTModelStore)

    static let v4 = ONNXGigaAMVariant.rnnt(.v4)
    static let multilingualV2 = ONNXGigaAMVariant.rnnt(.multilingualV2)

    var isAvailableLocally: Bool {
        switch self {
        case .v3: return ONNXGigaAMModelStore.isAvailableLocally()
        case .rnnt(let store): return store.isAvailableLocally()
        }
    }

    var cacheDirectory: URL {
        switch self {
        case .v3: return ONNXGigaAMModelStore.cacheDirectory()
        case .rnnt(let store): return store.cacheDirectory()
        }
    }

    func downloadIfNeeded(progress: ((Double, String?) -> Void)?) async throws -> URL {
        switch self {
        case .v3: return try await ONNXGigaAMModelStore.downloadIfNeeded(progress: progress)
        case .rnnt(let store): return try await store.downloadIfNeeded(progress: progress)
        }
    }

    func helperArguments(modelDirectory: URL) -> [String] {
        switch self {
        case .v3:
            return [
                "--model", modelDirectory.appendingPathComponent("v3_e2e_ctc.int8.onnx").path,
                "--preprocessor", modelDirectory.appendingPathComponent("gigaam_v3.onnx").path,
                "--vocab", modelDirectory.appendingPathComponent("v3_e2e_ctc_vocab.txt").path,
            ]
        case .rnnt(let store):
            return store.helperArguments(modelDirectory: modelDirectory)
        }
    }
}

private final class ONNXGigaAMLineReader: @unchecked Sendable {
    private let handle: FileHandle
    private var buffer = Data()

    init(handle: FileHandle) {
        self.handle = handle
    }

    func readLine(timeout: TimeInterval? = nil) throws -> Data {
        let deadline = timeout.map {
            DispatchTime.now().uptimeNanoseconds + UInt64(max(0, $0) * 1_000_000_000)
        }
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[..<newline]
                buffer.removeSubrange(...newline)
                return Data(line)
            }
            try Task.checkCancellation()
            let waitMilliseconds: Int32
            if let deadline {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else {
                    throw NSError(domain: "ONNXGigaAMHelper", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "GigaAM ONNX helper timed out waiting for a response.",
                    ])
                }
                let remainingMilliseconds = (deadline - now + 999_999) / 1_000_000
                waitMilliseconds = Int32(min(remainingMilliseconds, 100))
            } else {
                waitMilliseconds = 100
            }
            var descriptor = pollfd(
                fd: handle.fileDescriptor,
                events: Int16(POLLIN | POLLHUP | POLLERR),
                revents: 0
            )
            let pollResult = Darwin.poll(&descriptor, 1, waitMilliseconds)
            if pollResult == 0 { continue }
            if pollResult < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: "ONNXGigaAMHelper", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "Could not read from GigaAM ONNX helper: \(String(cString: strerror(errno)))",
                ])
            }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let byteCount = Darwin.read(handle.fileDescriptor, &chunk, chunk.count)
            if byteCount < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: "ONNXGigaAMHelper", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "Could not read from GigaAM ONNX helper: \(String(cString: strerror(errno)))",
                ])
            }
            guard byteCount > 0 else {
                throw NSError(domain: "ONNXGigaAMHelper", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "GigaAM ONNX helper exited before returning a result.",
                ])
            }
            buffer.append(contentsOf: chunk.prefix(byteCount))
        }
    }
}

final class ONNXGigaAMHelperProcess: @unchecked Sendable {
    static let readyTimeout: TimeInterval = 30
    static let responseTimeout: TimeInterval = 180

    private struct Ready: Decodable { let ready: Bool }
    private struct Response: Decodable {
        let text: String?
        let error: String?
    }

    private let process: Process
    private let input: FileHandle
    private let reader: ONNXGigaAMLineReader
    private let requestLock = NSLock()
    private let lifecycleLock = NSLock()
    private var terminated = false

    private init(process: Process, input: FileHandle, reader: ONNXGigaAMLineReader) {
        self.process = process
        self.input = input
        self.reader = reader
    }

    static func start(
        modelDirectory: URL,
        variant: ONNXGigaAMVariant = .v3,
        readyTimeout: TimeInterval = ONNXGigaAMHelperProcess.readyTimeout,
        helperURLOverride: URL? = nil
    ) throws -> ONNXGigaAMHelperProcess {
        let helper = try helperURLOverride ?? helperURL()
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        process.executableURL = helper
        process.arguments = variant.helperArguments(modelDirectory: modelDirectory)
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.standardError
        try process.run()
        let instance = ONNXGigaAMHelperProcess(
            process: process,
            input: stdin.fileHandleForWriting,
            reader: ONNXGigaAMLineReader(handle: stdout.fileHandleForReading)
        )
        do {
            let ready = try JSONDecoder().decode(
                Ready.self,
                from: instance.reader.readLine(timeout: readyTimeout)
            )
            guard ready.ready else { throw helperError("GigaAM ONNX helper did not become ready.") }
            return instance
        } catch {
            instance.terminate()
            throw error
        }
    }

    func transcribe(
        wavURL: URL,
        languageSlots: String? = nil,
        responseTimeout: TimeInterval = ONNXGigaAMHelperProcess.responseTimeout
    ) throws -> String {
        requestLock.lock()
        defer { requestLock.unlock() }
        lifecycleLock.lock()
        let canRun = !terminated && process.isRunning
        lifecycleLock.unlock()
        guard canRun else { throw Self.helperError("GigaAM ONNX helper is not running.") }
        guard !wavURL.path.contains("\n"), !wavURL.path.contains("\t") else { throw Self.helperError("Invalid WAV path.") }
        let request = wavURL.path + (languageSlots.map { "\t" + $0 } ?? "")
        try input.write(contentsOf: Data((request + "\n").utf8))
        let response: Response
        do {
            response = try JSONDecoder().decode(
                Response.self,
                from: reader.readLine(timeout: responseTimeout)
            )
        } catch let error as NSError where error.domain == "ONNXGigaAMHelper" && error.code == 3 {
            terminate()
            throw error
        }
        if let error = response.error { throw Self.helperError(error) }
        return response.text ?? ""
    }

    func terminate() {
        lifecycleLock.lock()
        guard !terminated else {
            lifecycleLock.unlock()
            return
        }
        terminated = true
        lifecycleLock.unlock()
        // Never take requestLock here: request may be blocked reading inference output.
        // Terminating process closes pipe and unblocks cancellation promptly.
        if process.isRunning { process.terminate() }
        try? input.close()
    }

    var isRunning: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return !terminated && process.isRunning
    }

    private static func helperURL() throws -> URL {
        if let override = ProcessInfo.processInfo.environment["GUESLI_ONNX_GIGAAM_HELPER"], !override.isEmpty {
            let url = URL(fileURLWithPath: override)
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                throw helperError("GUESLI_ONNX_GIGAAM_HELPER is not executable: \(url.path)")
            }
            return url
        }
        guard let executable = Bundle.main.executableURL else {
            throw helperError("Cannot locate GigaAM ONNX helper.")
        }
        let url = executable.deletingLastPathComponent().appendingPathComponent("onnx-gigaam-helper")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw helperError("GigaAM ONNX helper is missing from app bundle: \(url.path)")
        }
        return url
    }

    private static func helperError(_ description: String) -> NSError {
        NSError(domain: "ONNXGigaAMHelper", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
    }
}

actor ONNXGigaAMTranscriber {
    typealias HelperStarter = @Sendable (URL) throws -> ONNXGigaAMHelperProcess

    private var loadedDirectory: URL?
    private var activeDownloadTask: Task<URL, Error>?
    private var activeHelperStart: (id: UUID, task: Task<ONNXGigaAMHelperProcess, Error>)?
    private var helper: ONNXGigaAMHelperProcess?
    private var generation = 0
    private let variant: ONNXGigaAMVariant
    private let helperStarter: HelperStarter
    private var languageSlots: String?

    init(variant: ONNXGigaAMVariant = .v3, helperStarter: HelperStarter? = nil) {
        self.variant = variant
        self.helperStarter = helperStarter ?? { directory in
            try ONNXGigaAMHelperProcess.start(modelDirectory: directory, variant: variant)
        }
        if case .rnnt(let store) = variant, store.backendIdentifier == ONNXGigaAMRNNTModelStore.multilingualV2.backendIdentifier {
            languageSlots = GigaAMMultilingualLanguage.defaultLanguage.helperSlots
        }
    }

    /// Applies to the next request; the helper reads the language per request, so no restart is needed.
    func setLanguage(_ language: GigaAMMultilingualLanguage) {
        languageSlots = language.helperSlots
    }

    func loadModels(progress: ((Double, String?) -> Void)? = nil) async throws {
        let expectedGeneration = generation
        let directory: URL
        if variant.isAvailableLocally {
            directory = variant.cacheDirectory
            progress?(0.98, "Starting GigaAM ONNX...")
        } else if let activeDownloadTask {
            directory = try await activeDownloadTask.value
        } else {
            let variant = self.variant
            let task = Task { try await variant.downloadIfNeeded(progress: progress) }
            activeDownloadTask = task
            do {
                directory = try await task.value
                activeDownloadTask = nil
            } catch {
                if generation == expectedGeneration { activeDownloadTask = nil }
                throw error
            }
        }
        try Task.checkCancellation()
        guard generation == expectedGeneration else { throw CancellationError() }
        try await ensureHelperStarted(directory: directory, expectedGeneration: expectedGeneration)
        try Task.checkCancellation()
        guard generation == expectedGeneration else {
            helper?.terminate()
            helper = nil
            throw CancellationError()
        }
        loadedDirectory = directory
        progress?(1, nil)
    }

    private func ensureHelperStarted(directory: URL, expectedGeneration: Int) async throws {
        if helper?.isRunning != true {
            let start: (id: UUID, task: Task<ONNXGigaAMHelperProcess, Error>)
            if let activeHelperStart {
                start = activeHelperStart
            } else {
                let id = UUID()
                let helperStarter = self.helperStarter
                let task = Task.detached {
                    try helperStarter(directory)
                }
                start = (id, task)
                activeHelperStart = start
            }
            let startedHelper: ONNXGigaAMHelperProcess
            do {
                startedHelper = try await start.task.value
            } catch {
                if activeHelperStart?.id == start.id { activeHelperStart = nil }
                throw error
            }
            if activeHelperStart?.id == start.id { activeHelperStart = nil }
            guard generation == expectedGeneration else {
                startedHelper.terminate()
                throw CancellationError()
            }
            helper = startedHelper
        }
    }

#if DEBUG
    func loadHelperForTesting(modelDirectory: URL) async throws {
        let expectedGeneration = generation
        try await ensureHelperStarted(directory: modelDirectory, expectedGeneration: expectedGeneration)
        try Task.checkCancellation()
        guard generation == expectedGeneration else { throw CancellationError() }
    }
#endif

    func shutdown() async {
        generation += 1
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        activeHelperStart?.task.cancel()
        activeHelperStart = nil
        helper?.terminate()
        helper = nil
        loadedDirectory = nil
    }

    func transcribe(wavURL: URL) async throws -> ONNXGigaAMTranscriptionResult {
        let prepared = try await AudioFileImportController.prepareAudioForImport(sourceURL: wavURL)
        defer { try? FileManager.default.removeItem(at: prepared.wavURL) }
        return try await transcribe(samples: prepared.samples, sampleRate: ONNXGigaAMChunking.sampleRate)
    }

    func transcribe(samples: [Float], sampleRate: Int) async throws -> ONNXGigaAMTranscriptionResult {
        try await transcribe(samplesBatch: [samples], sampleRate: sampleRate).first
            ?? ONNXGigaAMTranscriptionResult(text: "", duration: 0, processingTime: 0)
    }

    func transcribe(samplesBatch: [[Float]], sampleRate: Int) async throws -> [ONNXGigaAMTranscriptionResult] {
        guard sampleRate == ONNXGigaAMChunking.sampleRate else {
            throw NSError(domain: "ONNXGigaAMTranscriber", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "GigaAM ONNX expects 16 kHz mono audio.",
            ])
        }
        guard !samplesBatch.isEmpty else { return [] }
        guard loadedDirectory != nil, let helper, helper.isRunning else {
            throw NSError(domain: "ONNXGigaAMTranscriber", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "GigaAM ONNX is not loaded. Download and load it before transcribing.",
            ])
        }

        let started = CFAbsoluteTimeGetCurrent()
        let languageSlots = self.languageSlots
        let workDirectory = AppTemporaryDirectories.url(named: AppTemporaryDirectories.wavTemp)
            .appendingPathComponent("onnx-gigaam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDirectory) }

        var texts = Array(repeating: "", count: samplesBatch.count)
        for (index, samples) in samplesBatch.enumerated() where !samples.isEmpty {
            try Task.checkCancellation()
            let wavURL = workDirectory.appendingPathComponent(String(format: "item-%05d.wav", index))
            try WavWriter.writeWAV(samples: samples, to: wavURL)
            do {
                texts[index] = try await withTaskCancellationHandler {
                    try await Task.detached { try helper.transcribe(wavURL: wavURL, languageSlots: languageSlots) }.value
                } onCancel: {
                    helper.terminate()
                }
            } catch {
                if !helper.isRunning { self.helper = nil }
                throw error
            }
        }

        let processingTime = CFAbsoluteTimeGetCurrent() - started
        return samplesBatch.enumerated().map { index, samples in
            ONNXGigaAMTranscriptionResult(
                text: texts[index],
                duration: TimeInterval(samples.count) / TimeInterval(sampleRate),
                processingTime: processingTime
            )
        }
    }
}
