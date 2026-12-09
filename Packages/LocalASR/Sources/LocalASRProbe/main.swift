import Foundation
import LocalASR

// localasr-probe <models-dir> <v2|v3> download
// localasr-probe <models-dir> <v2|v3> transcribe <audio-file>...
//
// Prints one JSON object per line, so scripts can check the output.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func emit(_ object: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

let args = CommandLine.arguments
guard args.count >= 4 else {
    fail("usage: localasr-probe <models-dir> <v2|v3> download | transcribe <audio-file>...")
}
let modelsDirectory = URL(fileURLWithPath: args[1], isDirectory: true)
let model: ParakeetModel
switch args[2] {
case "v2": model = .tdtV2
case "v3": model = .tdtV3
default: fail("model must be v2 or v3")
}
let engine = ParakeetEngine(modelsDirectory: modelsDirectory)

switch args[3] {
case "download":
    let start = Date()
    try await engine.download(model) { progress in
        FileHandle.standardError.write(Data("\(progress.phase) \(Int(progress.fractionCompleted * 100))%\n".utf8))
    }
    emit([
        "model": model.rawValue,
        "installed": engine.isInstalled(model),
        "bytes": engine.diskUsage(of: model),
        "seconds": Date().timeIntervalSince(start),
    ])
case "transcribe":
    guard args.count >= 5 else { fail("transcribe needs at least one audio file") }
    let loadTime = try await engine.load(model)
    emit(["model": model.rawValue, "loadSeconds": loadTime])
    for path in args[4...] {
        let samples = try ParakeetEngine.samples(fromAudioFile: URL(fileURLWithPath: path))
        let result = try await engine.transcribe(samples, with: model)
        emit([
            "file": path,
            "audioSeconds": Double(samples.count) / 16_000,
            "text": result.text,
            "confidence": Double(result.confidence),
            "processingSeconds": result.processingTime,
        ])
    }
default:
    fail("unknown command \(args[3])")
}
