//
//  DebPackageExtractor.swift
//  SideCove
//
//  Created by Berton Yang on 12/28/26.
//

import Compression
import Darwin
import Foundation

// MARK: - Extracted .deb Artifact Models

nonisolated struct ExtractedDebDylib: Sendable {
    let url: URL
    let fileName: String
    /// True when the dylib was located under a MobileSubstrate / TweakInject `DynamicLibraries` folder
    /// and should always be injected into the app's main executable.
    let isPrimaryTweak: Bool
    /// Additional symlink filenames pointing to this dylib (e.g. `libfoo.dylib` -> `libfoo.1.dylib`)
    /// so load-command rewriting resolves either name.
    let aliasFileNames: [String]
}

nonisolated struct ExtractedDebContents: Sendable {
    let packageName: String
    let extractionDirectory: URL
    let dylibs: [ExtractedDebDylib]
    let frameworks: [URL]
    let resourceBundles: [URL]

    var hasInjectableBinaries: Bool {
        !dylibs.isEmpty || !frameworks.isEmpty
    }
}

nonisolated enum DebExtractionError: LocalizedError, Sendable {
    case invalidArchive(String)
    case missingDataArchive(String)
    case unsupportedCompression(String)
    case decompressionFailed(String)
    case invalidTarArchive(String)
    case noInjectableContent(String)

    var errorDescription: String? {
        switch self {
        case .invalidArchive(let detail):
            return "Invalid .deb package: \(detail)"
        case .missingDataArchive(let name):
            return "'\(name)' does not contain a data.tar payload."
        case .unsupportedCompression(let codec):
            return "Unsupported .deb compression format: \(codec)"
        case .decompressionFailed(let detail):
            return "Failed to decompress .deb payload: \(detail)"
        case .invalidTarArchive(let detail):
            return "Failed to unpack .deb tar archive: \(detail)"
        case .noInjectableContent(let name):
            return "No injectable .dylib or .framework binaries were found inside '\(name)'."
        }
    }
}

// MARK: - .deb Package Unpacker (ar + gz / xz / bz2 / lzma / zst + tar)

