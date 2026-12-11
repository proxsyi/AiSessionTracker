import CodexParityHarness
import Foundation

// Thin entry point: all behavior lives in `CodexParityPreviewCLI` so it is
// tested without a process. Fixture files only; nothing live is read.
let result = CodexParityPreviewCLI.run(
    arguments: Array(CommandLine.arguments.dropFirst()),
    readFile: { try Data(contentsOf: URL(fileURLWithPath: $0)) }
)
FileHandle.standardOutput.write(Data(result.stdout.utf8))
FileHandle.standardError.write(Data(result.stderr.utf8))
exit(result.exitCode)
