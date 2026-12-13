// Writes a short H.264 test clip (used by the mock Instagram server for video posts).
// Usage: swift Tools/make_sample_video.swift <output.mp4>
import AVFoundation
import CoreVideo
import Foundation

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "sample.mp4")
try? FileManager.default.removeItem(at: output)
let width = 360, height = 640, fps: Int32 = 15, frames = 30

let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: width,
    AVVideoHeightKey: height,
])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: width,
    kCVPixelBufferHeightKey as String: height,
])
writer.add(input)
writer.startWriting()
writer.startSession(atSourceTime: .zero)

for frame in 0..<frames {
    while !input.isReadyForMoreMediaData { usleep(1000) }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
    guard let buffer else { fatalError("no pixel buffer") }
    CVPixelBufferLockBaseAddress(buffer, [])
    let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let t = Double(frame) / Double(frames)
    for y in 0..<height {
        for x in 0..<width {
            let p = base + y * stride + x * 4
            let inBall = hypot(Double(x) - Double(width) * (0.2 + 0.6 * t), Double(y) - Double(height) / 2) < 50
            p[0] = inBall ? 255 : UInt8(80 + 100 * Double(y) / Double(height))   // B
            p[1] = inBall ? 255 : UInt8(60 + 60 * t)                              // G
            p[2] = inBall ? 255 : UInt8(160 + 80 * Double(x) / Double(width))     // R
            p[3] = 255
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
}
input.markAsFinished()
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
if writer.status != .completed { fatalError("writing failed: \(String(describing: writer.error))") }
print(output.path)
