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

// How Chromium draws. 2 (the default): the GPU rasterizes and composites,
// and each frame is read back into memory for GTK, which works everywhere
// the GPU does. 1: frames are shared as dmabufs, which skips the readback
// but fails on some GNOME Wayland setups ("Unable to allocate frame").
// 0: no GPU at all, everything in software (slow; the fallback).
// SEARCH_GPU overrides the setting saved in Settings › Performance.
let gpu: Int32 = {
    if let v = ProcessInfo.processInfo.environment["SEARCH_GPU"], let n = Int32(v), (0...2).contains(n) { return n }
    return SearchSettings.shared.gpuMode
}()

// Chrome extensions: chrome-extension:// is served from their folders, and
// every request passes their declarativeNetRequest rules. Both are asked on
// CEF's IO thread.
let ui = here.appendingPathComponent("UI")
let extensions = LinuxExtensions(data: data, ui: ui)
let extensionsContext = Unmanaged.passUnretained(extensions).toOpaque()
shell_ext_set_server({ ctx, url, out in
    let extensions = Unmanaged<LinuxExtensions>.fromOpaque(ctx!).takeUnretainedValue()
    guard let url, let out, let (data, mime) = extensions.serve(String(cString: url)) else { return }
    let bytes = malloc(max(data.count, 1))!
    data.withUnsafeBytes { if let base = $0.baseAddress { memcpy(bytes, base, data.count) } }
    out.pointee.data = bytes
    out.pointee.length = data.count
    out.pointee.status = 200
    withUnsafeMutableBytes(of: &out.pointee.mime) { buffer in
        let utf8 = Array(mime.utf8.prefix(buffer.count - 1)) + [0]
        buffer.copyBytes(from: utf8)
    }
}, extensionsContext)
shell_ext_set_request_filter({ ctx, browser, url, initiator, type, _, redirect, size in
    let extensions = Unmanaged<LinuxExtensions>.fromOpaque(ctx!).takeUnretainedValue()
    let outcome = extensions.dnr.decide(browser: Int(browser), url: String(cString: url!),
                                        initiator: initiator.map { String(cString: $0) },
                                        type: LinuxDNR.typeName(type))
    switch outcome {
    case .proceed: return 0
    case .block:
        LinuxExtensions.log("blocked \(LinuxDNR.typeName(type)) \(String(cString: url!).prefix(120))")
        return 1
    case .redirect(let to):
        let utf8 = Array(to.utf8.prefix(size - 1)) + [0]
        utf8.withUnsafeBufferPointer { UnsafeMutableRawPointer(redirect!).copyMemory(from: $0.baseAddress!, byteCount: utf8.count) }
        return 2
    }
}, extensionsContext)

guard shell_cef_initialize(CommandLine.argc, CommandLine.unsafeArgv, here.path,
                           here.appendingPathComponent("locales").path,
                           data.appendingPathComponent("cef").path, gpu) == 1 else {
    FileHandle.standardError.write(Data("search: CEF didn't start\n".utf8))
    exit(1)
}

shell_ext_start()

let loop = g_main_loop_new(nil, 0)!
let app = LinuxApp(loop: loop, ui: ui.appendingPathComponent("index.html"), extensions: extensions)
g_main_loop_run(loop)
shell_cef_shutdown()
_ = app
