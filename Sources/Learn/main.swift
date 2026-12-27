import Foundation
import LearnCore

// `ClaudeLearn video …` is the learn-video command, run from the terminal inside the app.
if CommandLine.arguments.dropFirst().first == "video" {
    exit(VideoCommand.run(Array(CommandLine.arguments.dropFirst(2))))
}
LearnApp.main()
