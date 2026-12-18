import Foundation
import Darwin

struct EngineRequest: Encodable {
    let protocolVersion = 1
    let requestId: String
    let command: String
    let input: [String: String]
    let options: [String: String] = [:]
}
struct EngineFailure: Codable { let code: String; let message: String }
struct EngineResult: Decodable {
    let textEditTarget: ExistingTextTarget?
    let textEditingCapabilities: TextEditingEngineCapabilities?
    let security:PDFSecurityInfo?
    let compression: CompressionAnalysis?
    let ocr: OCRStatistics?
    let available: Bool?
    let version: String?
    let formats: [String]?
    let networkDenied: Bool?
    let fontNames: [String]?
    let format: String?
    let features: [String]?
    let engine: String?
    let python: String?
    let commands: [String]?
    let inspectionProvider: String?
    let mutations: Bool?
    let bytes: Int?
    let pageCount: Int?
    let objectCount: Int?
    let encrypted: Bool?
    let activeContent: Bool?
    let embeddedFiles: Bool?
}
struct EngineResponse: Decodable {
    let protocolVersion: Int
    let requestId: String
    let status: String
    let warnings: [EngineFailure]
    let error: EngineFailure?
    let progress: Double?
    let result: EngineResult?
}
enum EngineError: Error, LocalizedError {
    case unavailable, failed(String), cancelled
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Python engine unavailable. Configure development runtimes or install a packaged engine."
        case .failed(let code): return "Engine: \(code)"
        case .cancelled: return "Operation cancelled."
        }
    }
}

