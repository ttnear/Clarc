import Foundation

enum CLIMaintenance {
    nonisolated static func run(_ arguments: [String], path: String, failure: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = arguments
                process.environment = ProcessInfo.processInfo.environment.merging(["PATH": path]) { _, new in new }
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = pipe
                process.standardError = pipe
                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    let output = String(decoding: data, as: UTF8.self)
                    guard process.terminationStatus == 0 else {
                        let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
                        throw NSError(domain: "Clarc.CLI", code: Int(process.terminationStatus),
                                      userInfo: [NSLocalizedDescriptionKey: detail.isEmpty
                                        ? failure : String(detail.suffix(2000))])
                    }
                    continuation.resume(returning: output)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
