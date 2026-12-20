import AVFoundation
import AppKit

@main struct MovieFixture {
    static func main() async throws {
        let path=URL(fileURLWithPath:".build/motion-\(UUID().uuidString).mp4")
        let writer=try AVAssetWriter(outputURL:path,fileType:.mp4)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,
                AVVideoWidthKey:900,AVVideoHeightKey:560,AVVideoCompressionPropertiesKey:[AVVideoAverageBitRateKey:900000]])
        let attr:[String:Any]=[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
                              kCVPixelBufferWidthKey as String:900,kCVPixelBufferHeightKey as String:560]
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:attr)
        writer.add(input)
        guard writer.startWriting() else {throw DiveError("Writer failed")}
        writer.startSession(atSourceTime:.zero)
        let fixtures=[Practice(),Practice(focused:true,draft:"明天下午三点见"),Practice(sent:"明天下午三点见")]
        for (i,state) in fixtures.enumerated() {
            let cg=try state.render().picture.image
            var pix:CVPixelBuffer?
            guard CVPixelBufferCreate(nil,900,560,kCVPixelFormatType_32BGRA,attr as CFDictionary,&pix)==0,let pix else {throw DiveError("buffer")}
            CVPixelBufferLockBaseAddress(pix,[])
            let c=CGContext(data:CVPixelBufferGetBaseAddress(pix),width:900,height:560,bitsPerComponent:8,bytesPerRow:CVPixelBufferGetBytesPerRow(pix),
                            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)!
            c.draw(cg,in:CGRect(origin:.zero,size:Practice.size))
            CVPixelBufferUnlockBaseAddress(pix,[])
            for j in 0..<5 {
                var tries=0
                while !input.isReadyForMoreMediaData && tries < 300 {
                    try await Task.sleep(for:.milliseconds(10));tries+=1
                }
                guard adaptor.append(pix,withPresentationTime:CMTime(value:CMTimeValue(i*5+j),timescale:5)) else {throw DiveError("Append failed")}
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let err=writer.error {throw err}
        try Data(contentsOf:path).write(to:URL(fileURLWithPath:".build/practice.mp4"))
        print(path.lastPathComponent)
    }
}
