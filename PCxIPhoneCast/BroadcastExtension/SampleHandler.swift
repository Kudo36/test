import Foundation
import ReplayKit
import VideoToolbox
import Network
import CoreImage
import CoreMedia
import AudioToolbox

final class SampleHandler: RPBroadcastSampleHandler {
    private var session: VTCompressionSession?
    private var listener: NWListener?
    private var clients: [NWConnection] = []
    private let queue = DispatchQueue(label: "pcxiphone.broadcast")
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var forceNextKeyframe = false
    private var lastOrientation: UInt32 = 1
    private var inFlightVideo = 0
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var pool: CVPixelBufferPool?
    // Zero keeps the ReplayKit source at its native pixel dimensions.
    private let maxDimension: Int = 0

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        do {
            let tcpOpts = NWProtocolTCP.Options()
            tcpOpts.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOpts)
            let l = try NWListener(using: params, on: 23456)
            l.newConnectionHandler = { [weak self] conn in
                self?.acceptClient(conn)
            }
            l.start(queue: queue)
            listener = l
        } catch {
            // Port bind failure
        }
    }

    override func broadcastFinished() {
        if let s = session {
            VTCompressionSessionInvalidate(s)
            session = nil
        }
        for c in clients { c.cancel() }
        clients.removeAll()
        listener?.cancel()
        listener = nil
    }

    private func acceptClient(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                self?.queue.async { self?.clients.removeAll { $0 === conn } }
            } else if case .failed = state {
                self?.queue.async { self?.clients.removeAll { $0 === conn } }
            }
        }
        conn.start(queue: queue)
        clients.append(conn)
        forceNextKeyframe = true
        let orientByte = Data([UInt8(lastOrientation & 0xFF)])
        sendFramed(type: 0x03, data: orientByte, isKeyframe: true)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        if sampleBufferType == .audioApp {
            handleAudio(sampleBuffer)
            return
        }
        guard sampleBufferType == .video,
              var pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        var curOrient: UInt32 = 1
        if let rawOrient = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let cgOrient = CGImagePropertyOrientation(rawValue: rawOrient.uint32Value) {
            curOrient = cgOrient.rawValue
        }
        if curOrient != lastOrientation {
            lastOrientation = curOrient
            sendFramed(type: 0x03, data: Data([UInt8(curOrient & 0xFF)]), isKeyframe: true)
        }
        let rawW = CVPixelBufferGetWidth(pixelBuffer)
        let rawH = CVPixelBufferGetHeight(pixelBuffer)
        if curOrient != 1 || (maxDimension > 0 && max(rawW, rawH) > maxDimension) {
            pixelBuffer = transformPixelBuffer(pixelBuffer, orientation: CGImagePropertyOrientation(rawValue: curOrient) ?? .up) ?? pixelBuffer
        }
        let w = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let h = Int32(CVPixelBufferGetHeight(pixelBuffer))
        if session == nil || w != width || h != height {
            setupEncoder(width: w, height: h)
        }
        guard let s = session else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        var frameProps: CFDictionary?
        if forceNextKeyframe {
            forceNextKeyframe = false
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }
        VTCompressionSessionEncodeFrame(s, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                        duration: .invalid, frameProperties: frameProps, sourceFrameRefcon: nil, infoFlagsOut: nil)
    }

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        guard !clients.isEmpty,
              let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else {
            return
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return }

        var blockBuffer: CMBlockBuffer?
        var ablSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &ablSize, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: &blockBuffer
        )
        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: max(ablSize, MemoryLayout<AudioBufferList>.size),
                                                      alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let abl = ablRaw.assumingMemoryBound(to: AudioBufferList.self)
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: abl,
            bufferListSize: ablSize, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let bufs = UnsafeMutableAudioBufferListPointer(abl)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let sampleRate = UInt32(asbd.mSampleRate)

        var pcmOut = Data()
        if isFloat && asbd.mBitsPerChannel == 32 {
            if isNonInterleaved && bufs.count >= channels {
                let frameCount = Int(bufs[0].mDataByteSize) / 4
                pcmOut.reserveCapacity(frameCount * channels * 2)
                for i in 0..<frameCount {
                    for ch in 0..<channels {
                        guard let ptr = bufs[ch].mData else { continue }
                        var val = ptr.assumingMemoryBound(to: Float.self)[i]
                        val = max(-1.0, min(1.0, val))
                        var s16 = Int16(val * 32767.0).littleEndian
                        pcmOut.append(UnsafeBufferPointer(start: &s16, count: 1))
                    }
                }
            } else if let ptr = bufs[0].mData {
                let count = Int(bufs[0].mDataByteSize) / 4
                pcmOut.reserveCapacity(count * 2)
                let fptr = ptr.assumingMemoryBound(to: Float.self)
                for i in 0..<count {
                    let val = max(-1.0, min(1.0, fptr[i]))
                    var s16 = Int16(val * 32767.0).littleEndian
                    pcmOut.append(UnsafeBufferPointer(start: &s16, count: 1))
                }
            }
        } else if !isFloat && asbd.mBitsPerChannel == 16 && !isNonInterleaved, let ptr = bufs[0].mData {
            let count = Int(bufs[0].mDataByteSize) / 2
            if isBigEndian {
                pcmOut.reserveCapacity(count * 2)
                let sptr = ptr.assumingMemoryBound(to: Int16.self)
                for i in 0..<count {
                    var s16 = Int16(bigEndian: sptr[i]).littleEndian
                    pcmOut.append(UnsafeBufferPointer(start: &s16, count: 1))
                }
            } else {
                pcmOut.append(ptr.assumingMemoryBound(to: UInt8.self), count: Int(bufs[0].mDataByteSize))
            }
        }

        guard !pcmOut.isEmpty else { return }
        var payload = Data()
        var srBE = sampleRate.bigEndian
        var chBE = UInt16(channels).bigEndian
        payload.append(UnsafeBufferPointer(start: &srBE, count: 1))
        payload.append(UnsafeBufferPointer(start: &chBE, count: 1))
        payload.append(pcmOut)
        sendFramed(type: 0x02, data: payload, isKeyframe: false)
    }

    private func transformPixelBuffer(_ src: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> CVPixelBuffer? {
        var ci = CIImage(cvPixelBuffer: src)
        // RPVideoSampleOrientationKey .left (8) and .right (6) are inverse of CIImage.oriented
        let mappedOrient: CGImagePropertyOrientation
        switch orientation {
        case .left: mappedOrient = .right
        case .right: mappedOrient = .left
        default: mappedOrient = orientation
        }
        if mappedOrient != .up {
            ci = ci.oriented(mappedOrient)
        }
        let extent = ci.extent
        let maxSide = max(extent.width, extent.height)
        let scale = (maxDimension > 0 && maxSide > CGFloat(maxDimension)) ? CGFloat(maxDimension) / maxSide : 1.0
        if scale < 1.0 {
            ci = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        let scaledExtent = ci.extent
        // H.264 requires even dimensions
        let w = max(2, (Int(scaledExtent.width) / 2) * 2)
        let h = max(2, (Int(scaledExtent.height) / 2) * 2)
        if pool == nil || width != Int32(w) || height != Int32(h) {
            var newPool: CVPixelBufferPool?
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &newPool)
            pool = newPool
        }
        guard let p = pool else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, p, &dst) == kCVReturnSuccess, let outBuf = dst else {
            return nil
        }
        let shifted = ci.transformed(by: CGAffineTransform(translationX: -scaledExtent.origin.x, y: -scaledExtent.origin.y))
        ciContext.render(shifted, to: outBuf)
        return outBuf
    }

    private func setupEncoder(width w: Int32, height h: Int32) {
        if let s = session {
            VTCompressionSessionInvalidate(s)
        }
        width = w
        height = h
        var s: VTCompressionSession?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: w,
            height: h,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: encodeCallback,
            refcon: refcon,
            compressionSessionOut: &s
        )
        guard status == noErr, let sess = s else { return }
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: 60))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1.0))
        let targetBitRate = min(12_000_000, max(4_000_000, Int(w) * Int(h) * 60 * 45 / 1000))
        VTSessionSetProperty(sess, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: targetBitRate))
        VTCompressionSessionPrepareToEncodeFrames(sess)
        session = sess
        forceNextKeyframe = true
    }

    fileprivate func sendFramed(type: UInt8, data: Data, isKeyframe: Bool) {
        queue.async { [weak self] in
            guard let self = self, !self.clients.isEmpty else { return }
            if type == 0x01 && !isKeyframe && self.inFlightVideo > 1 {
                return
            }
            var packet = Data([type])
            var len = UInt32(data.count).bigEndian
            packet.append(UnsafeBufferPointer(start: &len, count: 1))
            packet.append(data)
            for c in self.clients {
                if type == 0x01 {
                    self.inFlightVideo += 1
                    c.send(content: packet, completion: .contentProcessed { [weak self] _ in
                        self?.queue.async {
                            self?.inFlightVideo = max(0, (self?.inFlightVideo ?? 1) - 1)
                        }
                    })
                } else {
                    c.send(content: packet, completion: .contentProcessed { _ in })
                }
            }
        }
    }
}

