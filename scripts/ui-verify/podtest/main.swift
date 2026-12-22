import Cocoa

// usage: PodHost <stateDir> <rundir>
//   stateDir  holds the fixture states and manifest.json (fixtures.py)
//   rundir    is written per push (state.json) and read by the fixture server
let args = CommandLine.arguments
guard args.count >= 3 else {
    FileHandle.standardError.write("usage: PodHost <stateDir> <rundir>\n".data(using: .utf8)!)
    exit(8)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)          // no menubar, like the shipped app
let host = PodHost(stateDir: args[1], runDir: args[2])
host.start()
app.run()
