import AVFoundation
import Foundation
import HaasKit
import MLX

// 開発用: Haas モデルで音声ファイルを文字起こしし、処理時間を表示する。
// 使い方: swift run -c release haas-cli <model.safetensors> <audio> [float16|bfloat16|float32]
let args = CommandLine.arguments
guard args.count >= 3 else {
    print("usage: haas-cli <model.safetensors> <audio...> [--precision float16|bfloat16|float32]")
    exit(2)
}
var precision: DType = .float16
if let i = args.firstIndex(of: "--precision"), i + 1 < args.count {
    precision = ["float32": .float32, "bfloat16": .bfloat16][args[i + 1]] ?? .float16
}
let files = args.dropFirst(2).filter { !$0.hasPrefix("--") && !["float16", "bfloat16", "float32"].contains($0) }

func load(_ path: String) throws -> [Float] {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: input)
    let converter = AVAudioConverter(from: file.processingFormat, to: format)!
    let capacity = AVAudioFrameCount(Double(input.frameLength) * 16_000 / file.processingFormat.sampleRate) + 1024
    let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)!
    var fed = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
        if fed { status.pointee = .endOfStream; return nil }
        fed = true
        status.pointee = .haveData
        return input
    }
    if let error { throw error }
    return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
}

let start = Date()
let model = try HaasModel(url: URL(fileURLWithPath: args[1]), precision: precision)
print(String(format: "load %.2fs (%@) active=%dMB", Date().timeIntervalSince(start), "\(precision)", MLX.Memory.activeMemory / 1_048_576))
for path in files {
    let samples = try load(path)
    for run in 0..<3 {
        let t = Date()
        let text = model.transcribe(samples)
        print(String(format: "[%d] %.3fs for %.1fs audio: ", run, Date().timeIntervalSince(t), Double(samples.count) / 16_000) + text)
    }
}
