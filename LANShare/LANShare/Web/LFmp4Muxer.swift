import Foundation
import CoreMedia
import VideoToolbox

/// 极简 ISO BMFF / fMP4 分片封装器 (对应 Android: stream/H264Mp4Muxer.java)
/// 输出可被浏览器 MediaSource(`video/mp4; codecs="avc1.42E01E"`) 直接消费的
/// init segment(ftyp+moov) 与 media segment(moof+mdat)，每个分片携带一帧 AVCC 数据。
final class LFmp4Muxer {
    private let timescale: UInt32 = 1_000_000
    private var sequence = 0
    private var sps: Data?
    private var pps: Data?
    private(set) var width: UInt16 = 1280
    private(set) var height: UInt16 = 720
    private var initSegment: Data?

    var mimeType: String {
        let profile = sps?.dropFirst().first ?? 0x42
        return String(format: "video/mp4; codecs=\"avc1.%02X%02X%02X\"",
                      profile, 0x00, 0x1E)
    }

    /// 从 VideoToolbox 的 formatDescription 中提取 SPS/PPS 并生成 init segment
    func configure(formatDescription: CMFormatDescription) -> Data? {
        var spsData: Data?
        var ppsData: Data?
        var spsCount = 0
        var ppsCount = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDescription,
            parameterSetIndex: 0, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: &spsCount,
            nalUnitHeaderLengthOut: nil)
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDescription,
            parameterSetIndex: 1, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: &ppsCount,
            nalUnitHeaderLengthOut: nil)
        guard spsCount >= 1, ppsCount >= 1 else { return nil }

        var spsPtr: UnsafePointer<UInt8>?
        var spsSize = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDescription,
                parameterSetIndex: 0, parameterSetPointerOut: &spsPtr,
                parameterSetSizeOut: &spsSize, parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil) == noErr, let spsPtr, spsSize > 0 else { return nil }
        spsData = Data(bytes: spsPtr, count: spsSize)

        var ppsPtr: UnsafePointer<UInt8>?
        var ppsSize = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDescription,
                parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr,
                parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil) == noErr, let ppsPtr, ppsSize > 0 else { return nil }
        ppsData = Data(bytes: ppsPtr, count: ppsSize)

        let dims = CMVideoFormatDescriptionGetDimensions(formatDescription)
        return configure(sps: spsData!, pps: ppsData!, width: UInt16(dims.width), height: UInt16(dims.height))
    }

    func configure(sps: Data, pps: Data, width: UInt16, height: UInt16) -> Data? {
        self.sps = sps
        self.pps = pps
        self.width = width
        self.height = height
        let initData = buildInit(sps: sps, pps: pps, width: width, height: height)
        initSegment = initData
        sequence = 0
        return initData
    }

    /// 将一帧 AVCC（4 字节大端长度前缀）封装成 moof+mdat
    func fragment(sampleData: Data, ptsUs: Int64, durationUs: Int32, isKeyFrame: Bool) -> Data? {
        guard initSegment != nil, !sampleData.isEmpty else { return nil }
        sequence += 1
        let flags: UInt32 = isKeyFrame ? 0x0200_0000 : 0x0101_0000

        var trunBody = Data()
        trunBody.append(be32(1))                    // sample_count
        trunBody.append(be32(0))                    // data_offset (patched below)
        trunBody.append(be32(UInt32(bitPattern: durationUs)))
        trunBody.append(be32(UInt32(sampleData.count)))
        trunBody.append(be32(flags))

        var tfdtBody = Data()
        tfdtBody.append(1)                          // version 1 (64-bit)
        tfdtBody.append(contentsOf: [0, 0, 0])      // flags
        tfdtBody.append(be64(UInt64(bitPattern: ptsUs)))

        var tfhdBody = Data()
        tfhdBody.append(contentsOf: [0, 0, 0, 0])   // flags = 0
        tfhdBody.append(be32(1))                    // track_ID

        var mfhdBody = Data()
        mfhdBody.append(be32(UInt32(sequence)))

        let trunBox = box("trun", trunBody)
        let tfdtBox = box("tfdt", tfdtBody)
        let tfhdBox = box("tfhd", tfhdBody)
        let mfhdBox = box("mfhd", mfhdBody)
        let trafBox = box("traf", tfhdBox + tfdtBox + trunBox)
        let moofBody = mfhdBox + trafBox
        let moofBox = box("moof", moofBody)
        // trun 的 data_offset 相对 moof 起始位置；moof + mdat 头部(8 字节)
        let dataOffset = UInt32(moofBox.count + 8)
        let trunBoxPatched = box("trun", patchDataOffset(trunBody, offset: dataOffset))
        let trafBoxPatched = box("traf", tfhdBox + tfdtBox + trunBoxPatched)
        let moofBoxPatched = box("moof", mfhdBox + trafBoxPatched)
        return moofBoxPatched + box("mdat", sampleData)
    }

    // MARK: - Box 构造

    private func patchDataOffset(_ trunBody: Data, offset: UInt32) -> Data {
        var out = trunBody
        out.replaceSubrange(4..<8, with: withUnsafeBytes(of: offset.bigEndian) { Data($0) })
        return out
    }

    private func box(_ type: String, _ payload: Data) -> Data {
        var out = be32(UInt32(payload.count + 8))
        out.append(contentsOf: type.utf8)
        out.append(payload)
        return out
    }

    private func fullBox(_ type: String, version: UInt8, flags: UInt32, _ payload: Data) -> Data {
        var body = Data([version, UInt8((flags >> 16) & 0xFF), UInt8((flags >> 8) & 0xFF), UInt8(flags & 0xFF)])
        body.append(payload)
        return box(type, body)
    }

    private func be32(_ value: UInt32) -> Data {
        var v = value.bigEndian
        return withUnsafeBytes(of: &v) { Data($0) }
    }

    private func be64(_ value: UInt64) -> Data {
        var v = value.bigEndian
        return withUnsafeBytes(of: &v) { Data($0) }
    }

    private func be16(_ value: UInt16) -> Data {
        var v = value.bigEndian
        return withUnsafeBytes(of: &v) { Data($0) }
    }

    private func buildInit(sps: Data, pps: Data, width: UInt16, height: UInt16) -> Data {
        var ftyp = be32(0x69736F35) // 'iso5'
        ftyp.append(be32(512))      // minor_version
        ftyp.append(be32(0x69736F35)) // 'iso5'
        ftyp.append(be32(0x69736F36)) // 'iso6'
        ftyp.append(be32(0x6D703431)) // 'mp41'
        ftyp.append(be32(0x61766331)) // 'avc1'
        let ftypBox = box("ftyp", ftyp)

        let matrix: [UInt8] = [
            0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ]

        var mvhd = Data([0, 0, 0, 0]) // version 0, flags 0
        mvhd.append(be32(0)); mvhd.append(be32(0)) // creation / modification
        mvhd.append(be32(1_000))     // timescale
        mvhd.append(be32(0))         // duration (unknown for live)
        mvhd.append(be32(0x0001_0000)) // rate 1.0
        mvhd.append(be16(0x0100))    // volume 1.0
        mvhd.append(contentsOf: [0, 0]) // reserved
        mvhd.append(contentsOf: matrix)
        mvhd.append(contentsOf: [UInt8](repeating: 0, count: 24)) // pre_defined
        mvhd.append(be32(2))         // next_track_ID
        let mvhdBox = box("mvhd", mvhd)

        var tkhd = Data([0, 0, 0, 3]) // version 0, flags = enabled | in_movie
        tkhd.append(be32(0)); tkhd.append(be32(0))
        tkhd.append(be32(1))         // track_ID
        tkhd.append(be32(0))         // reserved
        tkhd.append(be32(0))         // duration
        tkhd.append(contentsOf: [UInt8](repeating: 0, count: 8)) // reserved
        tkhd.append(be16(0)); tkhd.append(be16(0)) // layer, alternate_group
        tkhd.append(be16(0)); tkhd.append(be16(0)) // volume, reserved
        tkhd.append(contentsOf: matrix)
        tkhd.append(be32(UInt32(width) << 16))
        tkhd.append(be32(UInt32(height) << 16))
        let tkhdBox = box("tkhd", tkhd)

        var mdhd = Data([0, 0, 0, 0])
        mdhd.append(be32(0)); mdhd.append(be32(0))
        mdhd.append(be32(timescale))
        mdhd.append(be32(0))
        mdhd.append(be16(0x55C4)) // 'und'
        mdhd.append(be16(0))
        let mdhdBox = box("mdhd", mdhd)

        var hdlr = Data([0, 0, 0, 0])
        hdlr.append(be32(0))             // pre_defined
        hdlr.append(be32(0x76696465))    // 'vide'
        hdlr.append(contentsOf: [UInt8](repeating: 0, count: 12))
        hdlr.append(contentsOf: "VideoHandler".utf8)
        hdlr.append(0)
        let hdlrBox = box("hdlr", hdlr)

        var vmhd = Data([0, 0, 0, 1])
        vmhd.append(be16(0))
        vmhd.append(contentsOf: [UInt8](repeating: 0, count: 6))
        let vmhdBox = box("vmhd", vmhd)

        var dref = be32(1) // entry_count
        let urlBox = fullBox("url ", version: 0, flags: 1, Data()) // self-contained
        let drefBox = fullBox("dref", version: 0, flags: 0, dref + urlBox)
        let dinfBox = box("dinf", drefBox)

        var avcC = Data()
        avcC.append(1) // configurationVersion
        avcC.append(sps.isEmpty ? 0x42 : sps[1]) // AVCProfileIndication
        avcC.append(sps.count > 2 ? sps[2] : 0)  // profile_compatibility
        avcC.append(sps.count > 3 ? sps[3] : 0x1E) // AVCLevelIndication
        avcC.append(0xFF) // 6 bits reserved + lengthSizeMinusOne = 3
        avcC.append(0xE1) // 3 bits reserved + numOfSequenceParameterSets = 1
        avcC.append(be16(UInt16(sps.count)))
        avcC.append(sps)
        avcC.append(1) // numOfPictureParameterSets
        avcC.append(be16(UInt16(pps.count)))
        avcC.append(pps)
        let avcCBox = box("avcC", avcC)

        var avc1 = Data([UInt8](repeating: 0, count: 6))
        avc1.append(be16(1))  // data_reference_index
        avc1.append(be16(0)); avc1.append(be16(0))
        avc1.append(contentsOf: [UInt8](repeating: 0, count: 12))
        avc1.append(be16(width))
        avc1.append(be16(height))
        avc1.append(be32(0x0048_0000)) // horizresolution 72 dpi
        avc1.append(be32(0x0048_0000)) // vertresolution
        avc1.append(be32(0))
        avc1.append(be16(1))  // frame_count
        avc1.append(contentsOf: [UInt8](repeating: 0, count: 32)) // compressorname
        avc1.append(be16(0x0018)) // depth
        avc1.append(be16(0xFFFF)) // pre_defined = -1
        avc1.append(avcCBox)
        let avc1Box = box("avc1", avc1)

        var stsd = Data([0, 0, 0, 0])
        stsd.append(be32(1))
        stsd.append(avc1Box)
        let stsdBox = fullBox("stsd", version: 0, flags: 0, stsd)

        let sttsBox = fullBox("stts", version: 0, flags: 0, be32(0))
        let stscBox = fullBox("stsc", version: 0, flags: 0, be32(0))
        let stszBox = fullBox("stsz", version: 0, flags: 0, be32(0) + be32(0))
        let stcoBox = fullBox("stco", version: 0, flags: 0, be32(0))
        let stblBox = box("stbl", stsdBox + sttsBox + stscBox + stszBox + stcoBox)
        let minfBox = box("minf", vmhdBox + dinfBox + stblBox)
        let mdiaBox = box("mdia", mdhdBox + hdlrBox + minfBox)
        let trakBox = box("trak", tkhdBox + mdiaBox)

        var trex = Data([0, 0, 0, 0])
        trex.append(be32(1)) // track_ID
        trex.append(be32(1)) // default_sample_description_index
        trex.append(be32(0)) // default_sample_duration
        trex.append(be32(0)) // default_sample_size
        trex.append(be32(0)) // default_sample_flags
        let trexBox = fullBox("trex", version: 0, flags: 0, trex)
        let mvexBox = box("mvex", trexBox)

        let moovBox = box("moov", mvhdBox + trakBox + mvexBox)
        return ftypBox + moovBox
    }
}
