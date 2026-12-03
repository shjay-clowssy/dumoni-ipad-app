import AVFoundation
import CoreMedia
import Foundation

/// Annex B H.264 액세스 유닛을 AVSampleBufferDisplayLayer가 바로
/// 디코딩해 표시할 수 있는 CMSampleBuffer로 바꿔 밀어 넣는다.
///
/// 수신 쪽 버퍼링을 만들지 않는 것이 목적이다.
/// - 샘플마다 DisplayImmediately를 붙여 도착 즉시 표시한다.
/// - 레이어가 받을 준비가 안 됐으면 프레임을 큐에 쌓지 않고 버리고
///   키프레임을 요청한다 (다음 IDR에서 최대 1초 안에 복구).
/// - SPS/PPS가 바뀌면 포맷 디스크립션을 다시 만든다.
final class VideoFeeder {
    var onNeedKeyframe: (() -> Void)?

    private var formatDescription: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var fedFrames = 0

    func reset() {
        formatDescription = nil
        sps = nil
        pps = nil
        fedFrames = 0
    }

    func feed(accessUnit au: Data, into layer: AVSampleBufferDisplayLayer) {
        if layer.status == .failed {
            layer.flush()
            onNeedKeyframe?()
            return
        }

        let nals = Self.splitAnnexB(au)
        var newSps: Data?
        var newPps: Data?
        for nal in nals {
            if nal.type == 7 { newSps = nal.payload }
            if nal.type == 8 { newPps = nal.payload }
        }
        if let newSps, let newPps, newSps != sps || newPps != pps {
            sps = newSps
            pps = newPps
            rebuildFormatDescription()
        }

        guard let formatDescription else {
            // 아직 SPS/PPS가 없다 = 키프레임부터 받아야 한다.
            onNeedKeyframe?()
            return
        }

        // AVCC 변환: SPS/PPS(포맷 디스크립션에 있음)를 뺀 NAL들을
        // 4바이트 길이 접두 형식으로 이어 붙인다.
        var avcc = Data()
        for nal in nals where nal.type != 7 && nal.type != 8 {
            var len = UInt32(nal.payload.count).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(nal.payload)
        }
        guard !avcc.isEmpty else { return }

        guard let sample = makeSampleBuffer(avcc: avcc, formatDescription: formatDescription) else {
            return
        }

        if layer.isReadyForMoreMediaData {
            layer.enqueue(sample)
            fedFrames += 1
        } else {
            // 쌓아 두면 지연만 는다. 버리고 다음 키프레임에서 복구한다.
            onNeedKeyframe?()
        }
    }

    private func rebuildFormatDescription() {
        guard let sps, let pps else { return }
        let spsBytes = [UInt8](sps)
        let ppsBytes = [UInt8](pps)
        var format: CMVideoFormatDescription?
        let status = spsBytes.withUnsafeBufferPointer { spsPtr in
            ppsBytes.withUnsafeBufferPointer { ppsPtr -> OSStatus in
                let pointers: [UnsafePointer<UInt8>] = [
                    spsPtr.baseAddress!,
                    ppsPtr.baseAddress!,
                ]
                let sizes = [spsPtr.count, ppsPtr.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format
                )
            }
        }
        if status == noErr {
            formatDescription = format
        }
    }

    private func makeSampleBuffer(
        avcc: Data,
        formatDescription: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avcc.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else { return nil }

        // 도착 즉시 표시 (레이어 내부 큐에서 기다리지 않게).
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: true
        ), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(
                CFArrayGetValueAtIndex(attachments, 0),
                to: CFMutableDictionary.self
            )
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }

    // MARK: - Annex B 분리

    struct NalUnit {
        let type: Int
        /// 시작 코드를 뺀 NAL 전체 (헤더 바이트 포함).
        let payload: Data
    }

    static func splitAnnexB(_ data: Data) -> [NalUnit] {
        let bytes = [UInt8](data)
        var starts: [(offset: Int, codeLength: Int)] = []
        var i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, 3))
                    i += 3
                    continue
                }
                if i + 4 <= bytes.count, bytes[i + 2] == 0, bytes[i + 3] == 1 {
                    starts.append((i, 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        var result: [NalUnit] = []
        for (index, start) in starts.enumerated() {
            let begin = start.offset + start.codeLength
            let end = index + 1 < starts.count ? starts[index + 1].offset : bytes.count
            guard begin < end else { continue }
            let payload = Data(bytes[begin ..< end])
            guard let first = payload.first else { continue }
            result.append(NalUnit(type: Int(first) & 0x1F, payload: payload))
        }
        return result
    }
}
