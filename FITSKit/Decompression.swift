import Compression
import Foundation
import zlib

/// The ways that the pages of Parquet files are compressed, by their numbers there.
enum ParquetCodec: Int {
    case none, snappy, gzip, lzo, brotli, lz4, zstd, lz4Raw

    /// - Parameter size: Of the result, which is known in advance.
    func decompress(_ bytes: Bytes, size: Int) throws -> [UInt8] {
        let damaged = FITSError("The compressed data are damaged")
        guard size >= 0, size <= Int(Int32.max) else { throw damaged }
        if size == 0 { return [] }
        if self == .none {
            guard bytes.count == size else { throw damaged }
            return Array(bytes)
        }
        if self == .lzo { throw FITSError("Parquet files compressed by LZO cannot be opened") }
        return try [UInt8](unsafeUninitializedCapacity: size) { output, count in
            let isDone: Bool
            switch self {
            case .none, .lzo: isDone = false
            case .snappy: isDone = decodeSnappy(bytes, output, size)
            case .gzip: isDone = decodeGzip(bytes, output, size)
            case .brotli: isDone = decodeByApple(bytes, output, size, COMPRESSION_BROTLI)
            case .lz4Raw: isDone = decodeByApple(bytes, output, size, COMPRESSION_LZ4_RAW)
            // It was never told how this one is to be written
            case .lz4: isDone = decodeFramed(bytes, output, size) || decodeByApple(bytes, output, size, COMPRESSION_LZ4_RAW)
            case .zstd:
                var decoder = Zstandard(input: bytes, output: UnsafeMutableBufferPointer(rebasing: output[..<size]))
                try decoder.decode()
                isDone = true
            }
            guard isDone else { throw damaged }
            count = size
        }
    }
}

/// When the size of the result is not known.
func decompressZstandard(_ bytes: Bytes, atMost limit: Int) throws -> [UInt8] {
    var size = max(16 * bytes.count, 1 << 16)
    while true {
        size = min(size, limit)
        do {
            return try [UInt8](unsafeUninitializedCapacity: size) { output, count in
                var decoder = Zstandard(input: bytes, output: UnsafeMutableBufferPointer(rebasing: output[..<size]))
                count = try decoder.decode(isWhole: false)
            }
        } catch {
            // There may have been too little place for it
            guard size < limit else { throw error }
            size *= 16
        }
    }
}

private func decodeByApple(_ bytes: Bytes, _ output: UnsafeMutableBufferPointer<UInt8>, _ size: Int, _ algorithm: compression_algorithm) -> Bool {
    guard let source = bytes.baseAddress else { return false }
    return compression_decode_buffer(output.baseAddress!, size, source, bytes.count, nil, algorithm) == size
}

/// Blocks of LZ4 with their sizes before them, as Hadoop writes them.
private func decodeFramed(_ bytes: Bytes, _ output: UnsafeMutableBufferPointer<UInt8>, _ size: Int) -> Bool {
    var at = 0, done = 0
    func number(_ at: Int) -> Int { bytes[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) } }
    while done < size {
        guard at + 8 <= bytes.count else { return false }
        let whole = number(at), part = number(at + 4)
        at += 8
        guard whole > 0, whole <= size - done, part > 0, part <= bytes.count - at,
              decodeByApple(Bytes(rebasing: bytes[at..<(at + part)]), UnsafeMutableBufferPointer(rebasing: output[done...]), whole, COMPRESSION_LZ4_RAW) else { return false }
        at += part
        done += whole
    }
    return at == bytes.count
}