nonisolated enum DebPackageExtractor {
    private static let arMagic = Data("!<arch>\n".utf8)
    private static let maxDecompressedBytes = 512 * 1024 * 1024 // 512 MB safety cap

    /// Unpacks a Debian `.deb` tweak package into `destinationDirectory` and discovers all injectable
    /// `.dylib` binaries, `.framework` bundles, and resource `.bundle` directories.
    static func extract(debURL: URL, to destinationDirectory: URL) throws -> ExtractedDebContents {
        let debName = debURL.lastPathComponent
        let debData = try Data(contentsOf: debURL, options: .mappedIfSafe)

        let members = try parseArArchive(debData, fileName: debName)
        guard let dataMember = members.first(where: {
            $0.name == "data.tar" || $0.name.hasPrefix("data.tar.")
        }) else {
            throw DebExtractionError.missingDataArchive(debName)
        }

        let tarData = try decompressDataArchive(name: dataMember.name, payload: dataMember.data)

        let fm = FileManager.default
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        try extractTarArchive(tarData, to: destinationDirectory)

        let discovered = discoverArtifacts(in: destinationDirectory)
        guard !discovered.dylibs.isEmpty || !discovered.frameworks.isEmpty else {
            throw DebExtractionError.noInjectableContent(debName)
        }

        return ExtractedDebContents(
            packageName: debURL.deletingPathExtension().lastPathComponent,
            extractionDirectory: destinationDirectory,
            dylibs: discovered.dylibs,
            frameworks: discovered.frameworks,
            resourceBundles: discovered.resourceBundles
        )
    }

    // MARK: - Unix `ar` Archive Parser

    private struct ArMember {
        let name: String
        let data: Data
    }

    private static func parseArArchive(_ data: Data, fileName: String) throws -> [ArMember] {
        guard data.count >= 8, data.prefix(8) == arMagic else {
            throw DebExtractionError.invalidArchive("'\(fileName)' is missing the Debian ar header.")
        }

        var members: [ArMember] = []
        var gnuStringTable: Data?
        var offset = 8

        while offset + 60 <= data.count {
            if offset % 2 != 0 {
                offset += 1
                if offset + 60 > data.count { break }
            }

            let headerStart = offset
            guard data[headerStart + 58] == 0x60, data[headerStart + 59] == 0x0A else {
                throw DebExtractionError.invalidArchive("Corrupt ar member header in '\(fileName)'.")
            }

            let rawName = String(
                decoding: data[headerStart ..< headerStart + 16],
                as: UTF8.self
            ).trimmingCharacters(in: .whitespaces)

            let sizeString = String(
                decoding: data[headerStart + 48 ..< headerStart + 58],
                as: UTF8.self
            ).trimmingCharacters(in: .whitespaces)

            guard let memberSize = Int(sizeString), memberSize >= 0 else {
                throw DebExtractionError.invalidArchive("Invalid ar member size in '\(fileName)'.")
            }

            let payloadStart = headerStart + 60
            let payloadEnd = payloadStart + memberSize
            guard payloadEnd <= data.count else {
                throw DebExtractionError.invalidArchive("Truncated ar member '\(rawName)' in '\(fileName)'.")
            }

            let resolvedName: String
            let memberData: Data

            if rawName.hasPrefix("#1/"), let extLen = Int(rawName.dropFirst(3)), extLen >= 0, extLen <= memberSize {
                // BSD ar extended filename format
                let nameBytes = data[payloadStart ..< payloadStart + extLen]
                resolvedName = String(decoding: nameBytes, as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                memberData = Data(data[(payloadStart + extLen) ..< payloadEnd])
            } else if rawName == "//" {
                // GNU ar extended filename table
                gnuStringTable = Data(data[payloadStart ..< payloadEnd])
                offset = payloadEnd
                continue
            } else if rawName.hasPrefix("/"),
                      rawName.count > 1,
                      let tableOffset = Int(rawName.dropFirst()),
                      let table = gnuStringTable,
                      tableOffset < table.count {
                let slice = table[table.index(table.startIndex, offsetBy: tableOffset)...]
                let endIdx = slice.firstIndex(where: { $0 == 0x2F || $0 == 0x0A }) ?? slice.endIndex
                resolvedName = String(decoding: slice[..<endIdx], as: UTF8.self)
                memberData = Data(data[payloadStart ..< payloadEnd])
            } else {
                resolvedName = rawName.hasSuffix("/") ? String(rawName.dropLast()) : rawName
                memberData = Data(data[payloadStart ..< payloadEnd])
            }

            members.append(ArMember(name: resolvedName, data: memberData))
            offset = payloadEnd
        }

        return members
    }

    // MARK: - Compression Dispatch

    private static func decompressDataArchive(name: String, payload: Data) throws -> Data {
        let lower = name.lowercased()
        let bytes = Array(payload.prefix(8))

        if lower == "data.tar" {
            return payload
        }
        if lower.hasSuffix(".gz") || (bytes.count >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B) {
            return try decompressGzip(payload)
        }
        if lower.hasSuffix(".xz") || (bytes.count >= 6 && bytes[0] == 0xFD && bytes[1] == 0x37 && bytes[2] == 0x7A && bytes[3] == 0x58 && bytes[4] == 0x5A && bytes[5] == 0x00) {
            return try decompressXZ(payload)
        }
        if lower.hasSuffix(".zst") || (bytes.count >= 4 && bytes[0] == 0x28 && bytes[1] == 0xB5 && bytes[2] == 0x2F && bytes[3] == 0xFD) {
            return try ZstdDecoder.decompress(payload, maxOutputBytes: maxDecompressedBytes)
        }
        if lower.hasSuffix(".bz2") || (bytes.count >= 3 && bytes[0] == 0x42 && bytes[1] == 0x5A && bytes[2] == 0x68) {
            return try decompressBzip2(payload)
        }
        if lower.hasSuffix(".lzma") {
            return try decompressLZMAAlone(payload)
        }

        throw DebExtractionError.unsupportedCompression(name)
    }

    // MARK: - Gzip (RFC 1952 + Apple Compression ZLIB)

    private static func decompressGzip(_ input: Data) throws -> Data {
        guard input.count >= 18 else {
            throw DebExtractionError.decompressionFailed("Gzip stream is too short.")
        }

        var output = Data()
        try input.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
                throw DebExtractionError.decompressionFailed("Unreadable gzip buffer.")
            }
            let totalCount = rawBuf.count
            var pos = 0

            while pos < totalCount {
                guard pos + 10 <= totalCount,
                      base[pos] == 0x1F,
                      base[pos + 1] == 0x8B,
                      base[pos + 2] == 0x08 else {
                    if !output.isEmpty { break }
                    throw DebExtractionError.decompressionFailed("Invalid gzip header.")
                }

                let flags = base[pos + 3]
                pos += 10

                // FEXTRA
                if (flags & 0x04) != 0 {
                    guard pos + 2 <= totalCount else {
                        throw DebExtractionError.decompressionFailed("Truncated gzip FEXTRA header.")
                    }
                    let extraLen = Int(base[pos]) | (Int(base[pos + 1]) << 8)
                    pos += 2 + extraLen
                    guard pos <= totalCount else {
                        throw DebExtractionError.decompressionFailed("Truncated gzip FEXTRA data.")
                    }
                }
                // FNAME
                if (flags & 0x08) != 0 {
                    while pos < totalCount && base[pos] != 0 { pos += 1 }
                    guard pos < totalCount else {
                        throw DebExtractionError.decompressionFailed("Unterminated gzip FNAME.")
                    }
                    pos += 1
                }
                // FCOMMENT
                if (flags & 0x10) != 0 {
                    while pos < totalCount && base[pos] != 0 { pos += 1 }
                    guard pos < totalCount else {
                        throw DebExtractionError.decompressionFailed("Unterminated gzip FCOMMENT.")
                    }
                    pos += 1
                }
                // FHCRC
                if (flags & 0x02) != 0 {
                    pos += 2
                    guard pos <= totalCount else {
                        throw DebExtractionError.decompressionFailed("Truncated gzip FHCRC.")
                    }
                }

                let remaining = totalCount - pos
                let (chunk, consumed) = try streamDecompress(
                    srcPtr: base.advanced(by: pos),
                    srcSize: remaining,
                    algorithm: COMPRESSION_ZLIB,
                    maxBytes: maxDecompressedBytes - output.count
                )
                output.append(chunk)
                pos += consumed + 8 // Skip 8-byte gzip CRC32 + ISIZE trailer

                // Stop unless another concatenated gzip member follows
                if pos + 2 > totalCount || base[pos] != 0x1F || base[pos + 1] != 0x8B {
                    break
                }
            }
        }

        return output
    }

    // MARK: - XZ (Apple Compression LZMA / XZ container)

    private static func decompressXZ(_ input: Data) throws -> Data {
        var output = Data()
        try input.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
                throw DebExtractionError.decompressionFailed("Unreadable XZ buffer.")
            }
            let totalCount = rawBuf.count
            var pos = 0

            while pos < totalCount {
                let (chunk, consumed) = try streamDecompress(
                    srcPtr: base.advanced(by: pos),
                    srcSize: totalCount - pos,
                    algorithm: COMPRESSION_LZMA,
                    maxBytes: maxDecompressedBytes - output.count
                )
                output.append(chunk)
                pos += consumed

                // Skip 4-byte aligned zero stream padding between concatenated XZ streams
                while pos < totalCount && base[pos] == 0 {
                    pos += 1
                }
                if pos + 6 > totalCount
                    || base[pos] != 0xFD
                    || base[pos + 1] != 0x37
                    || base[pos + 2] != 0x7A
                    || base[pos + 3] != 0x58
                    || base[pos + 4] != 0x5A
                    || base[pos + 5] != 0x00 {
                    break
                }
            }
        }
        return output
    }

    private static func streamDecompress(
        srcPtr: UnsafePointer<UInt8>,
        srcSize: Int,
        algorithm: compression_algorithm,
        maxBytes: Int
    ) throws -> (data: Data, consumed: Int) {
        let dummyDst = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummyDst.deallocate() }

        var stream = compression_stream(
            dst_ptr: dummyDst,
            dst_size: 0,
            src_ptr: srcPtr,
            src_size: srcSize,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, algorithm)
        guard initStatus != COMPRESSION_STATUS_ERROR else {
            throw DebExtractionError.decompressionFailed("Could not initialize decompression stream.")
        }
        defer { compression_stream_destroy(&stream) }

        stream.src_ptr = srcPtr
        stream.src_size = srcSize

        let bufferSize = 64 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { dstBuffer.deallocate() }

        var result = Data()
        while true {
            stream.dst_ptr = dstBuffer
            stream.dst_size = bufferSize

            let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let produced = bufferSize - stream.dst_size
            if produced > 0 {
                guard result.count + produced <= maxBytes else {
                    throw DebExtractionError.decompressionFailed("Decompressed archive exceeds safety limit.")
                }
                result.append(dstBuffer, count: produced)
            }

            switch status {
            case COMPRESSION_STATUS_OK:
                if produced == 0 && stream.src_size == 0 {
                    throw DebExtractionError.decompressionFailed("Unexpected end of compressed stream.")
                }
            case COMPRESSION_STATUS_END:
                let consumed = srcSize - stream.src_size
                return (result, consumed)
            default:
                throw DebExtractionError.decompressionFailed("Stream decoding failed with error status.")
            }
        }
    }

    // MARK: - Bzip2 (System /usr/lib/libbz2.1.0.dylib via dlopen)

    private typealias BZDecompressInitFn = @convention(c) (UnsafeMutableRawPointer, Int32, Int32) -> Int32
    private typealias BZDecompressFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias BZDecompressEndFn = @convention(c) (UnsafeMutableRawPointer) -> Int32

    private static func decompressBzip2(_ input: Data) throws -> Data {
        guard let handle = dlopen("/usr/lib/libbz2.1.0.dylib", RTLD_LAZY) else {
            throw DebExtractionError.unsupportedCompression("bzip2 (libbz2 unavailable on this system)")
        }
        guard let initSym = dlsym(handle, "BZ2_bzDecompressInit"),
              let decSym = dlsym(handle, "BZ2_bzDecompress"),
              let endSym = dlsym(handle, "BZ2_bzDecompressEnd") else {
            throw DebExtractionError.unsupportedCompression("bzip2 symbols unavailable")
        }

        let bzInit = unsafeBitCast(initSym, to: BZDecompressInitFn.self)
        let bzDecompress = unsafeBitCast(decSym, to: BZDecompressFn.self)
        let bzEnd = unsafeBitCast(endSym, to: BZDecompressEndFn.self)

        // Exact 64-bit Darwin C ABI layout for bz_stream (80 bytes):
        // 0: next_in (ptr), 8: avail_in (u32), 24: next_out (ptr), 32: avail_out (u32)
        let streamBuf = UnsafeMutableRawPointer.allocate(byteCount: 96, alignment: 8)
        streamBuf.initializeMemory(as: UInt8.self, repeating: 0, count: 96)
        defer { streamBuf.deallocate() }

        guard bzInit(streamBuf, 0, 0) == 0 else {
            throw DebExtractionError.decompressionFailed("BZ2_bzDecompressInit failed.")
        }
        defer { _ = bzEnd(streamBuf) }

        var output = Data()
        let chunkSize = 64 * 1024
        let outBuffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 8)
        defer { outBuffer.deallocate() }

        var mutableInput = input
        try mutableInput.withUnsafeMutableBytes { rawBuf in
            guard let inBase = rawBuf.baseAddress else {
                throw DebExtractionError.decompressionFailed("Unreadable bzip2 buffer.")
            }
            streamBuf.storeBytes(of: inBase, toByteOffset: 0, as: UnsafeMutableRawPointer.self)
            streamBuf.storeBytes(of: UInt32(rawBuf.count), toByteOffset: 8, as: UInt32.self)

            while true {
                streamBuf.storeBytes(of: outBuffer, toByteOffset: 24, as: UnsafeMutableRawPointer.self)
                streamBuf.storeBytes(of: UInt32(chunkSize), toByteOffset: 32, as: UInt32.self)

                let ret = bzDecompress(streamBuf)
                let availOut = Int(streamBuf.load(fromByteOffset: 32, as: UInt32.self))
                let availIn = Int(streamBuf.load(fromByteOffset: 8, as: UInt32.self))
                let produced = chunkSize - availOut
                if produced > 0 {
                    guard output.count + produced <= maxDecompressedBytes else {
                        throw DebExtractionError.decompressionFailed("Decompressed bzip2 archive exceeds safety limit.")
                    }
                    output.append(outBuffer.assumingMemoryBound(to: UInt8.self), count: produced)
                }

                if ret == 4 { // BZ_STREAM_END
                    break
                }
                if ret != 0 { // BZ_OK
                    throw DebExtractionError.decompressionFailed("bzip2 decode failed with code \(ret).")
                }
                if produced == 0 && availIn == 0 {
                    throw DebExtractionError.decompressionFailed("Truncated bzip2 stream.")
                }
            }
        }

        return output
    }

    // MARK: - Legacy LZMA-Alone (System /usr/lib/liblzma.5.dylib via dlopen)

    private typealias LZMAAloneDecoderFn = @convention(c) (UnsafeMutableRawPointer, UInt64) -> UInt32
    private typealias LZMACodeFn = @convention(c) (UnsafeMutableRawPointer, UInt32) -> UInt32
    private typealias LZMAEndFn = @convention(c) (UnsafeMutableRawPointer) -> Void

    private static func decompressLZMAAlone(_ input: Data) throws -> Data {
        guard let handle = dlopen("/usr/lib/liblzma.5.dylib", RTLD_LAZY) else {
            throw DebExtractionError.unsupportedCompression("lzma (liblzma unavailable on this system)")
        }
        guard let initSym = dlsym(handle, "lzma_alone_decoder"),
              let codeSym = dlsym(handle, "lzma_code"),
              let endSym = dlsym(handle, "lzma_end") else {
            throw DebExtractionError.unsupportedCompression("liblzma symbols unavailable")
        }

        let lzmaInit = unsafeBitCast(initSym, to: LZMAAloneDecoderFn.self)
        let lzmaCode = unsafeBitCast(codeSym, to: LZMACodeFn.self)
        let lzmaEnd = unsafeBitCast(endSym, to: LZMAEndFn.self)

        // Exact 64-bit Darwin C ABI layout for lzma_stream (136 bytes):
        // 0: next_in (ptr), 8: avail_in (size_t), 24: next_out (ptr), 32: avail_out (size_t)
        let streamBuf = UnsafeMutableRawPointer.allocate(byteCount: 160, alignment: 8)
        streamBuf.initializeMemory(as: UInt8.self, repeating: 0, count: 160)
        defer { streamBuf.deallocate() }

        let memLimit: UInt64 = 256 * 1024 * 1024
        guard lzmaInit(streamBuf, memLimit) == 0 else {
            throw DebExtractionError.decompressionFailed("lzma_alone_decoder initialization failed.")
        }
        defer { lzmaEnd(streamBuf) }

        var output = Data()
        let chunkSize = 64 * 1024
        let outBuffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 8)
        defer { outBuffer.deallocate() }

        try input.withUnsafeBytes { rawBuf in
            guard let inBase = rawBuf.baseAddress else {
                throw DebExtractionError.decompressionFailed("Unreadable LZMA buffer.")
            }
            streamBuf.storeBytes(of: inBase, toByteOffset: 0, as: UnsafeRawPointer.self)
            streamBuf.storeBytes(of: rawBuf.count, toByteOffset: 8, as: Int.self)

            while true {
                streamBuf.storeBytes(of: outBuffer, toByteOffset: 24, as: UnsafeMutableRawPointer.self)
                streamBuf.storeBytes(of: chunkSize, toByteOffset: 32, as: Int.self)

                let currentAvailIn = streamBuf.load(fromByteOffset: 8, as: Int.self)
                let action: UInt32 = currentAvailIn == 0 ? 3 : 0 // LZMA_FINISH : LZMA_RUN
                let ret = lzmaCode(streamBuf, action)
                let availOut = streamBuf.load(fromByteOffset: 32, as: Int.self)
                let availIn = streamBuf.load(fromByteOffset: 8, as: Int.self)
                let produced = chunkSize - availOut
                if produced > 0 {
                    guard output.count + produced <= maxDecompressedBytes else {
                        throw DebExtractionError.decompressionFailed("Decompressed LZMA archive exceeds safety limit.")
                    }
                    output.append(outBuffer.assumingMemoryBound(to: UInt8.self), count: produced)
                }

                if ret == 1 { // LZMA_STREAM_END
                    break
                }
                if ret != 0 { // LZMA_OK
                    throw DebExtractionError.decompressionFailed("LZMA decode failed with code \(ret).")
                }
                if produced == 0 && availIn == 0 {
                    break
                }
            }
        }

        return output
    }

    // MARK: - POSIX USTAR / GNU / PAX Tar Extractor

    private static func extractTarArchive(_ data: Data, to destinationRoot: URL) throws {
        let fm = FileManager.default
        let rootCanonical = destinationRoot.standardizedFileURL.path

        let base = data.startIndex
        var offset = 0
        var pendingLongName: String?
        var pendingLongLinkName: String?
        var pendingPaxPath: String?
        var pendingPaxLinkPath: String?
        var pendingPaxSize: Int?

        while offset + 512 <= data.count {
            let header = data[(base + offset) ..< (base + offset + 512)]
            offset += 512

            // Two consecutive zero blocks mark end of archive
            if header.allSatisfy({ $0 == 0 }) {
                break
            }

            let typeFlag = header[header.startIndex + 156]
            let headerSize = try parseTarSize(header, offset: 124, length: 12)
            let entrySize = pendingPaxSize ?? headerSize
            pendingPaxSize = nil

            guard entrySize >= 0, offset + entrySize <= data.count else {
                throw DebExtractionError.invalidTarArchive("Truncated entry payload in tar archive.")
            }

            let payload = data[(base + offset) ..< (base + offset + entrySize)]
            let paddedSize = ((entrySize + 511) / 512) * 512
            offset += paddedSize

            // Handle GNU / PAX metadata records
            switch typeFlag {
            case UInt8(ascii: "L"): // GNU LongLink filename
                pendingLongName = parseCString(payload)
                continue
            case UInt8(ascii: "K"): // GNU LongLink symlink target
                pendingLongLinkName = parseCString(payload)
                continue
            case UInt8(ascii: "x"): // PAX extended header for next entry
                let pax = parsePaxHeaders(payload)
                pendingPaxPath = pax["path"]
                pendingPaxLinkPath = pax["linkpath"]
                if let sizeStr = pax["size"], let parsed = Int(sizeStr) {
                    pendingPaxSize = parsed
                }
                continue
            case UInt8(ascii: "g"): // PAX global extended header
                continue
            default:
                break
            }

            let rawName = parseCString(header[header.startIndex ..< header.startIndex + 100])
            let rawPrefix = parseCString(header[header.startIndex + 345 ..< header.startIndex + 500])
            let rawLink = parseCString(header[header.startIndex + 157 ..< header.startIndex + 257])

            let fullName: String
            if let paxPath = pendingPaxPath {
                fullName = paxPath
            } else if let longName = pendingLongName {
                fullName = longName
            } else if !rawPrefix.isEmpty {
                fullName = "\(rawPrefix)/\(rawName)"
            } else {
                fullName = rawName
            }

            let linkTarget = pendingPaxLinkPath ?? pendingLongLinkName ?? rawLink
            pendingLongName = nil
            pendingLongLinkName = nil
            pendingPaxPath = nil
            pendingPaxLinkPath = nil

            guard let safeRelativePath = sanitizeTarPath(fullName), !safeRelativePath.isEmpty else {
                continue
            }

            let destURL = destinationRoot.appendingPathComponent(safeRelativePath).standardizedFileURL
            guard destURL.path == rootCanonical || destURL.path.hasPrefix(rootCanonical + "/") else {
                continue
            }

            let parentDir = destURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: parentDir.path) {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }

            switch typeFlag {
            case UInt8(ascii: "5"): // Directory
                try fm.createDirectory(at: destURL, withIntermediateDirectories: true)

            case UInt8(ascii: "0"), 0: // Regular file
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try Data(payload).write(to: destURL, options: .atomic)

            case UInt8(ascii: "2"): // Symbolic link
                guard !linkTarget.isEmpty else { continue }
                if (try? fm.attributesOfItem(atPath: destURL.path)) != nil {
                    try? fm.removeItem(at: destURL)
                }
                try? fm.createSymbolicLink(atPath: destURL.path, withDestinationPath: linkTarget)

            case UInt8(ascii: "1"): // Hard link
                if let safeTarget = sanitizeTarPath(linkTarget), !safeTarget.isEmpty {
                    let targetURL = destinationRoot.appendingPathComponent(safeTarget).standardizedFileURL
                    if fm.fileExists(atPath: targetURL.path) {
                        if fm.fileExists(atPath: destURL.path) {
                            try? fm.removeItem(at: destURL)
                        }
                        try? fm.copyItem(at: targetURL, to: destURL)
                    }
                }

            default:
                break
            }
        }
    }

    private static func parseTarSize(_ header: Data.SubSequence, offset: Int, length: Int) throws -> Int {
        let start = header.startIndex + offset
        let slice = header[start ..< start + length]
        guard let first = slice.first else { return 0 }

        // GNU base-256 binary size encoding
        if (first & 0x80) != 0 {
            var value: UInt64 = UInt64(first & 0x7F)
            for byte in slice.dropFirst() {
                value = (value << 8) | UInt64(byte)
            }
            guard value <= UInt64(Int.max) else {
                throw DebExtractionError.invalidTarArchive("Tar entry size overflow.")
            }
            return Int(value)
        }

        let str = parseCString(slice).trimmingCharacters(in: .whitespaces)
        if str.isEmpty { return 0 }
        guard let size = Int(str, radix: 8) else {
            throw DebExtractionError.invalidTarArchive("Invalid octal tar size '\(str)'.")
        }
        return size
    }

    private static func parseCString(_ bytes: Data.SubSequence) -> String {
        let end = bytes.firstIndex(of: 0) ?? bytes.endIndex
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    private static func parsePaxHeaders(_ payload: Data.SubSequence) -> [String: String] {
        var result: [String: String] = [:]
        var idx = payload.startIndex
        while idx < payload.endIndex {
            guard let spaceIdx = payload[idx...].firstIndex(of: UInt8(ascii: " ")) else { break }
            let lenStr = String(decoding: payload[idx ..< spaceIdx], as: UTF8.self)
            guard let recordLen = Int(lenStr), recordLen > 0 else { break }
            let recordEnd = payload.index(idx, offsetBy: recordLen, limitedBy: payload.endIndex) ?? payload.endIndex
            let bodyStart = payload.index(after: spaceIdx)
            if bodyStart < recordEnd {
                var body = String(decoding: payload[bodyStart ..< recordEnd], as: UTF8.self)
                if body.hasSuffix("\n") { body.removeLast() }
                if let eqIdx = body.firstIndex(of: "=") {
                    let key = String(body[..<eqIdx])
                    let value = String(body[body.index(after: eqIdx)...])
                    result[key] = value
                }
            }
            idx = recordEnd
        }
        return result
    }

    private static func sanitizeTarPath(_ raw: String) -> String? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix("./") {
            cleaned.removeFirst(2)
        }
        while cleaned.hasPrefix("/") {
            cleaned.removeFirst()
        }
        let components = cleaned.split(separator: "/").map(String.init)
        if components.contains("..") {
            return nil
        }
        return components.filter { !$0.isEmpty && $0 != "." }.joined(separator: "/")
    }

    // MARK: - Artifact Discovery Inside Extracted .deb

    private static func discoverArtifacts(
        in rootURL: URL
    ) -> (dylibs: [ExtractedDebDylib], frameworks: [URL], resourceBundles: [URL]) {
        let fm = FileManager.default
        let rootPath = rootURL.standardizedFileURL.path

        var frameworks: [URL] = []
        var resourceBundles: [URL] = []
        var dylibCandidates: [(url: URL, resolvedURL: URL, isPrimary: Bool, relativePath: String)] = []

        func isInsideExcludedFolder(_ relativePath: String) -> Bool {
            let lower = relativePath.lowercased()
            return lower.contains("/preferencebundles/")
                || lower.hasPrefix("preferencebundles/")
                || lower.contains("/preferenceloader/")
                || lower.hasPrefix("preferenceloader/")
                || lower.contains("/controlcenter/")
                || lower.contains("/flipswitch/")
                || lower.contains("/mobilesubstrate/dynamiclibraries/") == false && lower.contains("/ccsupport/")
        }

        func scan(directory: URL) {
            guard let items = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let relPath: String
                let itemStdPath = item.standardizedFileURL.path
                if itemStdPath.hasPrefix(rootPath + "/") {
                    relPath = String(itemStdPath.dropFirst(rootPath.count + 1))
                } else {
                    relPath = item.lastPathComponent
                }

                if isInsideExcludedFolder(relPath) {
                    continue
                }

                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                let isSymlink = values?.isSymbolicLink == true
                let isDir = values?.isDirectory == true
                let ext = item.pathExtension.lowercased()

                if ext == "framework" && isDir && !isSymlink {
                    if TweakInjectionEngine.resolveBinaryURL(for: item) != nil {
                        frameworks.append(item)
                    }
                    // Do not descend into .framework bundles for loose .dylibs
                    continue
                }

                if ext == "bundle" && isDir && !isSymlink {
                    // Only treat resource bundles (e.g., Application Support/*.bundle), skip empty/Mach-O-only pref bundles
                    resourceBundles.append(item)
                    continue
                }

                if ext == "dylib" {
                    let resolvedURL = resolveSymlinkWithinExtraction(item, rootURL: rootURL) ?? item
                    if fm.fileExists(atPath: resolvedURL.path),
                       isMachOBinary(at: resolvedURL) {
                        let lowerRel = relPath.lowercased()
                        let isPrimary = lowerRel.contains("dynamiclibraries/")
                            || lowerRel.contains("tweakinject/")
                        dylibCandidates.append((
                            url: item,
                            resolvedURL: resolvedURL,
                            isPrimary: isPrimary,
                            relativePath: relPath
                        ))
                    }
                    continue
                }

                if isDir && !isSymlink {
                    scan(directory: item)
                }
            }
        }

        scan(directory: rootURL)

        // Group dylibs by resolved real file so symlinks (e.g. libfoo.dylib -> libfoo.1.dylib)
        // don't produce duplicate copies in Frameworks/, while preserving alias names for load-path rewriting.
        var groupedByCanonical: [String: (url: URL, fileName: String, isPrimary: Bool, aliases: Set<String>)] = [:]
        var orderedKeys: [String] = []

        for candidate in dylibCandidates {
            let key = candidate.resolvedURL.standardizedFileURL.path
            if var existing = groupedByCanonical[key] {
                existing.isPrimary = existing.isPrimary || candidate.isPrimary
                if candidate.url.lastPathComponent != existing.fileName {
                    existing.aliases.insert(candidate.url.lastPathComponent)
                }
                // Prefer the unversioned / symlink name if it is shorter or in DynamicLibraries
                if candidate.isPrimary && candidate.url.lastPathComponent != existing.fileName {
                    existing.aliases.insert(existing.fileName)
                    existing.fileName = candidate.url.lastPathComponent
                }
                groupedByCanonical[key] = existing
            } else {
                var aliases = Set<String>()
                if candidate.resolvedURL.lastPathComponent != candidate.url.lastPathComponent {
                    aliases.insert(candidate.resolvedURL.lastPathComponent)
                }
                groupedByCanonical[key] = (
                    url: candidate.resolvedURL,
                    fileName: candidate.url.lastPathComponent,
                    isPrimary: candidate.isPrimary,
                    aliases: aliases
                )
                orderedKeys.append(key)
            }
        }

        let hasAnyPrimary = orderedKeys.contains { groupedByCanonical[$0]?.isPrimary == true }
        let dylibs: [ExtractedDebDylib] = orderedKeys.compactMap { key in
            guard let entry = groupedByCanonical[key] else { return nil }
            return ExtractedDebDylib(
                url: entry.url,
                fileName: entry.fileName,
                // If the .deb didn't use a DynamicLibraries/ folder (e.g. only usr/lib/*.dylib),
                // inject all discovered dylibs into the main executable.
                isPrimaryTweak: hasAnyPrimary ? entry.isPrimary : true,
                aliasFileNames: Array(entry.aliases).sorted()
            )
        }

        return (dylibs: dylibs, frameworks: frameworks, resourceBundles: resourceBundles)
    }

    private static func resolveSymlinkWithinExtraction(_ url: URL, rootURL: URL) -> URL? {
        let fm = FileManager.default
        let rootCanonical = rootURL.standardizedFileURL.path
        var current = url

        for _ in 0 ..< 16 {
            guard let target = try? fm.destinationOfSymbolicLink(atPath: current.path) else {
                return current
            }
            let next: URL
            if target.hasPrefix("/") {
                let trimmed = String(target.drop(while: { $0 == "/" }))
                next = rootURL.appendingPathComponent(trimmed).standardizedFileURL
            } else {
                next = current.deletingLastPathComponent().appendingPathComponent(target).standardizedFileURL
            }
            guard next.path == rootCanonical || next.path.hasPrefix(rootCanonical + "/") else {
                return nil
            }
            current = next
        }
        return nil
    }

    private static func isMachOBinary(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        let magic = header.withUnsafeBytes { $0.load(as: UInt32.self) }
        switch magic {
        case 0xFEEDFACE, 0xCEFAEDFE, // 32-bit Mach-O
             0xFEEDFACF, 0xCFFAEDFE, // 64-bit Mach-O
             0xCAFEBABE, 0xBEBAFECA, // Fat / Universal binary
             0xCAFEBABF, 0xBFBAFECA: // Fat 64-bit binary
            return true
        default:
            return false
        }
    }
}

