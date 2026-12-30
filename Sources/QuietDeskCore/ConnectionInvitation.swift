import CoreGraphics
import Foundation
import Network

/// What a host hands to another Mac so that it can connect: where it listens and its pairing code, as one
/// token of text that survives a chat or a note. Whoever holds it can view and control the host, exactly
/// like the pairing code it contains.
public struct ConnectionInvitation: Equatable, Sendable {
    public static let prefix = "quietdesk://"
    /// Longer text is not an invitation, whatever it starts with.
    public static let maximumLength = 512

    /// A host name or an IP address, without brackets.
    public let address: String
    public let port: UInt16
    /// The pairing code in the form the host displays it.
    public let code: String

    public init(address: String, port: UInt16, key: PairingKey) throws {
        guard let address = Self.canonical(address), port > 0 else { throw DeskError.invalid("连接信息需要有效的地址和端口") }
        self.address = address; self.port = port; code = key.code
    }

    public var text: String {
        let host = address.contains(":") ? "[\(address)]" : address
        return Self.prefix + host + ":\(port)#" + code
    }

    /// Reads pasted text; nil when it is not a complete invitation. Surrounding white space is ignored,
    /// anything else that does not belong is not.
    public init?(text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= Self.maximumLength, text.lowercased().hasPrefix(Self.prefix) else { return nil }
        let parts = text.dropFirst(Self.prefix.count).split(separator: "#", omittingEmptySubsequences: false)
        guard parts.count == 2, let key = try? PairingKey(code: String(parts[1])) else { return nil }
        let endpoint = parts[0]
        let host: Substring, portText: Substring
        if endpoint.hasPrefix("[") {
            guard let close = endpoint.firstIndex(of: "]"), endpoint[endpoint.index(after: close)...].hasPrefix(":") else { return nil }
            host = endpoint[endpoint.index(after: endpoint.startIndex)..<close]
            portText = endpoint[endpoint.index(close, offsetBy: 2)...]
            guard host.contains(":") else { return nil }
        } else {
            guard let colon = endpoint.lastIndex(of: ":") else { return nil }
            host = endpoint[..<colon]; portText = endpoint[endpoint.index(after: colon)...]
            guard !host.contains(":") else { return nil }
        }
        guard portText.utf8.allSatisfy({ (48...57).contains($0) }), let port = UInt16(portText), port > 0,
              let address = Self.canonical(String(host)) else { return nil }
        self.address = address; self.port = port; code = key.code
    }

    // An IP address in its usual form or a host name of letters, digits, dots and hyphens.
    private static func canonical(_ address: String) -> String? {
        guard !address.isEmpty, address.utf8.count <= 253 else { return nil }
        if address.contains(":") {
            guard let ip = IPv6Address(address), !address.contains("%") else { return nil }
            return ip.debugDescription.lowercased()
        }
        if let ip = IPv4Address(address) { return ip.debugDescription }
        let labels = address.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
        }) else { return nil }
        return address.lowercased()
    }

    /// Addresses of this Mac that another device can try, the one on the default route first. Loopback,
    /// link-local and multicast addresses are left out.
    public static func localAddresses() -> [String] {
        var seen = Set<String>()
        return RelayPeerLocalCandidates.gather(port: 1).map(\.address).filter { seen.insert($0).inserted }
    }
}

public struct ConnectionInvitationEndpoint: Equatable, Identifiable, Sendable {
    public enum SourceKind: Equatable, Sendable {
        case lan

        public var badge: String {
            switch self {
            case .lan: return "局域网 / 直连"
            }
        }
    }

    public let address: String
    public let source: SourceKind

    public var id: String { address }

    public init(address: String, source: SourceKind) {
        self.address = address
        self.source = source
    }

    public func endpointLabel(port: String) -> String {
        let formatted = address.contains(":") ? "[\(address)]" : address
        return formatted + ":" + port
    }

