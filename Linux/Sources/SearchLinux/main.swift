import CGtk
import CShell
import Foundation

// CEF starts its helper processes (renderer, GPU, network) from this same
// executable; in one of those, this is all that runs.
let helperExit = shell_cef_execute(CommandLine.argc, CommandLine.unsafeArgv)
if helperExit >= 0 { exit(helperExit) }

// Everything sits next to the executable (run.sh lays it out): CEF's
// libraries and resources, and the interface in UI/.
let here = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
let data = URL(fileURLWithPath: ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
    ?? NSHomeDirectory() + "/.local/share").appendingPathComponent("search-linux")
try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)

gtk_init()

// Frames copied through memory, which always works. SEARCH_GPU=1 asks CEF
// for GPU frames (dmabuf) instead: not working yet with CEF 158 on GNOME
// Wayland, whose GPU process can't allocate the shared buffers.
let gpu = ProcessInfo.processInfo.environment["SEARCH_GPU"] == "1"
guard shell_cef_initialize(CommandLine.argc, CommandLine.unsafeArgv, here.path,
                           here.appendingPathComponent("locales").path,
                           data.appendingPathComponent("cef").path, gpu ? 1 : 0) == 1 else {
    FileHandle.standardError.write(Data("search: CEF didn't start\n".utf8))
    exit(1)
}

let loop = g_main_loop_new(nil, 0)!
let app = LinuxApp(loop: loop, ui: here.appendingPathComponent("UI/index.html"))
g_main_loop_run(loop)
shell_cef_shutdown()
_ = app