// MARK: - Pure Swift RFC 8878 Zstandard Decoder (for data.tar.zst)

private nonisolated enum ZstdDecoder {
    private static let zstdMagic: UInt32 = 0xFD2F_B528
    private static let skippableMagicLow: UInt32 = 0x184D_2A50
    private static let skippableMagicHigh: UInt32 = 0x184D_2A5F

    // RFC 8878 §3.1.1.3.2.2 Predefined FSE distributions
    private static let defaultLLDist: [Int16] = [
        4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
        2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
        -1, -1, -1, -1
    ]
    private static let defaultMLDist: [Int16] = [
        1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
        1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
        1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1,
        -1, -1, -1, -1, -1
    ]
    private static let defaultOFDist: [Int16] = [
        1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
        1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1
    ]

    private static let llBase: [Int] = [
        0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
        16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256,
        512, 1024, 2048, 4096, 8192, 16384, 32768, 65536
    ]
    private static let llBits: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8,
        9, 10, 11, 12, 13, 14, 15, 16
    ]
    private static let mlBase: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
        19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34,
        35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131,
        259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539
    ]
    private static let mlBits: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7,
        8, 9, 10, 11, 12, 13, 14, 15, 16
    ]

    private struct FSEEntry {
        var symbol: UInt8
        var numBits: UInt8
        var baseline: UInt16
    }

    private struct FSETable {
        let accuracyLog: Int
        let entries: [FSEEntry]

        static func rle(symbol: UInt8) -> FSETable {
            FSETable(accuracyLog: 0, entries: [FSEEntry(symbol: symbol, numBits: 0, baseline: 0)])
        }

        static func build(probabilities: [Int16], accuracyLog: Int) throws -> FSETable {
            let tableSize = 1 << accuracyLog
            let tableMask = tableSize - 1
            let step = (tableSize >> 1) + (tableSize >> 3) + 3

            var entries = [FSEEntry](
                repeating: FSEEntry(symbol: 0, numBits: 0, baseline: 0),
                count: tableSize
            )
            var symbolNext = [Int](repeating: 0, count: probabilities.count)
            var highThreshold = tableSize - 1

            for (sym, prob) in probabilities.enumerated() {
                if prob == -1 {
                    guard highThreshold >= 0 else {
                        throw DebExtractionError.decompressionFailed("Invalid FSE distribution table.")
                    }
                    entries[highThreshold].symbol = UInt8(sym)
                    highThreshold -= 1
                    symbolNext[sym] = 1
                } else if prob > 0 {
                    symbolNext[sym] = Int(prob)
                }
            }

            var position = 0
            for (sym, prob) in probabilities.enumerated() where prob > 0 {
                for _ in 0 ..< Int(prob) {
                    entries[position].symbol = UInt8(sym)
                    position = (position + step) & tableMask
                    while position > highThreshold {
                        position = (position + step) & tableMask
                    }
                }
            }
            guard position == 0 else {
                throw DebExtractionError.decompressionFailed("FSE table distribution sum mismatch.")
            }

            for i in 0 ..< tableSize {
                let sym = Int(entries[i].symbol)
                let nextState = symbolNext[sym]
                symbolNext[sym] = nextState + 1
                let highBit = (Int.bitWidth - 1) - nextState.leadingZeroBitCount
                let nbBits = accuracyLog - highBit
                entries[i].numBits = UInt8(nbBits)
                entries[i].baseline = UInt16((nextState << nbBits) - tableSize)
            }

            return FSETable(accuracyLog: accuracyLog, entries: entries)
        }
    }

    private struct HuffmanEntry {
        var symbol: UInt8
        var numBits: UInt8
    }

    private struct HuffmanTable {
        let maxBits: Int
        let entries: [HuffmanEntry]

        static func build(weights: [UInt8]) throws -> HuffmanTable {
            var weightSum = 0
            var maxWeight = 0
            for w in weights where w > 0 {
                let wi = Int(w)
                guard wi <= 11 else {
                    throw DebExtractionError.decompressionFailed("Huffman weight exceeds maximum (11).")
                }
                weightSum += 1 << (wi - 1)
                if wi > maxWeight { maxWeight = wi }
            }
            guard weightSum > 0 else {
                throw DebExtractionError.decompressionFailed("Empty Huffman weight table.")
            }

            let logSum = (Int.bitWidth - 1) - weightSum.leadingZeroBitCount
            let maxBits = logSum + 1
            let totalWeight = 1 << maxBits
            let leftOver = totalWeight - weightSum
            guard leftOver > 0 && (leftOver & (leftOver - 1)) == 0 else {
                throw DebExtractionError.decompressionFailed("Invalid Huffman weight sum.")
            }
            let lastWeight = ((Int.bitWidth - 1) - leftOver.leadingZeroBitCount) + 1

            var allWeights = weights
            allWeights.append(UInt8(lastWeight))
            let actualMaxBits = max(maxBits, lastWeight)
            guard actualMaxBits <= 11 else {
                throw DebExtractionError.decompressionFailed("Huffman table maxBits exceeds 11.")
            }

            var rankCount = [Int](repeating: 0, count: actualMaxBits + 1)
            for w in allWeights where w > 0 {
                rankCount[Int(w)] += 1
            }

            let tableSize = 1 << actualMaxBits
            var entries = [HuffmanEntry](
                repeating: HuffmanEntry(symbol: 0, numBits: 0),
                count: tableSize
            )

            var rankIdx = [Int](repeating: 0, count: actualMaxBits + 1)
            var currentIdx = 0
            for w in 1 ... actualMaxBits {
                rankIdx[w] = currentIdx
                currentIdx += rankCount[w] * (1 << (w - 1))
            }
            guard currentIdx == tableSize else {
                throw DebExtractionError.decompressionFailed("Huffman table coverage mismatch.")
            }

            for (sym, w) in allWeights.enumerated() where w > 0 {
                let wi = Int(w)
                let numBits = UInt8(actualMaxBits + 1 - wi)
                let span = 1 << (wi - 1)
                let start = rankIdx[wi]
                rankIdx[wi] = start + span
                let entry = HuffmanEntry(symbol: UInt8(sym), numBits: numBits)
                for j in 0 ..< span {
                    entries[start + j] = entry
                }
            }

            return HuffmanTable(maxBits: actualMaxBits, entries: entries)
        }
    }

    /// Reads bits LSB-first moving forward (used for FSE distribution headers).
    private struct ForwardBitReader {
        let data: [UInt8]
        var bytePos: Int
        var bitOffset: Int = 0

        init(data: [UInt8], offset: Int) {
            self.data = data
            self.bytePos = offset
        }

        mutating func peek(_ count: Int) -> Int {
            guard count > 0 else { return 0 }
            var acc: UInt64 = 0
            var shift = 0
            var idx = bytePos
            while shift < count + bitOffset && idx < data.count {
                acc |= UInt64(data[idx]) << shift
                shift += 8
                idx += 1
            }
            return Int((acc >> bitOffset) & ((UInt64(1) << count) - 1))
        }

        mutating func consume(_ count: Int) {
            let total = bitOffset + count
            bytePos += total >> 3
            bitOffset = total & 7
        }

        mutating func read(_ count: Int) -> Int {
            let v = peek(count)
            consume(count)
            return v
        }

        var bytesConsumedFromStart: Int {
            bytePos + (bitOffset > 0 ? 1 : 0)
        }
    }

    /// Reads bits MSB-first moving backward from a trailing sentinel `1` bit (used for FSE & Huffman streams).
    private struct BackwardBitReader {
        let data: [UInt8]
        let startOffset: Int
        var bitPos: Int // Total bits remaining in [startOffset ..< endOffset)

        init(data: [UInt8], start: Int, count: Int) throws {
            guard count > 0, start + count <= data.count else {
                throw DebExtractionError.decompressionFailed("Empty Zstd backward bitstream.")
            }
            let lastByte = data[start + count - 1]
            guard lastByte != 0 else {
                throw DebExtractionError.decompressionFailed("Zstd bitstream missing sentinel bit.")
            }
            let highestBit = 7 - lastByte.leadingZeroBitCount
            self.data = data
            self.startOffset = start
            self.bitPos = (count - 1) * 8 + highestBit
        }

        var bitsRemaining: Int { bitPos }

        mutating func read(_ count: Int) throws -> Int {
            guard count > 0 else { return 0 }
            guard count <= bitPos else {
                throw DebExtractionError.decompressionFailed("Zstd backward bitstream underrun.")
            }
            bitPos -= count
            let byteIdx = startOffset + (bitPos >> 3)
            let bitInByte = bitPos & 7
            var acc: UInt64 = 0
            var shift = 0
            var i = byteIdx
            while shift < count + bitInByte && i < data.count {
                acc |= UInt64(data[i]) << shift
                shift += 8
                i += 1
            }
            return Int((acc >> bitInByte) & ((UInt64(1) << count) - 1))
        }

        /// Peeks `count` bits MSB-first, zero-padding on the right if fewer than `count` bits remain.
        func peekPadded(_ count: Int) -> Int {
            guard count > 0, bitPos > 0 else { return 0 }
            let avail = min(count, bitPos)
            let lowBitPos = bitPos - avail
            let byteIdx = startOffset + (lowBitPos >> 3)
            let bitInByte = lowBitPos & 7
            var acc: UInt64 = 0
            var shift = 0
            var i = byteIdx
            while shift < avail + bitInByte && i < data.count {
                acc |= UInt64(data[i]) << shift
                shift += 8
                i += 1
            }
            let raw = Int((acc >> bitInByte) & ((UInt64(1) << avail) - 1))
            return raw << (count - avail)
        }

        mutating func consume(_ count: Int) throws {
            guard count <= bitPos else {
                throw DebExtractionError.decompressionFailed("Zstd Huffman bitstream underrun.")
            }
            bitPos -= count
        }
    }

    static func decompress(_ input: Data, maxOutputBytes: Int) throws -> Data {
        let bytes = [UInt8](input)
        var pos = 0
        var output: [UInt8] = []

        while pos < bytes.count {
            guard pos + 4 <= bytes.count else {
                throw DebExtractionError.decompressionFailed("Truncated Zstd frame magic.")
            }
            let magic = readUInt32LE(bytes, at: pos)
            pos += 4

            if magic >= skippableMagicLow && magic <= skippableMagicHigh {
                guard pos + 4 <= bytes.count else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd skippable frame.")
                }
                let frameSize = Int(readUInt32LE(bytes, at: pos))
                pos += 4 + frameSize
                guard pos <= bytes.count else {
                    throw DebExtractionError.decompressionFailed("Zstd skippable frame out of bounds.")
                }
                continue
            }

            guard magic == zstdMagic else {
                throw DebExtractionError.decompressionFailed("Invalid Zstd frame magic.")
            }

            try decodeFrame(bytes: bytes, pos: &pos, output: &output, maxOutputBytes: maxOutputBytes)
        }

        return Data(output)
    }

    private static func decodeFrame(
        bytes: [UInt8],
        pos: inout Int,
        output: inout [UInt8],
        maxOutputBytes: Int
    ) throws {
        guard pos < bytes.count else {
            throw DebExtractionError.decompressionFailed("Truncated Zstd frame header.")
        }
        let descriptor = bytes[pos]
        pos += 1

        let fcsFlag = Int((descriptor >> 6) & 0x3)
        let singleSegment = ((descriptor >> 5) & 0x1) != 0
        let contentChecksumFlag = ((descriptor >> 2) & 0x1) != 0
        let dictIDFlag = Int(descriptor & 0x3)

        if !singleSegment {
            guard pos < bytes.count else {
                throw DebExtractionError.decompressionFailed("Truncated Zstd window descriptor.")
            }
            pos += 1 // Window descriptor byte
        }

        let dictIDSize = [0, 1, 2, 4][dictIDFlag]
        pos += dictIDSize
        guard pos <= bytes.count else {
            throw DebExtractionError.decompressionFailed("Truncated Zstd dictionary ID.")
        }
        if dictIDSize > 0 {
            throw DebExtractionError.decompressionFailed("Zstd custom dictionaries are not supported.")
        }

        let fcsSize: Int
        switch fcsFlag {
        case 0: fcsSize = singleSegment ? 1 : 0
        case 1: fcsSize = 2
        case 2: fcsSize = 4
        default: fcsSize = 8
        }
        pos += fcsSize
        guard pos <= bytes.count else {
            throw DebExtractionError.decompressionFailed("Truncated Zstd content size.")
        }

        // Per-frame state persisted across blocks
        var huffmanTable: HuffmanTable?
        var prevLLTable: FSETable?
        var prevOFTable: FSETable?
        var prevMLTable: FSETable?
        var repeatOffsets = [1, 4, 8]
        let frameStartOut = output.count

        while true {
            guard pos + 3 <= bytes.count else {
                throw DebExtractionError.decompressionFailed("Truncated Zstd block header.")
            }
            let blockHeader = Int(bytes[pos]) | (Int(bytes[pos + 1]) << 8) | (Int(bytes[pos + 2]) << 16)
            pos += 3

            let isLastBlock = (blockHeader & 0x1) != 0
            let blockType = (blockHeader >> 1) & 0x3
            let blockSize = blockHeader >> 3

            switch blockType {
            case 0: // Raw block
                guard pos + blockSize <= bytes.count else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd raw block.")
                }
                guard output.count + blockSize <= maxOutputBytes else {
                    throw DebExtractionError.decompressionFailed("Decompressed Zstd archive exceeds safety limit.")
                }
                output.append(contentsOf: bytes[pos ..< pos + blockSize])
                pos += blockSize

            case 1: // RLE block
                guard pos < bytes.count else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd RLE block.")
                }
                let value = bytes[pos]
                pos += 1
                guard output.count + blockSize <= maxOutputBytes else {
                    throw DebExtractionError.decompressionFailed("Decompressed Zstd archive exceeds safety limit.")
                }
                output.append(contentsOf: repeatElement(value, count: blockSize))

            case 2: // Compressed block
                guard pos + blockSize <= bytes.count else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd compressed block.")
                }
                let blockEnd = pos + blockSize
                try decodeCompressedBlock(
                    bytes: bytes,
                    blockStart: pos,
                    blockEnd: blockEnd,
                    frameStartOut: frameStartOut,
                    huffmanTable: &huffmanTable,
                    prevLLTable: &prevLLTable,
                    prevOFTable: &prevOFTable,
                    prevMLTable: &prevMLTable,
                    repeatOffsets: &repeatOffsets,
                    output: &output,
                    maxOutputBytes: maxOutputBytes
                )
                pos = blockEnd

            default:
                throw DebExtractionError.decompressionFailed("Invalid Zstd reserved block type.")
            }

            if isLastBlock { break }
        }

        if contentChecksumFlag {
            guard pos + 4 <= bytes.count else {
                throw DebExtractionError.decompressionFailed("Truncated Zstd frame checksum.")
            }
            pos += 4
        }
    }

    private static func decodeCompressedBlock(
        bytes: [UInt8],
        blockStart: Int,
        blockEnd: Int,
        frameStartOut: Int,
        huffmanTable: inout HuffmanTable?,
        prevLLTable: inout FSETable?,
        prevOFTable: inout FSETable?,
        prevMLTable: inout FSETable?,
        repeatOffsets: inout [Int],
        output: inout [UInt8],
        maxOutputBytes: Int
    ) throws {
        var pos = blockStart

        // 1. Literals section
        let literals = try decodeLiteralsSection(
            bytes: bytes,
            pos: &pos,
            blockEnd: blockEnd,
            huffmanTable: &huffmanTable
        )

        // 2. Sequences section
        guard pos < blockEnd else {
            throw DebExtractionError.decompressionFailed("Missing Zstd sequences section.")
        }
        let seqByte0 = Int(bytes[pos])
        pos += 1

        let numSequences: Int
        if seqByte0 == 0 {
            numSequences = 0
        } else if seqByte0 < 128 {
            numSequences = seqByte0
        } else if seqByte0 < 255 {
            guard pos < blockEnd else {
                throw DebExtractionError.decompressionFailed("Truncated Zstd sequence count.")
            }
            numSequences = ((seqByte0 - 128) << 8) + Int(bytes[pos])
            pos += 1
        } else {
            guard pos + 2 <= blockEnd else {
                throw DebExtractionError.decompressionFailed("Truncated Zstd 3-byte sequence count.")
            }
            numSequences = Int(bytes[pos]) + (Int(bytes[pos + 1]) << 8) + 0x7F00
            pos += 2
        }

        if numSequences == 0 {
            guard output.count + literals.count <= maxOutputBytes else {
                throw DebExtractionError.decompressionFailed("Decompressed Zstd archive exceeds safety limit.")
            }
            output.append(contentsOf: literals)
            return
        }

        guard pos < blockEnd else {
            throw DebExtractionError.decompressionFailed("Missing Zstd sequence modes byte.")
        }
        let modesByte = bytes[pos]
        pos += 1
        guard (modesByte & 0x03) == 0 else {
            throw DebExtractionError.decompressionFailed("Non-zero reserved bits in Zstd sequence modes.")
        }

        let llMode = (modesByte >> 6) & 0x3
        let ofMode = (modesByte >> 4) & 0x3
        let mlMode = (modesByte >> 2) & 0x3

        let llTable = try resolveSequenceTable(
            mode: llMode,
            defaultDist: defaultLLDist,
            defaultLog: 6,
            maxSymbol: 35,
            maxAccuracyLog: 9,
            previous: prevLLTable,
            bytes: bytes,
            pos: &pos,
            blockEnd: blockEnd
        )
        let ofTable = try resolveSequenceTable(
            mode: ofMode,
            defaultDist: defaultOFDist,
            defaultLog: 5,
            maxSymbol: 31,
            maxAccuracyLog: 8,
            previous: prevOFTable,
            bytes: bytes,
            pos: &pos,
            blockEnd: blockEnd
        )
        let mlTable = try resolveSequenceTable(
            mode: mlMode,
            defaultDist: defaultMLDist,
            defaultLog: 6,
            maxSymbol: 52,
            maxAccuracyLog: 9,
            previous: prevMLTable,
            bytes: bytes,
            pos: &pos,
            blockEnd: blockEnd
        )

        prevLLTable = llTable
        prevOFTable = ofTable
        prevMLTable = mlTable

        var bitReader = try BackwardBitReader(data: bytes, start: pos, count: blockEnd - pos)
        var llState = try bitReader.read(llTable.accuracyLog)
        var ofState = try bitReader.read(ofTable.accuracyLog)
        var mlState = try bitReader.read(mlTable.accuracyLog)

        var litPos = 0
        for seqIndex in 0 ..< numSequences {
            let llEntry = llTable.entries[llState]
            let ofEntry = ofTable.entries[ofState]
            let mlEntry = mlTable.entries[mlState]

            let ofCode = Int(ofEntry.symbol)
            let mlCode = Int(mlEntry.symbol)
            let llCode = Int(llEntry.symbol)
            guard llCode < llBase.count, mlCode < mlBase.count, ofCode <= 31 else {
                throw DebExtractionError.decompressionFailed("Out-of-range Zstd sequence code.")
            }

            // RFC 8878 §3.1.1.3.2.1 extra bits order: Offset -> Match Length -> Literals Length
            let ofExtra = try bitReader.read(ofCode)
            let mlExtra = try bitReader.read(mlBits[mlCode])
            let llExtra = try bitReader.read(llBits[llCode])

            let offsetValue = (1 << ofCode) + ofExtra
            let matchLength = mlBase[mlCode] + mlExtra
            let literalLength = llBase[llCode] + llExtra

            if seqIndex + 1 < numSequences {
                // RFC 8878 §3.1.1.3.2.1 state update order: LL -> ML -> OF
                let llAdd = try bitReader.read(Int(llEntry.numBits))
                llState = Int(llEntry.baseline) + llAdd

                let mlAdd = try bitReader.read(Int(mlEntry.numBits))
                mlState = Int(mlEntry.baseline) + mlAdd

                let ofAdd = try bitReader.read(Int(ofEntry.numBits))
                ofState = Int(ofEntry.baseline) + ofAdd
            }

            // Resolve repeat offsets (RFC 8878 §3.1.1.5)
            let actualOffset: Int
            if offsetValue > 3 {
                actualOffset = offsetValue - 3
                repeatOffsets[2] = repeatOffsets[1]
                repeatOffsets[1] = repeatOffsets[0]
                repeatOffsets[0] = actualOffset
            } else {
                let repIdx = offsetValue - (literalLength == 0 ? 0 : 1)
                if repIdx == 0 {
                    actualOffset = repeatOffsets[0]
                } else {
                    if repIdx == 3 {
                        actualOffset = repeatOffsets[0] - 1
                    } else {
                        actualOffset = repeatOffsets[repIdx]
                    }
                    if repIdx >= 2 {
                        repeatOffsets[2] = repeatOffsets[1]
                    }
                    repeatOffsets[1] = repeatOffsets[0]
                    repeatOffsets[0] = actualOffset
                }
            }

            guard litPos + literalLength <= literals.count else {
                throw DebExtractionError.decompressionFailed("Zstd sequence literal length overflow.")
            }
            guard output.count + literalLength + matchLength <= maxOutputBytes else {
                throw DebExtractionError.decompressionFailed("Decompressed Zstd archive exceeds safety limit.")
            }

            if literalLength > 0 {
                output.append(contentsOf: literals[litPos ..< litPos + literalLength])
                litPos += literalLength
            }

            guard actualOffset > 0, output.count - frameStartOut >= actualOffset else {
                throw DebExtractionError.decompressionFailed("Invalid Zstd back-reference offset.")
            }

            if matchLength > 0 {
                if actualOffset >= matchLength {
                    let matchStart = output.count - actualOffset
                    output.append(contentsOf: output[matchStart ..< matchStart + matchLength])
                } else {
                    output.reserveCapacity(output.count + matchLength)
                    for _ in 0 ..< matchLength {
                        let byte = output[output.count - actualOffset]
                        output.append(byte)
                    }
                }
            }
        }

        if litPos < literals.count {
            let remaining = literals.count - litPos
            guard output.count + remaining <= maxOutputBytes else {
                throw DebExtractionError.decompressionFailed("Decompressed Zstd archive exceeds safety limit.")
            }
            output.append(contentsOf: literals[litPos...])
        }
    }

    private static func decodeLiteralsSection(
        bytes: [UInt8],
        pos: inout Int,
        blockEnd: Int,
        huffmanTable: inout HuffmanTable?
    ) throws -> [UInt8] {
        guard pos < blockEnd else {
            throw DebExtractionError.decompressionFailed("Missing Zstd literals header.")
        }
        let header0 = Int(bytes[pos])
        let litType = header0 & 0x3
        let sizeFormat = (header0 >> 2) & 0x3

        switch litType {
        case 0, 1: // Raw or RLE literals
            let regenSize: Int
            switch sizeFormat {
            case 0, 2:
                regenSize = header0 >> 3
                pos += 1
            case 1:
                guard pos + 2 <= blockEnd else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd 2-byte literals header.")
                }
                regenSize = (header0 >> 4) | (Int(bytes[pos + 1]) << 4)
                pos += 2
            default: // 3
                guard pos + 3 <= blockEnd else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd 3-byte literals header.")
                }
                regenSize = (header0 >> 4) | (Int(bytes[pos + 1]) << 4) | (Int(bytes[pos + 2]) << 12)
                pos += 3
            }

            if litType == 0 {
                guard pos + regenSize <= blockEnd else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd raw literals.")
                }
                let result = Array(bytes[pos ..< pos + regenSize])
                pos += regenSize
                return result
            } else {
                guard pos < blockEnd else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd RLE literal byte.")
                }
                let byte = bytes[pos]
                pos += 1
                return [UInt8](repeating: byte, count: regenSize)
            }

        case 2, 3: // Compressed or Treeless literals
            let regenSize: Int
            let compSize: Int
            let streamCount: Int

            switch sizeFormat {
            case 0, 1:
                guard pos + 3 <= blockEnd else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd compressed literals header.")
                }
                let combined = (header0 >> 4) | (Int(bytes[pos + 1]) << 4) | (Int(bytes[pos + 2]) << 12)
                regenSize = combined & 0x3FF
                compSize = (combined >> 10) & 0x3FF
                streamCount = (sizeFormat == 0) ? 1 : 4
                pos += 3
            case 2:
                guard pos + 4 <= blockEnd else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd 4-byte literals header.")
                }
                let combined = (header0 >> 4)
                    | (Int(bytes[pos + 1]) << 4)
                    | (Int(bytes[pos + 2]) << 12)
                    | (Int(bytes[pos + 3]) << 20)
                regenSize = combined & 0x3FFF
                compSize = (combined >> 14) & 0x3FFF
                streamCount = 4
                pos += 4
            default: // 3
                guard pos + 5 <= blockEnd else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd 5-byte literals header.")
                }
                let combined = UInt64(header0 >> 4)
                    | (UInt64(bytes[pos + 1]) << 4)
                    | (UInt64(bytes[pos + 2]) << 12)
                    | (UInt64(bytes[pos + 3]) << 20)
                    | (UInt64(bytes[pos + 4]) << 28)
                regenSize = Int(combined & 0x3FFFF)
                compSize = Int((combined >> 18) & 0x3FFFF)
                streamCount = 4
                pos += 5
            }

            let compStart = pos
            let compEnd = compStart + compSize
            guard compEnd <= blockEnd else {
                throw DebExtractionError.decompressionFailed("Truncated Zstd compressed literals payload.")
            }

            if litType == 2 {
                huffmanTable = try decodeHuffmanTree(bytes: bytes, pos: &pos, limit: compEnd)
            }
            guard let table = huffmanTable else {
                throw DebExtractionError.decompressionFailed("Zstd treeless literals block has no prior Huffman tree.")
            }

            var out: [UInt8] = []
            out.reserveCapacity(regenSize)

            if streamCount == 1 {
                try decodeHuffmanStream(
                    bytes: bytes,
                    start: pos,
                    count: compEnd - pos,
                    expectedBytes: regenSize,
                    table: table,
                    into: &out
                )
            } else {
                guard pos + 6 <= compEnd else {
                    throw DebExtractionError.decompressionFailed("Truncated Zstd 4-stream jump table.")
                }
                let s1 = Int(bytes[pos]) | (Int(bytes[pos + 1]) << 8)
                let s2 = Int(bytes[pos + 2]) | (Int(bytes[pos + 3]) << 8)
                let s3 = Int(bytes[pos + 4]) | (Int(bytes[pos + 5]) << 8)
                let streamsStart = pos + 6
                let s4 = compEnd - (streamsStart + s1 + s2 + s3)
                guard s4 > 0 else {
                    throw DebExtractionError.decompressionFailed("Invalid Zstd 4-stream jump table sizes.")
                }

                let perStream = (regenSize + 3) / 4
                let sizes = [s1, s2, s3, s4]
                var cursor = streamsStart
                for i in 0 ..< 4 {
                    let expected = (i < 3) ? perStream : (regenSize - 3 * perStream)
                    try decodeHuffmanStream(
                        bytes: bytes,
                        start: cursor,
                        count: sizes[i],
                        expectedBytes: expected,
                        table: table,
                        into: &out
                    )
                    cursor += sizes[i]
                }
            }

            pos = compEnd
            return out

        default:
            throw DebExtractionError.decompressionFailed("Unknown Zstd literals block type.")
        }
    }

    private static func decodeHuffmanTree(
        bytes: [UInt8],
        pos: inout Int,
        limit: Int
    ) throws -> HuffmanTable {
        guard pos < limit else {
            throw DebExtractionError.decompressionFailed("Truncated Zstd Huffman tree header.")
        }
        let headerByte = Int(bytes[pos])
        pos += 1

        var weights: [UInt8] = []
        if headerByte >= 128 {
            let numWeights = headerByte - 127
            let numBytes = (numWeights + 1) / 2
            guard pos + numBytes <= limit else {
                throw DebExtractionError.decompressionFailed("Truncated direct Huffman weights.")
            }
            weights.reserveCapacity(numWeights)
            for i in 0 ..< numWeights {
                let b = bytes[pos + (i >> 1)]
                let w = (i & 1) == 0 ? (b >> 4) : (b & 0x0F)
                weights.append(w)
            }
            pos += numBytes
        } else {
            let compressedSize = headerByte
            let endPos = pos + compressedSize
            guard compressedSize > 0, endPos <= limit else {
                throw DebExtractionError.decompressionFailed("Invalid FSE-compressed Huffman weights size.")
            }
            let fseStart = pos
            let (fseTable, fseHeaderBytes) = try decodeFSETable(
                bytes: bytes,
                offset: fseStart,
                limit: endPos,
                maxSymbol: 12,
                maxAccuracyLog: 6
            )
            let streamStart = fseStart + fseHeaderBytes
            guard streamStart < endPos else {
                throw DebExtractionError.decompressionFailed("Truncated FSE Huffman weight stream.")
            }

            var reader = try BackwardBitReader(data: bytes, start: streamStart, count: endPos - streamStart)
            var state1 = try reader.read(fseTable.accuracyLog)
            var state2 = try reader.read(fseTable.accuracyLog)

            while true {
                let e1 = fseTable.entries[state1]
                weights.append(e1.symbol)
                if reader.bitsRemaining < Int(e1.numBits) {
                    weights.append(fseTable.entries[state2].symbol)
                    break
                }
                state1 = Int(e1.baseline) + (try reader.read(Int(e1.numBits)))

                let e2 = fseTable.entries[state2]
                weights.append(e2.symbol)
                if reader.bitsRemaining < Int(e2.numBits) {
                    weights.append(fseTable.entries[state1].symbol)
                    break
                }
                state2 = Int(e2.baseline) + (try reader.read(Int(e2.numBits)))

                if weights.count > 255 {
                    throw DebExtractionError.decompressionFailed("Too many Huffman weights decoded.")
                }
            }
            pos = endPos
        }

        return try HuffmanTable.build(weights: weights)
    }

    private static func decodeHuffmanStream(
        bytes: [UInt8],
        start: Int,
        count: Int,
        expectedBytes: Int,
        table: HuffmanTable,
        into output: inout [UInt8]
    ) throws {
        var reader = try BackwardBitReader(data: bytes, start: start, count: count)
        let maxBits = table.maxBits
        let entries = table.entries

        for _ in 0 ..< expectedBytes {
            let idx = reader.peekPadded(maxBits)
            let entry = entries[idx]
            guard entry.numBits > 0 else {
                throw DebExtractionError.decompressionFailed("Invalid Huffman symbol lookup.")
            }
            try reader.consume(Int(entry.numBits))
            output.append(entry.symbol)
        }
    }

    private static func resolveSequenceTable(
        mode: UInt8,
        defaultDist: [Int16],
        defaultLog: Int,
        maxSymbol: Int,
        maxAccuracyLog: Int,
        previous: FSETable?,
        bytes: [UInt8],
        pos: inout Int,
        blockEnd: Int
    ) throws -> FSETable {
        switch mode {
        case 0: // Predefined
            return try FSETable.build(probabilities: defaultDist, accuracyLog: defaultLog)
        case 1: // RLE
            guard pos < blockEnd else {
                throw DebExtractionError.decompressionFailed("Truncated Zstd RLE sequence table.")
            }
            let sym = bytes[pos]
            pos += 1
            guard Int(sym) <= maxSymbol else {
                throw DebExtractionError.decompressionFailed("Zstd RLE sequence symbol out of range.")
            }
            return FSETable.rle(symbol: sym)
        case 2: // FSE compressed
            let (table, consumed) = try decodeFSETable(
                bytes: bytes,
                offset: pos,
                limit: blockEnd,
                maxSymbol: maxSymbol,
                maxAccuracyLog: maxAccuracyLog
            )
            pos += consumed
            return table
        case 3: // Repeat
            guard let previous else {
                throw DebExtractionError.decompressionFailed("Zstd repeat sequence table requested with no previous table.")
            }
            return previous
        default:
            throw DebExtractionError.decompressionFailed("Unknown Zstd sequence table mode.")
        }
    }

    private static func decodeFSETable(
        bytes: [UInt8],
        offset: Int,
        limit: Int,
        maxSymbol: Int,
        maxAccuracyLog: Int
    ) throws -> (table: FSETable, bytesConsumed: Int) {
        var reader = ForwardBitReader(data: bytes, offset: offset)
        let accuracyLog = reader.read(4) + 5
        guard accuracyLog <= maxAccuracyLog else {
            throw DebExtractionError.decompressionFailed("Zstd FSE accuracy log \(accuracyLog) exceeds maximum \(maxAccuracyLog).")
        }

        var remaining = (1 << accuracyLog) + 1
        var threshold = 1 << accuracyLog
        var bitCount = accuracyLog + 1
        var probabilities: [Int16] = []
        probabilities.reserveCapacity(maxSymbol + 1)
        var previousIsZero = false

        while remaining > 1 && probabilities.count <= maxSymbol {
            if previousIsZero {
                var repeatZeros = 0
                while true {
                    let flag = reader.read(2)
                    repeatZeros += flag
                    if flag != 3 { break }
                }
                for _ in 0 ..< repeatZeros {
                    probabilities.append(0)
                }
                if probabilities.count > maxSymbol {
                    break
                }
            }

            let maxVal = (2 * threshold - 1) - remaining
            let small = reader.peek(bitCount - 1)
            let value: Int
            if small < maxVal {
                reader.consume(bitCount - 1)
                value = small
            } else {
                var full = reader.read(bitCount)
                if full >= threshold {
                    full -= maxVal
                }
                value = full
            }

            let prob = value - 1
            probabilities.append(Int16(prob))
            remaining -= (prob < 0 ? 1 : prob)
            previousIsZero = (prob == 0)

            while remaining < threshold && bitCount > 1 {
                bitCount -= 1
                threshold >>= 1
            }

            if reader.bytePos > limit {
                throw DebExtractionError.decompressionFailed("Zstd FSE table header overran block bounds.")
            }
        }

        guard remaining == 1 else {
            throw DebExtractionError.decompressionFailed("Zstd FSE distribution did not sum to table size.")
        }

        let consumed = reader.bytesConsumedFromStart - offset
        guard offset + consumed <= limit else {
            throw DebExtractionError.decompressionFailed("Zstd FSE table overran block bounds.")
        }

        let table = try FSETable.build(probabilities: probabilities, accuracyLog: accuracyLog)
        return (table, consumed)
    }

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