private func decodeGzip(_ bytes: Bytes, _ output: UnsafeMutableBufferPointer<UInt8>, _ size: Int) -> Bool {
    var stream = z_stream()
    // Either gzip or zlib, whichever it is
    guard inflateInit2_(&stream, 32 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
    defer { inflateEnd(&stream) }
    stream.next_in = UnsafeMutablePointer(mutating: bytes.baseAddress)
    stream.avail_in = uInt(bytes.count)
    stream.next_out = output.baseAddress
    stream.avail_out = uInt(size)
    while true {
        let status = inflate(&stream, Z_NO_FLUSH)
        guard status == Z_OK || status == Z_STREAM_END else { return false }
        if stream.avail_out == 0 { return true }
        // There may be several parts
        if status == Z_STREAM_END, stream.avail_in == 0 || inflateReset(&stream) != Z_OK { return false }
    }
}

private func decodeSnappy(_ bytes: Bytes, _ output: UnsafeMutableBufferPointer<UInt8>, _ size: Int) -> Bool {
    var i = 0, done = 0, length = 0, shift = 0
    while true {
        guard i < bytes.count, shift < 35 else { return false }
        length |= Int(bytes[i] & 0x7f) << shift
        shift += 7
        i += 1
        if bytes[i - 1] < 0x80 { break }
    }
    guard length == size, let source = bytes.baseAddress, let target = output.baseAddress else { return false }
    while i < bytes.count {
        let tag = Int(source[i])
        i += 1
        if tag & 3 == 0 {
            var count = tag >> 2 + 1
            if count > 60 {
                let extra = count - 60
                guard i + extra <= bytes.count else { return false }
                count = (0..<extra).reduce(0) { $0 | Int(source[i + $1]) << (8 * $1) } + 1
                i += extra
            }
            guard count <= bytes.count - i, count <= size - done else { return false }
            memcpy(target + done, source + i, count)
            i += count
            done += count
        } else {
            let extra = [0, 1, 2, 4][tag & 3], count = tag & 3 == 1 ? tag >> 2 & 7 + 4 : tag >> 2 + 1
            guard i + extra <= bytes.count else { return false }
            var offset = Int(source[i])
            if extra == 1 { offset |= (tag >> 5) << 8 }
            for k in 1..<max(extra, 1) where extra > 1 { offset |= Int(source[i + k]) << (8 * k) }
            i += extra
            guard offset > 0, offset <= done, count <= size - done else { return false }
            repeatBytes(target + done, offset: offset, count: count)
            done += count
        }
    }
    return done == size
}

/// Copies what is before, which may overlap with where it goes.
@inline(__always)
private func repeatBytes(_ target: UnsafeMutablePointer<UInt8>, offset: Int, count: Int) {
    if offset >= count { memcpy(target, target - offset, count) } else { for k in 0..<count { target[k] = target[k - offset] } }
}

/// The decoder of Zstandard, by RFC 8878. There are no dictionaries, and the checksums are not looked at.
private struct Zstandard {
    private struct Damaged: LocalizedError { var errorDescription: String? { "The compressed data are damaged" } }

    /// Bits that are read from the end to the beginning.
    private struct Backwards {
        let bytes: Bytes
        /// How many are left. Below zero when more were taken than there are.
        var left: Int

        init(_ bytes: Bytes) throws {
            guard let last = bytes.last, last != 0 else { throw Damaged() }
            self.bytes = bytes
            // The highest bit only marks the end
            left = 8 * bytes.count - 1 - last.leadingZeroBitCount
        }

        /// The next ones, with zeros after there are none left. No more than 56 of them.
        @inline(__always)
        func peek(_ count: Int) -> Int {
            let start = left - count
            if start < 0 { return left <= 0 ? 0 : (load(0) & (1 << left - 1)) << -start }
            return load(start) & (1 << count - 1)
        }

        @inline(__always)
        private func load(_ bit: Int) -> Int {
            let first = bit >> 3
            if first + 8 <= bytes.count {
                return Int(truncatingIfNeeded: UnsafeRawPointer(bytes.baseAddress! + first).loadUnaligned(as: UInt64.self).littleEndian >> UInt64(bit & 7))
            }
            var value: UInt64 = 0
            for k in first..<bytes.count { value |= UInt64(bytes[k]) << UInt64(8 * (k - first)) }
            return Int(truncatingIfNeeded: value >> UInt64(bit & 7))
        }

        @inline(__always)
        mutating func take(_ count: Int) -> Int {
            let value = peek(count)
            left -= count
            return value
        }
    }

    /// A table of finite state entropy.
    private struct States {
        struct Entry { var symbol: UInt8 = 0, bits: UInt8 = 0, base: UInt16 = 0 }
        let accuracy: Int
        var entries: [Entry]

        init(always symbol: UInt8) {
            accuracy = 0
            entries = [Entry(symbol: symbol)]
        }

        init(_ counts: [Int], accuracy: Int) throws {
            self.accuracy = accuracy
            let size = 1 << accuracy, step = size >> 1 + size >> 3 + 3
            entries = [Entry](repeating: Entry(), count: size)
            var next = counts.map { $0 < 0 ? 1 : $0 }, high = size, at = 0
            guard next.reduce(0, +) == size else { throw Damaged() }
            for (symbol, count) in counts.enumerated() where count < 0 {
                high -= 1
                entries[high].symbol = UInt8(symbol)
            }
            for (symbol, count) in counts.enumerated() where count > 0 {
                for _ in 0..<count {
                    entries[at].symbol = UInt8(symbol)
                    repeat { at = (at + step) & (size - 1) } while at >= high
                }
            }
            for i in 0..<size {
                let symbol = Int(entries[i].symbol), state = next[symbol]
                next[symbol] += 1
                let bits = accuracy - (Int.bitWidth - 1 - state.leadingZeroBitCount)
                entries[i].bits = UInt8(bits)
                entries[i].base = UInt16(state << bits - size)
            }
        }
    }

    private struct Huffman {
        var bits = 0
        /// The symbol, and above it the number of bits it takes.
        var entries: [UInt16] = []
    }

    private static let literals = try! States([4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1], accuracy: 6)
    private static let offsets = try! States([1, 1, 1, 1, 1, 1, 2, 2, 2] + [Int](repeating: 1, count: 15) + [Int](repeating: -1, count: 5), accuracy: 5)
    private static let matches = try! States([1, 4, 3, 2, 2, 2, 2, 2, 2] + [Int](repeating: 1, count: 37) + [Int](repeating: -1, count: 7), accuracy: 6)
    /// The lengths that the codes start from, and the bits to be added.
    private static let literalLengths: [(base: Int, bits: Int)] = (0..<16).map { ($0, 0) }
        + [(16, 1), (18, 1), (20, 1), (22, 1), (24, 2), (28, 2), (32, 3), (40, 3), (48, 4), (64, 6)] + (7...16).map { (1 << $0, $0) }
    private static let matchLengths: [(base: Int, bits: Int)] = (3..<35).map { ($0, 0) }
        + [(35, 1), (37, 1), (39, 1), (41, 1), (43, 2), (47, 2), (51, 3), (59, 3), (67, 4), (83, 4), (99, 5)] + (7...16).map { (1 << $0 + 3, $0) }

    private let input: Bytes
    private let output: UnsafeMutableBufferPointer<UInt8>
    private var at = 0, done = 0, frameStart = 0
    private var huffman = Huffman()
    private var tables: [States?] = [nil, nil, nil]
    private var recent = (1, 4, 8)

    init(input: Bytes, output: UnsafeMutableBufferPointer<UInt8>) {
        self.input = input
        self.output = output
    }

    private mutating func number(_ count: Int) throws -> Int {
        guard count <= input.count - at else { throw Damaged() }
        defer { at += count }
        return (0..<count).reduce(0) { $0 | Int(truncatingIfNeeded: UInt64(input[at + $1]) << UInt64(8 * $1)) }
    }

    private mutating func slice(_ count: Int) throws -> Bytes {
        guard count >= 0, count <= input.count - at else { throw Damaged() }
        defer { at += count }
        return Bytes(rebasing: input[at..<(at + count)])
    }

    /// - Returns: How many bytes there were, all that there is place for unless told otherwise.
    @discardableResult
    mutating func decode(isWhole: Bool = true) throws -> Int {
        while at < input.count {
            let magic = try number(4)
            if magic & 0xffff_fff0 == 0x184d_2a50 {
                _ = try slice(number(4))
                continue
            }
            guard magic == 0xfd2f_b528 else { throw Damaged() }
            let flags = try number(1), isSingle = flags & 32 != 0
            if !isSingle { at += 1 }
            guard try number([0, 1, 2, 4][flags & 3]) == 0 else { throw FITSError("The data were compressed with a dictionary that is not in the file") }
            _ = try number([isSingle ? 1 : 0, 2, 4, 8][flags >> 6])
            huffman = Huffman()
            tables = [nil, nil, nil]
            recent = (1, 4, 8)
            frameStart = done
            var isLast = false
            while !isLast {
                let header = try number(3), size = header >> 3
                isLast = header & 1 != 0
                switch header >> 1 & 3 {
                case 0: try put(slice(size))
                case 1:
                    let byte = try number(1)
                    guard size <= output.count - done else { throw Damaged() }
                    memset(output.baseAddress! + done, Int32(byte), size)
                    done += size
                case 2: try decodeBlock(slice(size))
                default: throw Damaged()
                }
            }
            if flags & 4 != 0 { at += 4 }
        }
        guard done == output.count || !isWhole else { throw Damaged() }
        return done
    }

    private mutating func put(_ bytes: Bytes) throws {
        guard bytes.count <= output.count - done else { throw Damaged() }
        if !bytes.isEmpty { memcpy(output.baseAddress! + done, bytes.baseAddress!, bytes.count) }
        done += bytes.count
    }

    private mutating func decodeBlock(_ block: Bytes) throws {
        var i = 0
        let literals = try readLiterals(block, &i)
        try literals.withUnsafeBufferPointer { literals in
            try readSequences(block, i, literals)
        }
    }

    // MARK: Literals

    private mutating func readLiterals(_ block: Bytes, _ i: inout Int) throws -> [UInt8] {
        func byte(_ k: Int) throws -> Int {
            guard k < block.count else { throw Damaged() }
            return Int(block[k])
        }
        let first = try byte(0), type = first & 3, format = first >> 2 & 3
        if type < 2 {
            let size: Int
            switch format {
            case 1: (size, i) = (first >> 4 | (try byte(1)) << 4, 2)
            case 3: (size, i) = (first >> 4 | (try byte(1)) << 4 | (try byte(2)) << 12, 3)
            default: (size, i) = (first >> 3, 1)
            }
            if type == 1 {
                i += 1
                return [UInt8](repeating: UInt8(try byte(i - 1)), count: size)
            }
            guard size <= block.count - i else { throw Damaged() }
            defer { i += size }
            return Array(block[i..<(i + size)])
        }
        let width = [10, 10, 14, 18][format], length = [3, 3, 4, 5][format]
        let header = try (0..<length).reduce(0) { try $0 | byte($1) << (8 * $1) } >> 4
        let size = header & (1 << width - 1), packed = header >> width & (1 << width - 1)
        i = length
        guard packed <= block.count - i else { throw Damaged() }
        var data = Bytes(rebasing: block[i..<(i + packed)])
        i += packed
        if type == 2 { data = Bytes(rebasing: data[(try readHuffman(data))...]) }
        guard !huffman.entries.isEmpty else { throw Damaged() }

        let table = huffman
        return try [UInt8](unsafeUninitializedCapacity: size) { result, count in
            func decode(_ bytes: Bytes, _ range: Range<Int>) throws {
                var stream = try Backwards(bytes)
                table.entries.withUnsafeBufferPointer { entries in
                    for k in range {
                        let entry = entries[stream.peek(table.bits)]
                        stream.left -= Int(entry >> 8)
                        result[k] = UInt8(truncatingIfNeeded: entry)
                    }
                }
                guard stream.left == 0 else { throw Damaged() }
            }
            if format == 0 { try decode(data, 0..<size) } else {
                guard data.count > 6 else { throw Damaged() }
                let part = (size + 3) / 4
                guard 3 * part <= size else { throw Damaged() }
                var start = 6
                for k in 0..<4 {
                    let end = k == 3 ? data.count : start + Int(data[2 * k]) + Int(data[2 * k + 1]) << 8
                    guard end <= data.count, end >= start else { throw Damaged() }
                    try decode(Bytes(rebasing: data[start..<end]), (k * part)..<(k == 3 ? size : (k + 1) * part))
                    start = end
                }
            }
            count = size
        }
    }

    /// Gives how many bytes the table took.
    private mutating func readHuffman(_ data: Bytes) throws -> Int {
        guard let first = data.first.map(Int.init) else { throw Damaged() }
        var weights: [Int] = [], used: Int
        if first >= 128 {
            let count = first - 127
            used = 1 + (count + 1) / 2
            guard used <= data.count else { throw Damaged() }
            weights = (0..<count).map { Int($0 % 2 == 0 ? data[1 + $0 / 2] >> 4 : data[1 + $0 / 2] & 15) }
        } else {
            used = 1 + first
            guard used <= data.count else { throw Damaged() }
            let part = Bytes(rebasing: data[1..<used])
            var start = 0
            let states = try Self.readStates(part, &start, largest: 6, symbols: 256)
            var stream = try Backwards(Bytes(rebasing: part[start...]))
            var one = stream.take(states.accuracy), two = stream.take(states.accuracy)
            // Two of them, in turns
            while true {
                guard weights.count < 255 else { throw Damaged() }
                let entry = states.entries[one]
                weights.append(Int(entry.symbol))
                one = Int(entry.base) + stream.take(Int(entry.bits))
                if stream.left < 0 {
                    weights.append(Int(states.entries[two].symbol))
                    break
                }
                swap(&one, &two)
            }
        }
        guard weights.allSatisfy({ $0 <= 12 }) else { throw Damaged() }
        let sum = weights.reduce(0) { $0 + ($1 > 0 ? 1 << ($1 - 1) : 0) }
        guard sum > 0 else { throw Damaged() }
        // The last one is what is missing to a power of two
        let bits = Int.bitWidth - sum.leadingZeroBitCount, rest = 1 << bits - sum
        guard bits <= 12, rest.nonzeroBitCount == 1, weights.count < 256 else { throw Damaged() }
        weights.append(rest.trailingZeroBitCount + 1)
        huffman = Huffman(bits: bits)
        huffman.entries.reserveCapacity(1 << bits)
        for weight in 1...bits {
            for (symbol, _) in weights.enumerated().filter({ $0.element == weight }) {
                huffman.entries.append(contentsOf: repeatElement(UInt16((bits + 1 - weight) << 8 | symbol), count: 1 << (weight - 1)))
            }
        }
        guard huffman.entries.count == 1 << bits else { throw Damaged() }
        return used
    }

    /// The table as it is written, before the data.
    private static func readStates(_ data: Bytes, _ at: inout Int, largest: Int, symbols: Int) throws -> States {
        var bit = 8 * at
        func take(_ count: Int) throws -> Int {
            guard bit + count <= 8 * data.count + 7 else { throw Damaged() }
            var value = 0
            for k in 0..<count where (bit + k) >> 3 < data.count { value |= Int(data[(bit + k) >> 3] >> UInt8((bit + k) & 7) & 1) << k }
            bit += count
            return value
        }
        let accuracy = try take(4) + 5
        guard accuracy <= largest else { throw Damaged() }
        var left = 1 << accuracy, counts: [Int] = []
        while left > 0 {
            guard counts.count < symbols else { throw Damaged() }
            let width = Int.bitWidth - (left + 1).leadingZeroBitCount
            var value = try take(width)
            let low = 1 << (width - 1) - 1, threshold = 1 << width - 1 - (left + 1)
            if value & low < threshold {
                bit -= 1
                value &= low
            } else if value > low {
                value -= threshold
            }
            counts.append(value - 1)
            left -= abs(value - 1)
            if value == 1 {
                var zeros = 3
                while zeros == 3 {
                    zeros = try take(2)
                    counts.append(contentsOf: repeatElement(0, count: zeros))
                }
            }
        }
        guard left == 0, counts.count <= symbols else { throw Damaged() }
        at = (bit + 7) / 8
        guard at <= data.count else { throw Damaged() }
        return try States(counts, accuracy: accuracy)
    }

    // MARK: Sequences

    private mutating func readSequences(_ block: Bytes, _ start: Int, _ literals: Bytes) throws {
        var i = start
        func byte() throws -> Int {
            guard i < block.count else { throw Damaged() }
            defer { i += 1 }
            return Int(block[i])
        }
        var count = try byte()
        if count == 255 { count = try byte() + byte() << 8 + 0x7f00 } else if count > 127 { count = try (count - 128) << 8 + byte() }
        guard count > 0 else {
            try put(literals)
            return
        }
        let modes = try byte()
        for (k, (standard, largest, symbols)) in [(Self.literals, 9, 36), (Self.offsets, 8, 32), (Self.matches, 9, 53)].enumerated() {
            switch modes >> (6 - 2 * k) & 3 {
            case 0: tables[k] = standard
            case 1:
                let symbol = try byte()
                guard symbol < symbols else { throw Damaged() }
                tables[k] = States(always: UInt8(symbol))
            case 2: tables[k] = try Self.readStates(block, &i, largest: largest, symbols: symbols)
            default: break
            }
        }
        guard let lengths = tables[0], let distances = tables[1], let matches = tables[2] else { throw Damaged() }
        var stream = try Backwards(Bytes(rebasing: block[i...]))
        var length = stream.take(lengths.accuracy), distance = stream.take(distances.accuracy), match = stream.take(matches.accuracy)
        var used = 0
        let target = output.baseAddress!, literalLengths = Self.literalLengths, matchLengths = Self.matchLengths
        for k in 0..<count {
            let a = lengths.entries[length], b = distances.entries[distance], c = matches.entries[match]
            let value = 1 << Int(b.symbol) + stream.take(Int(b.symbol))
            let copied = matchLengths[Int(c.symbol)].base + stream.take(matchLengths[Int(c.symbol)].bits)
            let plain = literalLengths[Int(a.symbol)].base + stream.take(literalLengths[Int(a.symbol)].bits)
            if k < count - 1 {
                length = Int(a.base) + stream.take(Int(a.bits))
                match = Int(c.base) + stream.take(Int(c.bits))
                distance = Int(b.base) + stream.take(Int(b.bits))
            }

            var offset = value - 3
            if value > 3 { recent = (offset, recent.0, recent.1) } else {
                // One of the last three
                switch value + (plain == 0 ? 1 : 0) {
                case 1: offset = recent.0
                case 2:
                    offset = recent.1
                    recent = (offset, recent.0, recent.2)
                case 3:
                    offset = recent.2
                    recent = (offset, recent.0, recent.1)
                default:
                    offset = recent.0 - 1
                    recent = (offset, recent.0, recent.1)
                }
            }
            guard stream.left >= 0, plain <= literals.count - used, plain + copied <= output.count - done,
                  offset > 0, offset <= done + plain - frameStart else { throw Damaged() }
            if plain > 0 { memcpy(target + done, literals.baseAddress! + used, plain) }
            used += plain
            done += plain
            repeatBytes(target + done, offset: offset, count: copied)
            done += copied
        }
        guard stream.left == 0 else { throw Damaged() }
        try put(Bytes(rebasing: literals[used...]))
    }
}
