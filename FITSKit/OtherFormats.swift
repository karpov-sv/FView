import Foundation
import zlib

/// The tables of a file that is not a FITS one, or of a folder. Nil if it is to be opened as FITS.
func readOtherFormat(_ url: URL) throws -> [NewTable]? {
    if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { return [try readFolder(url)] }
    var type = url.pathExtension.lowercased(), name = url.deletingPathExtension()
    let isCompressed = type == "gz"
    if isCompressed {
        type = name.pathExtension.lowercased()
        name.deletePathExtension()
    }
    let isText = ["csv", "tsv", "tab", "txt", "dat", "cat", "asc", "ascii", "ecsv"].contains(type)
    let isAvro = type == "avro", isParquet = ["parquet", "parq", "pq"].contains(type)
    guard isText || isParquet || isAvro || ["vot", "votable", "xml"].contains(type) else { return nil }

    var data = try Data(contentsOf: url, options: .alwaysMapped)
    if isCompressed { data = try decompressed(data) }
    if data.starts(with: Data("SIMPLE  =".utf8)) { return nil }
    if data.starts(with: Data("PAR1".utf8)) {
        return [try data.withUnsafeBytes { try Parquet.read($0.bindMemory(to: UInt8.self), name: name.lastPathComponent) }]
    }
    if data.starts(with: Data("Obj\u{1}".utf8)) {
        return [try data.withUnsafeBytes { try Avro.read($0.bindMemory(to: UInt8.self), name: name.lastPathComponent) }]
    }
    if isAvro { throw FITSError("This is not an Avro file with its schema") }
    // Of UTF-16, and then of UTF-8
    if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]), let text = String(data: data, encoding: .utf16) { data = Data(text.utf8) }
    if data.starts(with: [0xef, 0xbb, 0xbf]) { data = data.dropFirst(3) }

    // Numbers are read up to what follows them, which is to be there at the end of the file too
    var bytes = [UInt8](data)
    bytes.append(0)
    let isXML = data.prefix(4000).range(of: Data("VOTABLE".utf8)) != nil && data.first { !isSpace($0) } == UInt8(ascii: "<")
    return try bytes.withUnsafeBufferPointer { bytes in
        let content = Bytes(rebasing: bytes.dropLast())
        if isXML { return try VOTable.read(content) }
        guard isText else { throw FITSError(isParquet ? "This is not a Parquet file" : "This is not a VOTable") }
        return [try TextTable.read(content, name: name.lastPathComponent, type: type)]
    }
}

/// What is in a file of gzip, which may have several parts one after another.
///
/// - Parameter isBare: Whether there is nothing around the compressed data.
func decompressed(_ data: Data, atMost limit: Int = .max, isBare: Bool = false) throws -> Data {
    let damaged = FITSError("The compressed file is damaged")
    var stream = z_stream(), result = Data(), buffer = [UInt8](repeating: 0, count: 1 << 20)
    // The number is for the format of gzip and the largest window
    guard inflateInit2_(&stream, isBare ? -MAX_WBITS : 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw damaged }
    defer { inflateEnd(&stream) }
    try data.withUnsafeBytes { raw in
        let bytes = raw.bindMemory(to: UInt8.self)
        var start = 0
        while start < bytes.count {
            // It counts no further than to four gigabytes
            let piece = min(bytes.count - start, 1 << 30)
            stream.next_in = UnsafeMutablePointer(mutating: bytes.baseAddress! + start)
            stream.avail_in = uInt(piece)
            var status = Z_OK
            repeat {
                status = buffer.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else { throw damaged }
                result.append(contentsOf: buffer[..<(buffer.count - Int(stream.avail_out))])
                guard result.count <= limit else { throw FITSError("The compressed data are too large") }
            } while status == Z_OK && (stream.avail_in > 0 || stream.avail_out == 0)
            start += piece - Int(stream.avail_in)
            if status == Z_STREAM_END {
                // Zeros may follow the last part
                guard !isBare, start < bytes.count, bytes[start] == 0x1f else { return }
                inflateReset(&stream)
            }
        }
        // It ended in the middle of a part
        throw damaged
    }
    return result
}
