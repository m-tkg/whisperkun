import AVFoundation
import Foundation
import HaasKit
import MLX

// 開発用: Haas モデルで音声ファイルを文字起こしし、処理時間を表示する。
// 使い方: swift run -c release haas-cli <model.safetensors> <audio> [float16|bfloat16|float32]
let args = CommandLine.arguments
guard args.count >= 3 else {
    print("usage: haas-cli <model.safetensors> <audio...> [--precision float16|bfloat16|float32] [--bits 4|8] [--intended] [--runs N]")
    exit(2)
}
var precision: DType = .float16
if let i = args.firstIndex(of: "--precision"), i + 1 < args.count {
    precision = ["float32": .float32, "bfloat16": .bfloat16][args[i + 1]] ?? .float16
}
var bits: Int?
if let i = args.firstIndex(of: "--bits"), i + 1 < args.count { bits = Int(args[i + 1]) }
var runs = 3
if let i = args.firstIndex(of: "--runs"), i + 1 < args.count { runs = Int(args[i + 1]) ?? 3 }
let optionValues = Set(["--precision", "--bits", "--runs"].compactMap { name in
    args.firstIndex(of: name).map { $0 + 1 }
})
let files = args.indices.dropFirst(2)
    .filter { !args[$0].hasPrefix("--") && !optionValues.contains($0) }
    .map { args[$0] }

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
let model = try HaasModel(url: URL(fileURLWithPath: args[1]), precision: precision, linearBits: bits)
model.intended = args.contains("--intended")
print(String(format: "load %.2fs (%@, bits=%@, intended=%@) active=%dMB", Date().timeIntervalSince(start), "\(precision)",
             bits.map(String.init) ?? "-", "\(model.intended && model.supportsIntended)", MLX.Memory.activeMemory / 1_048_576))
for path in files {
    let samples = try load(path)
    for run in 0..<runs {
        let t = Date()
        let text = model.transcribe(samples)
        print(String(format: "[%d] %.3fs for %.1fs audio: ", run, Date().timeIntervalSince(t), Double(samples.count) / 16_000) + text)
    }
}
