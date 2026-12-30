import CoreMedia
import Foundation

enum AV1Video {
    static let probePacket: VideoPacket = {
        // One 128x128 Main-profile frame generated from a solid gray surface.
        let sequence = Data([0x0a, 0x0a, 0, 0, 0, 3, 0x37, 0xff, 0xe2, 0x57, 0xc8, 2])
        let frame = Data([0x32, 0x10, 0x10, 0, 0x85, 0xa0, 4, 0x10, 0x20, 0x80, 0, 4, 0, 0x28, 0xf3, 0xd7, 0x3c, 0x98])
        return VideoPacket(sequence: 0, codec: .av1, vps: Data(), sps: sequence, pps: Data(), avcc: frame)
    }()

    private static var invalid: DeskError { .invalid("AV1 视频数据无效") }

    private static func obu(_ reader: inout ByteReader) throws -> (UInt8, Data) {
        let header: UInt8 = try reader.take()
        guard header & 0x83 == 2 else { throw invalid }
        if header & 4 != 0 {
            let extensionIDs: UInt8 = try reader.take()
            guard extensionIDs == 0 else { throw invalid }
        }
        var length: UInt64 = 0
        for index in 0..<8 {
            let byte: UInt8 = try reader.take()
            length |= UInt64(byte & 127) << (7 * index)
            if byte & 128 == 0 {
                guard length <= reader.remaining else { throw invalid }
                return ((header >> 3) & 15, try reader.bytes(Int(length)))
            }
        }
        throw invalid
    }

    static func isKey(_ data: Data) throws -> Bool {
        var reader = ByteReader(data)
        var key: Bool?
        while reader.remaining > 0 {
            let (kind, payload) = try obu(&reader)
            switch kind {
            case 3, 6:
                guard key == nil, let header = payload.first else { throw invalid }
                key = header & 0xf0 == 0x10
            case 2, 4, 5, 15: break
            default: throw invalid
            }
        }
        guard let key else { throw invalid }
        return key
    }

    static func validate(_ packet: VideoPacket) throws -> Bool {
        let key = try isKey(packet.avcc)
        guard key == !packet.sps.isEmpty else { throw invalid }
        if key {
            _ = try sequencePayload(packet.sps)
        }
        return key
    }

    private static func sequencePayload(_ sequence: Data) throws -> Data {
        var reader = ByteReader(sequence)
        let (kind, payload) = try obu(&reader)
        guard kind == 1, reader.remaining == 0, let first = payload.first, first & 0xf8 == 0 else { throw invalid }
        return payload
    }

    private struct Bits {
        let bytes: [UInt8]
        var position = 0

        mutating func read(_ count: Int) throws -> Int {
            guard position + count <= bytes.count * 8 else { throw AV1Video.invalid }
            var value = 0
            for _ in 0..<count {
                value = (value << 1) | Int((bytes[position / 8] >> (7 - position % 8)) & 1)
                position += 1
            }
            return value
        }
    }

    static func format(sequence: Data) throws -> CMVideoFormatDescription {
        var bits = Bits(bytes: Array(try sequencePayload(sequence)))
        _ = try bits.read(5)
        var bufferDelayBits = 0
        if try bits.read(1) == 1 { // timing_info_present_flag
            _ = try bits.read(32)
            _ = try bits.read(32)
            if try bits.read(1) == 1 { // equal_picture_interval
                var leadingZeros = 0
                while leadingZeros < 32, try bits.read(1) == 0 { leadingZeros += 1 }
                if leadingZeros < 32 { _ = try bits.read(leadingZeros) }
            }
            if try bits.read(1) == 1 { // decoder_model_info_present_flag
                bufferDelayBits = try bits.read(5) + 1
                _ = try bits.read(42)
            }
        }
        // A desktop stream carries one unlayered operating point.
        let initialDelay = try bits.read(1)
        guard try bits.read(5) == 0, try bits.read(12) == 0 else { throw invalid }
        let level = try bits.read(5)
        let tier = try level > 7 ? bits.read(1) : 0
        if bufferDelayBits > 0, try bits.read(1) == 1 { _ = try bits.read(2 * bufferDelayBits + 1) }
        if initialDelay == 1, try bits.read(1) == 1 { _ = try bits.read(4) }
        let widthBits = try bits.read(4) + 1
        let heightBits = try bits.read(4) + 1
        let width = try bits.read(widthBits) + 1
        let height = try bits.read(heightBits) + 1
        guard width >= 2, height >= 2, width <= 8192, height <= 8192, width * height <= 36_000_000 else { throw invalid }

        if try bits.read(1) == 1 { _ = try bits.read(7) } // frame ID lengths
        _ = try bits.read(7) // coding tool flags through enable_dual_filter
        let orderHint = try bits.read(1)
        if orderHint == 1 { _ = try bits.read(2) }
        let screenTools = try bits.read(1) == 1 ? 2 : bits.read(1)
        if screenTools > 0, try bits.read(1) == 0 { _ = try bits.read(1) }
        if orderHint == 1 { _ = try bits.read(3) }
        _ = try bits.read(3) // super-resolution, CDEF, loop restoration
        guard try bits.read(1) == 0, try bits.read(1) == 0 else { throw invalid } // 8-bit color
        if try bits.read(1) == 1 {
            let primaries = try bits.read(8)
            let transfer = try bits.read(8)
            let matrix = try bits.read(8)
            guard (primaries, transfer, matrix) != (1, 13, 0) else { throw invalid }
        }
        _ = try bits.read(1) // color range
        let chromaPosition = try bits.read(2)
        // ISO BMFF AV1CodecConfigurationRecord followed by the sized sequence OBU.
        let config = Data([0x81, UInt8(level), UInt8((tier << 7) | 12 | chromaPosition), 0]) + sequence
        let extensions = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["av1C": config]] as CFDictionary
        var format: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_AV1,
            width: Int32(width), height: Int32(height), extensions: extensions, formatDescriptionOut: &format)
        guard status == noErr, let format else { throw DeskError.system("AV1 视频格式不可用", status) }
        return format
    }
}
