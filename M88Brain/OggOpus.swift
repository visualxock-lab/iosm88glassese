import Foundation
import AVFoundation

/// 안경 마이크 음성 패킷(Opus) 처리
/// 패킷: [종류=2 (2B)][? (2B)][? (2B)][뒤 길이 (2B)][프레임 수 (1B)] + 프레임마다 [길이 1B][Opus 데이터]
enum GlassesVoice {
    static func frames(_ v: Data) -> [Data]? {
        let b = [UInt8](v)
        guard b.count >= 9 else { return nil }
        let type = Int(b[0]) | (Int(b[1]) << 8)
        let len = Int(b[6]) | (Int(b[7]) << 8)
        guard type == 2, len == b.count - 8 else { return nil }
        var out: [Data] = []
        var i = 9
        for _ in 0..<Int(b[8]) {
            guard i < b.count else { return nil }
            let n = Int(b[i])
            i += 1
            guard n > 0, i + n <= b.count else { return nil }
            out.append(Data(b[i..<(i + n)]))
            i += n
        }
        return i == b.count ? out : nil
    }

    /// Opus 패킷 하나의 길이 (48kHz 샘플 수) — 첫 바이트(TOC)로 계산
    static func samples(_ packet: Data) -> Int {
        guard let toc = packet.first else { return 960 }
        let config = Int(toc >> 3)
        let tenthsMs: Int   // 0.1ms 단위
        switch config {
        case 0...11: tenthsMs = [100, 200, 400, 600][config % 4]
        case 12...15: tenthsMs = [100, 200][config % 2]
        default: tenthsMs = [25, 50, 100, 200][config % 4]
        }
        var count = 1
        switch toc & 0x03 {
        case 0: count = 1
        case 1, 2: count = 2
        default: count = packet.count > 1 ? Int(packet[packet.startIndex + 1] & 0x3F) : 1
        }
        return max(1, count) * tenthsMs * 48 / 10
    }
}

/// Opus 패킷들을 Ogg 파일(audio/ogg)로 감쌈 → Gemini에 바로 보낼 수 있음 (디코딩 불필요)
enum OggOpusWriter {
    static func make(packets: [Data]) -> Data {
        let serial = UInt32.random(in: 1...UInt32.max)
        var out = Data()
        var seq: UInt32 = 0

        // 1) OpusHead
        var head = Data("OpusHead".utf8)
        head.append(1)                     // 버전
        head.append(1)                     // 채널 1
        head.append(contentsOf: le16(0))   // pre-skip
        head.append(contentsOf: le32(16000)) // 원래 샘플레이트(참고용)
        head.append(contentsOf: le16(0))   // 출력 게인
        head.append(0)                     // 채널 매핑 0
        out.append(page(packets: [head], granule: 0, serial: serial, seq: seq, flags: 0x02))
        seq += 1

        // 2) OpusTags
        var tags = Data("OpusTags".utf8)
        let vendor = Data("M88Brain".utf8)
        tags.append(contentsOf: le32(UInt32(vendor.count)))
        tags.append(vendor)
        tags.append(contentsOf: le32(0))
        out.append(page(packets: [tags], granule: 0, serial: serial, seq: seq, flags: 0))
        seq += 1

        // 3) 음성: 한 페이지에 최대 50개
        var granule: UInt64 = 0
        var i = 0
        while i < packets.count {
            let chunk = Array(packets[i..<min(i + 50, packets.count)])
            for p in chunk { granule += UInt64(GlassesVoice.samples(p)) }
            i += chunk.count
            let last = i >= packets.count
            out.append(page(packets: chunk, granule: granule, serial: serial, seq: seq, flags: last ? 0x04 : 0))
            seq += 1
        }
        return out
    }

    private static func page(packets: [Data], granule: UInt64, serial: UInt32, seq: UInt32, flags: UInt8) -> Data {
        var lacing: [UInt8] = []
        var body = Data()
        for p in packets {
            var n = p.count
            while n >= 255 { lacing.append(255); n -= 255 }
            lacing.append(UInt8(n))
            body.append(p)
        }
        var h = Data("OggS".utf8)
        h.append(0)                 // 버전
        h.append(flags)
        h.append(contentsOf: le64(granule))
        h.append(contentsOf: le32(serial))
        h.append(contentsOf: le32(seq))
        h.append(contentsOf: [0, 0, 0, 0])   // CRC 자리
        h.append(UInt8(lacing.count))
        h.append(contentsOf: lacing)
        var pageData = h + body
        let crc = crc32(pageData)
        let c = le32(crc)
        pageData.replaceSubrange(22..<26, with: c)
        return pageData
    }

    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var r = UInt32(i) << 24
        for _ in 0..<8 { r = (r & 0x8000_0000) != 0 ? (r << 1) ^ 0x04C1_1DB7 : (r << 1) }
        return r
    }

    private static func crc32(_ d: Data) -> UInt32 {
        var crc: UInt32 = 0
        for b in d { crc = (crc << 8) ^ table[Int(((crc >> 24) & 0xFF) ^ UInt32(b))] }
        return crc
    }

    private static func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    private static func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) } }
    private static func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8((v >> (8 * UInt64($0))) & 0xFF) } }
}


/// 안경 음성(Opus)을 풀어서 소리 크기(dB)를 잼 — 말 끝 판단용
final class OpusLevelMeter {
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    private var framesPerPacket: UInt32 = 0
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
    private var errors = 0
    private(set) var failed = false
    private(set) var decoded = 0

    /// 패킷 하나의 소리 크기 (dBFS). 풀지 못하면 nil
    func level(_ packet: Data) -> Double? {
        guard !failed, !packet.isEmpty else { return nil }
        let spp = UInt32(GlassesVoice.samples(packet))
        if converter == nil || spp != framesPerPacket {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                mBytesPerPacket: 0, mFramesPerPacket: spp, mBytesPerFrame: 0,
                mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
            guard let f = AVAudioFormat(streamDescription: &asbd),
                  let c = AVAudioConverter(from: f, to: outFormat) else {
                failed = true
                return nil
            }
            inFormat = f
            converter = c
            framesPerPacket = spp
        }
        guard let conv = converter, let fmt = inFormat else { return nil }
        let cb = AVAudioCompressedBuffer(format: fmt, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { raw in
            if let base = raw.baseAddress { cb.data.copyMemory(from: base, byteCount: packet.count) }
        }
        cb.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        cb.packetCount = 1
        cb.byteLength = UInt32(packet.count)
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(spp) * 2) else { return nil }
        var fed = false
        var err: NSError?
        let status = conv.convert(to: out, error: &err) { _, st in
            if fed {
                st.pointee = .noDataNow
                return nil
            }
            fed = true
            st.pointee = .haveData
            return cb
        }
        if status == .error || err != nil {
            errors += 1
            if errors >= 8 { failed = true }
            return nil
        }
        let n = Int(out.frameLength)
        guard n > 0, let ch = out.floatChannelData?[0] else { return nil }
        var sum: Float = 0
        for i in 0..<n { sum += ch[i] * ch[i] }
        decoded += 1
        let rms = sqrt(sum / Float(n))
        return 20 * log10(Double(max(rms, 1e-6)))
    }
}
