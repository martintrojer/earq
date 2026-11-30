import EarqCore
import Foundation

let result = runCLI(Array(CommandLine.arguments.dropFirst()))
FileHandle.standardOutput.write(Data(result.stdout.utf8))
exit(result.exit)