private func encodeCallback(
    outputCallbackRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard status == noErr, let refcon = outputCallbackRefCon, let sb = sampleBuffer else { return }
    let handler = Unmanaged<SampleHandler>.fromOpaque(refcon).takeUnretainedValue()

    var annexB = Data()
    let startCode = Data([0x00, 0x00, 0x00, 0x01])

    var isKeyframe = false
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
       let first = attachments.first,
       (first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false) == false,
       let fmt = CMSampleBufferGetFormatDescription(sb) {
        isKeyframe = true
        var spsPtr: UnsafePointer<UInt8>?
        var spsSize: Int = 0
        var ppsPtr: UnsafePointer<UInt8>?
        var ppsSize: Int = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        if let s = spsPtr { annexB.append(startCode); annexB.append(s, count: spsSize) }
        if let p = ppsPtr { annexB.append(startCode); annexB.append(p, count: ppsSize) }
    }

    guard let dataBuf = CMSampleBufferGetDataBuffer(sb) else { return }
    var totalLen: Int = 0
    var ptr: UnsafeMutablePointer<Int8>?
    CMBlockBufferGetDataPointer(dataBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &ptr)
    guard let raw = ptr else { return }

    var offset = 0
    while offset + 4 <= totalLen {
        var naluLen: UInt32 = 0
        memcpy(&naluLen, raw.advanced(by: offset), 4)
        naluLen = CFSwapInt32BigToHost(naluLen)
        offset += 4
        if offset + Int(naluLen) > totalLen { break }
        annexB.append(startCode)
        annexB.append(UnsafeRawPointer(raw.advanced(by: offset)).assumingMemoryBound(to: UInt8.self), count: Int(naluLen))
        offset += Int(naluLen)
    }

    if !annexB.isEmpty {
        handler.sendFramed(type: 0x01, data: annexB, isKeyframe: isKeyframe)
    }
}