    public static func candidates(localAddresses: [String]) -> [ConnectionInvitationEndpoint] {
        var result: [ConnectionInvitationEndpoint] = []
        var seen = Set<String>()
        for address in localAddresses {
            if seen.insert(address.lowercased()).inserted {
                result.append(ConnectionInvitationEndpoint(address: address, source: .lan))
            }
        }
        return result
    }
}

public enum ConnectionQRCode {
    // ISO/IEC 18004 Level M specs for Versions 1..=18: (ecCodewordsPerBlock, blockCount).
    private static let levelMSpecs: [(ecPerBlock: Int, blocks: Int)] = [
        (10, 1), (16, 1), (26, 1), (18, 2), (24, 2), (16, 4),
        (18, 4), (22, 4), (22, 5), (26, 5), (30, 5), (22, 8),
        (22, 9), (24, 9), (24, 10), (28, 10), (28, 11), (26, 13)
    ]

    private static let alignmentCenters: [[Int]] = [
        [], [6, 18], [6, 22], [6, 26], [6, 30], [6, 34],
        [6, 22, 38], [6, 24, 42], [6, 26, 46], [6, 28, 50], [6, 30, 54], [6, 32, 58],
        [6, 34, 62], [6, 26, 46, 66], [6, 26, 48, 70], [6, 26, 50, 74], [6, 30, 54, 78], [6, 30, 56, 82]
    ]

    /// Renders a crisp, locally generated QR code image in CPU memory without GPU or network dependencies.
    public static func cgImage(for invitation: ConnectionInvitation, moduleScale: Int = 8, quietZoneModules: Int = 4) -> CGImage? {
        cgImage(forText: invitation.text, moduleScale: moduleScale, quietZoneModules: quietZoneModules)
    }

    public static func cgImage(forText text: String, moduleScale: Int = 8, quietZoneModules: Int = 4) -> CGImage? {
        guard moduleScale >= 2, moduleScale <= 24, quietZoneModules >= 1, quietZoneModules <= 8,
              let matrix = encodeMatrix(Data(text.utf8)) else { return nil }
        return renderCGImage(size: matrix.size, modules: matrix.modules, moduleScale: moduleScale, quietZoneModules: quietZoneModules)
    }