// One process per job gives a clean restart after failure and bounded concurrency.
final class EngineJob: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var timedOut = false
    private func expire() {
        lock.lock(); timedOut = true; lock.unlock()
        cancel()
    }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning {
            // Worker creates its own session before starting any descendant.
            if kill(-process.processIdentifier, SIGKILL) != 0 { process.terminate() }
        }
    }
    func run(command: String, root: URL, resources: URL = Bundle.main.resourceURL ?? URL(fileURLWithPath: "."), timeout: Double = 30, officeProvider: URL? = nil, sensitiveInput:[String:String]? = nil, progress: @escaping @Sendable (Double) -> Void) throws -> Data {
        let configURL = resources.appendingPathComponent("DevelopmentRuntime.json")
        guard let configData = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode([String: String].self, from: configData),
              let pythonPath = config["python"] else { throw EngineError.unavailable }
        let nodePath = config["node"] ?? ""
        let contents = resources.deletingLastPathComponent()
        let python = pythonPath.hasPrefix("/") ? pythonPath : contents.appendingPathComponent(pythonPath).path
        let node = nodePath.hasPrefix("/") ? nodePath : contents.appendingPathComponent(nodePath).path
        let office = command == "office_capabilities" || command == "office_inspect" || command == "office_convert" || command == "office_docx_resave" || command == "office_xlsx_resave" || command == "office_pptx_create" || command == "office_rtf_create"
        let pdfCompatibility=["pdf_text_index","pdf_preserve_export","pdf_preserve_pages","pdf_edit_existing_text","pdf_preserve_annotations","pdf_text_capabilities"].contains(command)
        let security=["pdf_unlock","pdf_encrypt"].contains(command)
        let xlsx = ["pdf_xlsx_extract", "pdf_xlsx_write", "pdf_xlsx_verify", "pdf_pptx_prepare"].contains(command)
        let docxLayout = command == "pdf_docx_layout"
        let docxArtifex = command == "pdf_docx_artifex"
        let docx = command == "pdf_docx_write" || docxLayout || docxArtifex
        let ocr = ["pdf_ocr_page", "pdf_ocr_assemble"].contains(command)
        let compression = ["pdf_compression_analyze", "pdf_compress"].contains(command)
        let redaction = command == "pdf_redact"
        guard FileManager.default.isExecutableFile(atPath: python), redaction || office || pdfCompatibility || security || compression || docx || xlsx || ocr || FileManager.default.isExecutableFile(atPath: node) else { throw EngineError.unavailable }
        let request = EngineRequest(requestId: UUID().uuidString, command: command, input: sensitiveInput ?? (command == "inspect_document" ? ["filePath": root.appendingPathComponent("input.pdf").path] : [:]))
        let child = Process(), stdin = Pipe(), stdout = Pipe()
        child.executableURL = URL(fileURLWithPath: python)
        if redaction {
            guard let configured = config["artifexPython"] ?? config["pdf2docxTrialPython"] else { throw EngineError.unavailable }
            let interpreter = configured.hasPrefix("/") ? configured : contents.appendingPathComponent(configured).path
            guard FileManager.default.isExecutableFile(atPath: interpreter) else { throw EngineError.unavailable }
            child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            child.arguments = ["-p", "(version 1)(allow default)(deny network*)", interpreter, "-I", "-B",
                               resources.appendingPathComponent("engine/redaction_worker.py").path, root.path]
        } else if ocr {
            guard let helper = config["tesseract"], let data = config["tessdata"] else { throw EngineError.failed("OCR_ENGINE_UNAVAILABLE") }
            let executable = helper.hasPrefix("/") ? helper : contents.appendingPathComponent(helper).path
            let models = data.hasPrefix("/") ? data : contents.appendingPathComponent(data).path
            guard FileManager.default.isExecutableFile(atPath: executable) else { throw EngineError.failed("OCR_ENGINE_UNAVAILABLE") }
            child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            child.arguments = ["-p", "(version 1)(allow default)(deny network*)", python, "-I", "-B", "-S",
                               resources.appendingPathComponent("engine/ocr_worker.py").path, root.path, executable, models]
        } else if xlsx {
            guard let configured = config["artifexPython"] ?? config["pdf2docxTrialPython"] else {
                throw EngineError.unavailable
            }
            let interpreter = configured.hasPrefix("/") ? configured : contents.appendingPathComponent(configured).path
            guard FileManager.default.isExecutableFile(atPath: interpreter) else { throw EngineError.unavailable }
            func resolved(_ key: String) -> String {
                guard let path = config[key] else { return "" }
                return path.hasPrefix("/") ? path : contents.appendingPathComponent(path).path
            }
            child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            child.arguments = ["-p", "(version 1)(allow default)(deny network*)", python, "-I", "-B", "-S",
                               resources.appendingPathComponent("engine/xlsx_worker.py").path,
                               root.path, interpreter, resolved("tesseract"), resolved("tessdata")]
        } else if security || compression {
            guard let qpdfPath=config["qpdf"] else{throw EngineError.failed("SECURITY_ENGINE_UNAVAILABLE")}
            let qpdf=qpdfPath.hasPrefix("/") ? qpdfPath:contents.appendingPathComponent(qpdfPath).path
            guard FileManager.default.isExecutableFile(atPath:qpdf) else{throw EngineError.failed("SECURITY_ENGINE_UNAVAILABLE")}
            child.executableURL=URL(fileURLWithPath:"/usr/bin/sandbox-exec")
            child.arguments=["-p","(version 1)(allow default)(deny network*)",python,"-I","-B","-S",resources.appendingPathComponent(compression ? "engine/compression_worker.py" : "engine/security_worker.py").path,root.path,qpdf]
        } else if pdfCompatibility || docx {
            child.executableURL=URL(fileURLWithPath:"/usr/bin/sandbox-exec")
            child.arguments=["-p","(version 1)(allow default)(deny network*)",python,"-I","-B","-S",resources.appendingPathComponent(docx ? "engine/docx_worker.py" : "engine/pdf_worker.py").path,root.path]
            if docxLayout {
                guard config["pdfengineDOCX"] == "bundled", FileManager.default.isExecutableFile(atPath: node) else {
                    throw EngineError.failed("DOCX_LAYOUT_UNAVAILABLE")
                }
                child.arguments?.append(contentsOf: [node, resources.appendingPathComponent("engine/pdfengine-docx.mjs").path,
                                                      resources.appendingPathComponent("engine/pdfengine-pdfium.wasm").path])
            } else if docxArtifex {
                guard let configured = config["artifexPython"] ?? config["pdf2docxTrialPython"] else {
                    throw EngineError.unavailable
                }
                let interpreter = configured.hasPrefix("/") ? configured : contents.appendingPathComponent(configured).path
                guard FileManager.default.isExecutableFile(atPath: interpreter) else { throw EngineError.unavailable }
                child.arguments?.append(interpreter)

            }
        } else if office {
            guard let officeProvider else { throw EngineError.failed("OFFICE_ENGINE_UNAVAILABLE") }
            child.arguments = ["-I", "-B", "-S", resources.appendingPathComponent("engine/office_worker.py").path, root.path, officeProvider.path]
        } else {
            child.arguments = ["-I", "-B", "-S", resources.appendingPathComponent("engine/worker.py").path, root.path, node]
        }
        child.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "PYTHONDONTWRITEBYTECODE": "1"]
        child.standardInput = stdin; child.standardOutput = stdout; child.standardError = FileHandle.nullDevice
        lock.lock()
        if cancelled { lock.unlock(); throw EngineError.cancelled }
        do { try child.run(); process = child; lock.unlock() } catch { lock.unlock(); throw error }
        let watchdog = DispatchWorkItem { [weak self] in self?.expire() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer {
            watchdog.cancel()
            if child.isRunning { cancel() }
            stdout.fileHandleForReading.closeFile()
            lock.lock(); process = nil; lock.unlock()
        }
        var frame = try JSONEncoder().encode(request); frame.append(10)
        try stdin.fileHandleForWriting.write(contentsOf: frame)
        try stdin.fileHandleForWriting.close()
        var pending = Data(), final: Data?
        while let chunk = try stdout.fileHandleForReading.read(upToCount: 4096), !chunk.isEmpty {
            pending.append(chunk)
            if pending.count > 65536 { cancel(); throw EngineError.failed("FRAME_LIMIT") }
            while let newline = pending.firstIndex(of: 10) {
                let line = Data(pending[..<newline]); pending.removeSubrange(...newline)
                let event = try JSONDecoder().decode(EngineResponse.self, from: line)
                guard event.protocolVersion == 1, event.requestId == request.requestId else { cancel(); throw EngineError.failed("PROTOCOL_MISMATCH") }
                if event.status == "progress" { progress(event.progress ?? 0) }
                else { final = line }
            }
        }
        child.waitUntilExit()
        lock.lock(); let wasCancelled = cancelled; let wasTimedOut = timedOut; lock.unlock()
        if wasTimedOut { throw EngineError.failed("JOB_TIMEOUT") }
        if wasCancelled { throw EngineError.cancelled }
        guard let final else { throw EngineError.failed("WORKER_EXITED") }
        let response = try JSONDecoder().decode(EngineResponse.self, from: final)
        if let error = response.error { throw EngineError.failed(error.code) }
        guard response.status == "success", child.terminationStatus == 0 else { throw EngineError.failed("INVALID_RESPONSE") }
        return final
    }
}

enum PythonEngineClient {
    static func execute(command: String, root: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        let job = EngineJob()
        return try await withTaskCancellationHandler(operation: {
            try await Task.detached { try job.run(command: command, root: root, progress: progress) }.value
        }, onCancel: { job.cancel() })
    }
}
