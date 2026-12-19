import AppKit
import GameConsoleCore

let argv0 = CommandLine.arguments.first ?? ""
let cliArgs = Array(CommandLine.arguments.dropFirst())

if CLI.isCLIInvocation(argv0: argv0, args: cliArgs) {
    exit(CLI.run(args: cliArgs))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