    public static func renderCGImage(size: Int, modules: [Bool], moduleScale: Int = 8, quietZoneModules: Int = 4) -> CGImage? {
        guard size >= 21, modules.count == size * size, moduleScale >= 1, quietZoneModules >= 0 else { return nil }
        let totalModules = size + quietZoneModules * 2
        let pixelSize = totalModules * moduleScale
        var pixels = [UInt8](repeating: 255, count: pixelSize * pixelSize)
        for my in 0..<size {
            for mx in 0..<size where modules[my * size + mx] {
                let startY = (my + quietZoneModules) * moduleScale
                let startX = (mx + quietZoneModules) * moduleScale
                for py in startY..<(startY + moduleScale) {
                    let rowBase = py * pixelSize
                    for px in startX..<(startX + moduleScale) {
                        pixels[rowBase + px] = 0
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: pixelSize,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    public static func encodeMatrix(_ payload: Data) -> (size: Int, modules: [Bool])? {
        guard !payload.isEmpty, payload.count <= ConnectionInvitation.maximumLength else { return nil }
        var selected: (version: Int, dataCodewords: Int, countBits: Int, ecPerBlock: Int, blocks: Int)?
        for version in 1...levelMSpecs.count {
            let spec = levelMSpecs[version - 1]
            let totalCodewords = rawDataModules(version) / 8
            let dataCodewords = totalCodewords - spec.ecPerBlock * spec.blocks
            let countBits = version <= 9 ? 8 : 16
            if 4 + countBits + payload.count * 8 <= dataCodewords * 8 {
                selected = (version, dataCodewords, countBits, spec.ecPerBlock, spec.blocks)
                break
            }
        }
        guard let chosen = selected else { return nil }

        var bits: [Bool] = []
        bits.reserveCapacity(chosen.dataCodewords * 8)
        appendBits(0b0100, count: 4, to: &bits)
        appendBits(payload.count, count: chosen.countBits, to: &bits)
        for byte in payload { appendBits(Int(byte), count: 8, to: &bits) }
        let capacityBits = chosen.dataCodewords * 8
        appendBits(0, count: min(4, capacityBits - bits.count), to: &bits)
        while bits.count % 8 != 0 { bits.append(false) }

        var dataBytes: [UInt8] = []
        dataBytes.reserveCapacity(chosen.dataCodewords)
        for chunkStart in stride(from: 0, to: bits.count, by: 8) {
            var byte: UInt8 = 0
            for idx in chunkStart..<(chunkStart + 8) { byte = (byte << 1) | (bits[idx] ? 1 : 0) }
            dataBytes.append(byte)
        }
        let padBytes: [UInt8] = [0xEC, 0x11]
        var padIndex = 0
        while dataBytes.count < chosen.dataCodewords {
            dataBytes.append(padBytes[padIndex & 1])
            padIndex += 1
        }

        let codewords = interleaveWithECC(dataBytes, ecPerBlock: chosen.ecPerBlock, blocks: chosen.blocks)
        let size = 17 + chosen.version * 4
        var baseModules = [Bool](repeating: false, count: size * size)
        var isFunction = [Bool](repeating: false, count: size * size)
        drawFunctionPatterns(version: chosen.version, size: size, modules: &baseModules, isFunction: &isFunction)
        drawCodewords(size: size, codewords: codewords, modules: &baseModules, isFunction: isFunction)

        var bestPenalty = Int.max
        var bestModules = baseModules
        for mask in 0..<8 {
            var candidate = baseModules
            applyMask(size: size, mask: mask, modules: &candidate, isFunction: isFunction)
            drawFormatBits(size: size, mask: mask, modules: &candidate)
            let score = penaltyScore(size: size, modules: candidate)
            if score < bestPenalty {
                bestPenalty = score
                bestModules = candidate
            }
        }
        return (size, bestModules)
    }

    private static func appendBits(_ value: Int, count: Int, to out: inout [Bool]) {
        guard count > 0 else { return }
        for shift in stride(from: count - 1, through: 0, by: -1) {
            out.append(((value >> shift) & 1) != 0)
        }
    }

    private static func rawDataModules(_ version: Int) -> Int {
        let size = 17 + version * 4
        var total = size * size - 3 * 64 - 2 * (size - 16) - 31
        let alignCount = alignmentCenters[version - 1].count
        if alignCount > 0 {
            total -= (alignCount * alignCount - 3) * 25
            if alignCount >= 2 { total += (alignCount - 2) * 10 }
        }
        if version >= 7 { total -= 36 }
        return total
    }

    private static func gfMul(_ lhs: UInt8, _ rhs: UInt8) -> UInt8 {
        var x = lhs, y = rhs, z: UInt8 = 0
        for _ in 0..<8 {
            if (y & 1) != 0 { z ^= x }
            y >>= 1
            let carry = (x & 0x80) != 0
            x <<= 1
            if carry { x ^= 0x1D }
        }
        return z
    }

    private static func rsGenerator(_ degree: Int) -> [UInt8] {
        var poly = [UInt8](repeating: 0, count: degree)
        poly[degree - 1] = 1
        var root: UInt8 = 1
        for _ in 0..<degree {
            for i in 0..<degree {
                poly[i] = gfMul(poly[i], root)
                if i + 1 < degree { poly[i] ^= poly[i + 1] }
            }
            root = gfMul(root, 0x02)
        }
        return poly
    }

    private static func rsRemainder(_ data: ArraySlice<UInt8>, generator: [UInt8]) -> [UInt8] {
        var rem = [UInt8](repeating: 0, count: generator.count)
        for byte in data {
            let factor = byte ^ rem[0]
            for i in 0..<(generator.count - 1) { rem[i] = rem[i + 1] }
            rem[generator.count - 1] = 0
            for i in 0..<generator.count { rem[i] ^= gfMul(generator[i], factor) }
        }
        return rem
    }

    private static func interleaveWithECC(_ data: [UInt8], ecPerBlock: Int, blocks: Int) -> [UInt8] {
        let shortLen = data.count / blocks
        let numLong = data.count % blocks
        let numShort = blocks - numLong
        let generator = rsGenerator(ecPerBlock)
        var dataBlocks: [ArraySlice<UInt8>] = []
        var eccBlocks: [[UInt8]] = []
        var offset = 0
        for idx in 0..<blocks {
            let length = shortLen + (idx >= numShort ? 1 : 0)
            let slice = data[offset..<(offset + length)]
            offset += length
            dataBlocks.append(slice)
            eccBlocks.append(rsRemainder(slice, generator: generator))
        }
        var out: [UInt8] = []
        out.reserveCapacity(data.count + ecPerBlock * blocks)
        let maxLen = shortLen + (numLong > 0 ? 1 : 0)
        for col in 0..<maxLen {
            for block in dataBlocks where col < block.count {
                out.append(block[block.startIndex + col])
            }
        }
        for col in 0..<ecPerBlock {
            for ecc in eccBlocks { out.append(ecc[col]) }
        }
        return out
    }

    private static func setFunc(_ size: Int, _ x: Int, _ y: Int, _ dark: Bool, _ modules: inout [Bool], _ isFunction: inout [Bool]) {
        let idx = y * size + x
        modules[idx] = dark
        isFunction[idx] = true
    }

    private static func drawFunctionPatterns(version: Int, size: Int, modules: inout [Bool], isFunction: inout [Bool]) {
        for i in 0..<size {
            setFunc(size, 6, i, i % 2 == 0, &modules, &isFunction)
            setFunc(size, i, 6, i % 2 == 0, &modules, &isFunction)
        }
        for (cx, cy) in [(3, 3), (size - 4, 3), (3, size - 4)] {
            for dy in -4...4 {
                for dx in -4...4 {
                    let x = cx + dx, y = cy + dy
                    if (0..<size).contains(x), (0..<size).contains(y) {
                        let dist = max(abs(dx), abs(dy))
                        setFunc(size, x, y, dist != 2 && dist != 4, &modules, &isFunction)
                    }
                }
            }
        }
        let centers = alignmentCenters[version - 1]
        for (iy, cy) in centers.enumerated() {
            for (ix, cx) in centers.enumerated() {
                let overlaps = (ix == 0 && iy == 0) || (ix == 0 && iy == centers.count - 1) || (ix == centers.count - 1 && iy == 0)
                if !overlaps {
                    for dy in -2...2 {
                        for dx in -2...2 {
                            setFunc(size, cx + dx, cy + dy, max(abs(dx), abs(dy)) != 1, &modules, &isFunction)
                        }
                    }
                }
            }
        }
        for i in 0...8 where i != 6 {
            setFunc(size, 8, i, false, &modules, &isFunction)
            setFunc(size, i, 8, false, &modules, &isFunction)
        }
        for i in 0..<8 { setFunc(size, size - 1 - i, 8, false, &modules, &isFunction) }
        for i in 0..<7 { setFunc(size, 8, size - 1 - i, false, &modules, &isFunction) }
        setFunc(size, 8, size - 8, true, &modules, &isFunction)

        if version >= 7 {
            var rem = version
            for _ in 0..<12 { rem = (rem << 1) ^ ((rem >> 11) * 0x1F25) }
            let bits = (version << 12) | rem
            for i in 0..<18 {
                let dark = ((bits >> i) & 1) != 0
                let a = size - 11 + (i % 3), b = i / 3
                setFunc(size, b, a, dark, &modules, &isFunction)
                setFunc(size, a, b, dark, &modules, &isFunction)
            }
        }
    }

    private static func drawCodewords(size: Int, codewords: [UInt8], modules: inout [Bool], isFunction: [Bool]) {
        var bitIdx = 0
        let totalBits = codewords.count * 8
        var right = size - 1
        var upward = true
        while right >= 1 {
            if right == 6 { right -= 1 }
            for step in 0..<size {
                let y = upward ? (size - 1 - step) : step
                for dx in 0..<2 {
                    let x = right - dx
                    if !isFunction[y * size + x] {
                        let dark = bitIdx < totalBits && ((codewords[bitIdx / 8] >> (7 - (bitIdx % 8))) & 1) != 0
                        modules[y * size + x] = dark
                        bitIdx += 1
                    }
                }
            }
            upward.toggle()
            right -= 2
        }
    }

    private static func applyMask(size: Int, mask: Int, modules: inout [Bool], isFunction: [Bool]) {
        for y in 0..<size {
            for x in 0..<size {
                let idx = y * size + x
                guard !isFunction[idx] else { continue }
                let invert: Bool
                switch mask {
                case 0: invert = (x + y) % 2 == 0
                case 1: invert = y % 2 == 0
                case 2: invert = x % 3 == 0
                case 3: invert = (x + y) % 3 == 0
                case 4: invert = (y / 2 + x / 3) % 2 == 0
                case 5: invert = (x * y) % 2 + (x * y) % 3 == 0
                case 6: invert = ((x * y) % 2 + (x * y) % 3) % 2 == 0
                default: invert = ((x + y) % 2 + (x * y) % 3) % 2 == 0
                }
                if invert { modules[idx].toggle() }
            }
        }
    }

    private static func drawFormatBits(size: Int, mask: Int, modules: inout [Bool]) {
        let data = mask & 0b111
        var rem = data
        for _ in 0..<10 { rem = (rem << 1) ^ ((rem >> 9) * 0x537) }
        let bits = ((data << 10) | rem) ^ 0x5412
        func bit(_ i: Int) -> Bool { ((bits >> i) & 1) != 0 }
        for i in 0...5 { modules[i * size + 8] = bit(i) }
        modules[7 * size + 8] = bit(6)
        modules[8 * size + 8] = bit(7)
        modules[8 * size + 7] = bit(8)
        for i in 9...14 { modules[8 * size + (14 - i)] = bit(i) }
        for i in 0..<8 { modules[8 * size + (size - 1 - i)] = bit(i) }
        for i in 8..<15 { modules[(size - 15 + i) * size + 8] = bit(i) }
        modules[(size - 8) * size + 8] = true
    }

    private static func penaltyScore(size: Int, modules: [Bool]) -> Int {
        var penalty = 0
        for major in 0..<size {
            for horizontal in [true, false] {
                func line(_ i: Int) -> Bool { horizontal ? modules[major * size + i] : modules[i * size + major] }
                var runColor = line(0)
                var runLen = 1
                for i in 1..<size {
                    let c = line(i)
                    if c == runColor {
                        runLen += 1
                    } else {
                        if runLen >= 5 { penalty += 3 + (runLen - 5) }
                        runColor = c
                        runLen = 1
                    }
                }
                if runLen >= 5 { penalty += 3 + (runLen - 5) }
                if size >= 7 {
                    for start in 0...(size - 7) {
                        if line(start) && !line(start + 1) && line(start + 2) && line(start + 3)
                            && line(start + 4) && !line(start + 5) && line(start + 6) {
                            let leftQuiet = start >= 4 && ((start - 4)..<start).allSatisfy { !line($0) }
                            let rightQuiet = start + 11 <= size && ((start + 7)..<(start + 11)).allSatisfy { !line($0) }
                            if leftQuiet || rightQuiet { penalty += 40 }
                        }
                    }
                }
            }
        }
        for y in 0..<(size - 1) {
            for x in 0..<(size - 1) {
                let c = modules[y * size + x]
                if modules[y * size + x + 1] == c && modules[(y + 1) * size + x] == c && modules[(y + 1) * size + x + 1] == c {
                    penalty += 3
                }
            }
        }
        let darkCount = modules.reduce(0) { $0 + ($1 ? 1 : 0) }
        let total = size * size
        let k = (abs(darkCount * 20 - total * 10) + total - 1) / total - 1
        if k > 0 { penalty += k * 10 }
        return penalty
    }
}
