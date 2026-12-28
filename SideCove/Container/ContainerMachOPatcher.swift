//
//  ContainerMachOPatcher.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import CryptoKit
import Foundation
import MachO
import Zsign

// MARK: - Mach-O Inspection Result

nonisolated struct MachOSliceInspection: Sendable {
    let offset: Int
    let size: Int
    let cpuSubtype: UInt32
    let fileType: UInt32
    let flags: UInt32
    let ncmds: Int
    let sizeofcmds: Int
    let platform: UInt32?
    let minOSVersion: UInt32?
    let sdkVersion: UInt32?
    let isEncrypted: Bool
    let hasIdDylib: Bool
    let idDylibName: String?
    let hasLoadDylinker: Bool
    let hasPageZero: Bool
    let pageZeroVMAddr: UInt64?
    let pageZeroVMSize: UInt64?
    let hasCodeSignature: Bool
    let availableHeaderPadding: Int
    let mainEntryOffset: UInt64?
    let linkedDylibs: [String]
    let rpaths: [String]
    let executablePathReferences: [String]

    var isExecutable: Bool { fileType == UInt32(MH_EXECUTE) }
    var isDylib: Bool { fileType == UInt32(MH_DYLIB) }
    var hasExpectedDylibFlags: Bool {
        let noReexport = (flags & UInt32(MH_NO_REEXPORTED_DYLIBS)) != 0
        let noPIE = (flags & UInt32(MH_PIE)) == 0
        return noReexport && noPIE
    }

    var isAlreadyContainerPatched: Bool {
        guard isDylib, hasIdDylib, hasExpectedDylibFlags, executablePathReferences.isEmpty else { return false }
        if hasPageZero {
            return pageZeroVMAddr == ContainerMachOPatcher.patchedPageZeroVMAddr
                && pageZeroVMSize == ContainerMachOPatcher.patchedPageZeroVMSize
        }
        return true
    }
}

nonisolated struct MachOInspection: Sendable {
    let binaryURL: URL
    let isUniversal: Bool
    let slices: [MachOSliceInspection]
    let arm64SliceOffset: Int
    let arm64SliceSize: Int
    let fileType: UInt32
    let flags: UInt32
    /// Mach-O platform identifier from `LC_BUILD_VERSION` (e.g. `PLATFORM_IOS == 2`, `PLATFORM_IOSSIMULATOR == 7`).
    let platform: UInt32?
    /// Packed `XXXX.YY.ZZ` minimum OS deployment version from `LC_BUILD_VERSION` or `LC_VERSION_MIN_IPHONEOS`.
    let minOSVersion: UInt32?
    /// Packed `XXXX.YY.ZZ` SDK version from `LC_BUILD_VERSION` or `LC_VERSION_MIN_IPHONEOS`.
    let sdkVersion: UInt32?
    let isEncrypted: Bool
    let hasIdDylib: Bool
    let idDylibName: String?
    let hasPageZero: Bool
    let pageZeroVMAddr: UInt64?
    let pageZeroVMSize: UInt64?
    let hasCodeSignature: Bool
    let mainEntryOffset: UInt64?
    let linkedDylibs: [String]
    let rpaths: [String]
    let executablePathReferences: [String]

    var isExecutable: Bool { fileType == UInt32(MH_EXECUTE) }
    var isDylib: Bool { fileType == UInt32(MH_DYLIB) }

    var isAlreadyContainerPatched: Bool {
        !slices.isEmpty && slices.allSatisfy(\.isAlreadyContainerPatched)
    }

    var diagnosticSummary: String {
        let sliceSummaries = slices.enumerated().map { idx, slice in
            let typeName: String
            switch slice.fileType {
            case UInt32(MH_EXECUTE): typeName = "MH_EXECUTE"
            case UInt32(MH_DYLIB): typeName = "MH_DYLIB"
            case UInt32(MH_BUNDLE): typeName = "MH_BUNDLE"
            default: typeName = "\(slice.fileType)"
            }
            let idPart = slice.hasIdDylib ? "yes(\(slice.idDylibName ?? ""))" : "no"
            let pzPart: String
            if let addr = slice.pageZeroVMAddr, let size = slice.pageZeroVMSize {
                pzPart = "0x\(String(addr, radix: 16))/0x\(String(size, radix: 16))"
            } else {
                pzPart = "none"
            }
            let sdkPart: String
            if let sdk = slice.sdkVersion, sdk != 0 {
                let major = (sdk >> 16) & 0xFFFF
                let minor = (sdk >> 8) & 0xFF
                sdkPart = "\(major).\(minor)"
            } else {
                sdkPart = "none"
            }
            return "s\(idx)[sub=0x\(String(slice.cpuSubtype, radix: 16)),type=\(typeName),flags=0x\(String(slice.flags, radix: 16)),ncmds=\(slice.ncmds),sdk=\(sdkPart),id=\(idPart),pz=\(pzPart),pad=\(slice.availableHeaderPadding),sig=\(slice.hasCodeSignature)]"
        }
        return "universal=\(isUniversal), slices=\(slices.count): " + sliceSummaries.joined(separator: "; ")
    }
}

// MARK: - Safe 64-Bit & Universal Mach-O Patcher

/// Bounds-checked Mach-O inspector and in-place patcher for running guest iOS binaries
/// inside SideCove's host process via `dlopen`.
///
/// Key operations performed on guest main executables:
/// 1. Validates FairPlay decryption (`LC_ENCRYPTION_INFO_64.cryptid == 0`) and ARM64 slice presence.
/// 2. Converts `mach_header_64.filetype` from `MH_EXECUTE` (2) to `MH_DYLIB` (6) and clears `MH_PIE`.
/// 3. Shrinks `__PAGEZERO` (`vmaddr = 0xFFFFC000`, `vmsize = 0x4000`) so `dyld` can map the image
///    without colliding with the host process's own 4 GiB `__PAGEZERO`.
/// 4. Rewrites `@executable_path/` load commands to `@loader_path/` (for main executable) or relative
///    paths (for nested frameworks/dylibs) so embedded libraries resolve inside the guest `.app`.
nonisolated enum ContainerMachOPatcher {
    /// Shrunk `__PAGEZERO` virtual address (`4 GiB - 16 KiB`, page-aligned and contiguous with `__TEXT` at `0x100000000`).
    static let patchedPageZeroVMAddr: UInt64 = 0xFFFF_C000
    /// Shrunk `__PAGEZERO` virtual size (`16 KiB`, single ARM64 page).
    static let patchedPageZeroVMSize: UInt64 = 0x4000

    private static let arm64CPUType: UInt32 = UInt32(bitPattern: CPU_TYPE_ARM64)
    private static let executablePathToken = "@executable_path"
    private static let loaderPathToken = "@loader_path"
    private static let executablePathPrefix = "@executable_path/"
    private static let loaderPathPrefix = "@loader_path/"

    private static func isExecutablePathReference(_ path: String) -> Bool {
        path == executablePathToken || path.hasPrefix(executablePathPrefix)
    }

    private static let dylibLoadCommandTypes: Set<UInt32> = [
        UInt32(LC_LOAD_DYLIB),
        UInt32(LC_LOAD_WEAK_DYLIB),
        UInt32(LC_REEXPORT_DYLIB),
        UInt32(LC_LAZY_LOAD_DYLIB),
        UInt32(LC_LOAD_UPWARD_DYLIB)
    ]

    // MARK: - Inspection

    static func diagnosticSummary(binaryURL: URL) -> String {
        do {
            let info = try inspect(binaryURL: binaryURL)
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: binaryURL.path)[.size] as? NSNumber)?.intValue ?? -1
            return "\(info.diagnosticSummary), bytes=\(fileSize)"
        } catch {
            return "inspectError=\(error.localizedDescription)"
        }
    }

    static func inspect(binaryURL: URL) throws -> MachOInspection {
        let data = try Data(contentsOf: binaryURL, options: .mappedIfSafe)
        guard data.count >= MemoryLayout<mach_header_64>.size else {
            throw ContainerError.malformedMachO("Binary '\(binaryURL.lastPathComponent)' is too small to be a Mach-O image.")
        }

        let located = try locateARM64Slices(in: data, binaryName: binaryURL.lastPathComponent)
        var sliceInspections: [MachOSliceInspection] = []
        sliceInspections.reserveCapacity(located.slices.count)

        for slice in located.slices {
            let inspected = try inspectSlice(
                in: data,
                headerOffset: slice.offset,
                sliceSize: slice.size,
                binaryName: binaryURL.lastPathComponent
            )
            sliceInspections.append(inspected)
        }

        guard let primary = sliceInspections.first else {
            throw ContainerError.unsupportedArchitecture("No ARM64 slice found in '\(binaryURL.lastPathComponent)'.")
        }

        let allLinkedDylibs = Array(Set(sliceInspections.flatMap(\.linkedDylibs))).sorted()
        let allRpaths = Array(Set(sliceInspections.flatMap(\.rpaths))).sorted()
        let allExecRefs = Array(Set(sliceInspections.flatMap(\.executablePathReferences))).sorted()

        return MachOInspection(
            binaryURL: binaryURL,
            isUniversal: located.isUniversal,
            slices: sliceInspections,
            arm64SliceOffset: primary.offset,
            arm64SliceSize: primary.size,
            fileType: primary.fileType,
            flags: primary.flags,
            platform: primary.platform,
            minOSVersion: primary.minOSVersion,
            sdkVersion: primary.sdkVersion,
            isEncrypted: sliceInspections.contains(where: \.isEncrypted),
            hasIdDylib: sliceInspections.allSatisfy(\.hasIdDylib),
            idDylibName: primary.idDylibName,
            hasPageZero: primary.hasPageZero,
            pageZeroVMAddr: primary.pageZeroVMAddr,
            pageZeroVMSize: primary.pageZeroVMSize,
            hasCodeSignature: sliceInspections.allSatisfy(\.hasCodeSignature),
            mainEntryOffset: primary.mainEntryOffset,
            linkedDylibs: allLinkedDylibs,
            rpaths: allRpaths,
            executablePathReferences: allExecRefs
        )
    }

    private static func inspectSlice(
        in data: Data,
        headerOffset: Int,
        sliceSize: Int,
        binaryName: String
    ) throws -> MachOSliceInspection {
        let sliceEnd = headerOffset + sliceSize
        guard headerOffset + MemoryLayout<mach_header_64>.size <= data.count,
              sliceEnd <= data.count else {
            throw ContainerError.malformedMachO("ARM64 slice bounds exceed file size in '\(binaryName)'.")
        }

        let magic = readUInt32LE(data, at: headerOffset)
        guard magic == MH_MAGIC_64 else {
            throw ContainerError.unsupportedArchitecture("Expected 64-bit little-endian Mach-O (MH_MAGIC_64) in '\(binaryName)'.")
        }

        let cpuSubtype = readUInt32LE(data, at: headerOffset + 8)
        let fileType = readUInt32LE(data, at: headerOffset + 12)
        let ncmds = Int(readUInt32LE(data, at: headerOffset + 16))
        let sizeofcmds = Int(readUInt32LE(data, at: headerOffset + 20))
        let flags = readUInt32LE(data, at: headerOffset + 24)

        let commandsStart = headerOffset + MemoryLayout<mach_header_64>.size
        let commandsEnd = commandsStart + sizeofcmds
        guard commandsEnd <= sliceEnd else {
            throw ContainerError.malformedMachO("Load commands exceed slice bounds in '\(binaryName)'.")
        }

        var platform: UInt32?
        var minOSVersion: UInt32?
        var sdkVersion: UInt32?
        var isEncrypted = false
        var hasIdDylib = false
        var idDylibName: String?
        var hasLoadDylinker = false
        var hasPageZero = false
        var pageZeroVMAddr: UInt64?
        var pageZeroVMSize: UInt64?
        var hasCodeSignature = false
        var mainEntryOffset: UInt64?
        var linkedDylibs: [String] = []
        var rpaths: [String] = []
        var execRefs: [String] = []

        var cursor = commandsStart
        for _ in 0..<ncmds {
            guard cursor + 8 <= commandsEnd else { break }
            let cmd = readUInt32LE(data, at: cursor)
            let cmdSize = Int(readUInt32LE(data, at: cursor + 4))
            guard cmdSize >= 8, cursor + cmdSize <= commandsEnd else {
                throw ContainerError.malformedMachO("Corrupted load command size (\(cmdSize)) in '\(binaryName)'.")
            }

            switch cmd {
            case UInt32(LC_SEGMENT_64):
                if cmdSize >= MemoryLayout<segment_command_64>.size {
                    let segName = readFixedCString(data, at: cursor + 8, maxLength: 16)
                    if segName == "__PAGEZERO" {
                        hasPageZero = true
                        pageZeroVMAddr = readUInt64LE(data, at: cursor + 24)
                        pageZeroVMSize = readUInt64LE(data, at: cursor + 32)
                    }
                }

            case UInt32(LC_ENCRYPTION_INFO_64):
                if cmdSize >= 20 {
                    let cryptID = readUInt32LE(data, at: cursor + 16)
                    if cryptID != 0 {
                        isEncrypted = true
                    }
                }

            case UInt32(LC_ENCRYPTION_INFO):
                if cmdSize >= 20 {
                    let cryptID = readUInt32LE(data, at: cursor + 16)
                    if cryptID != 0 {
                        isEncrypted = true
                    }
                }

            case UInt32(LC_ID_DYLIB):
                hasIdDylib = true
                if cmdSize >= 24 {
                    let strOffset = Int(readUInt32LE(data, at: cursor + 8))
                    idDylibName = readLoadCommandString(data, cmdStart: cursor, cmdSize: cmdSize, strOffset: strOffset)
                }

            case UInt32(LC_LOAD_DYLINKER):
                hasLoadDylinker = true

            case UInt32(LC_CODE_SIGNATURE):
                hasCodeSignature = true

            case UInt32(LC_MAIN):
                if cmdSize >= 16 {
                    mainEntryOffset = readUInt64LE(data, at: cursor + 8)
                }

            case UInt32(LC_BUILD_VERSION):
                if cmdSize >= 12 {
                    platform = readUInt32LE(data, at: cursor + 8)
                }
                if cmdSize >= 20 {
                    let parsedMinOS = readUInt32LE(data, at: cursor + 12)
                    let parsedSDK = readUInt32LE(data, at: cursor + 16)
                    if parsedMinOS != 0 {
                        minOSVersion = parsedMinOS
                    }
                    if parsedSDK != 0 {
                        sdkVersion = parsedSDK
                    }
                }

            case UInt32(LC_VERSION_MIN_IPHONEOS):
                if platform == nil {
                    platform = UInt32(PLATFORM_IOS)
                }
                if cmdSize >= 16 {
                    let parsedMinOS = readUInt32LE(data, at: cursor + 8)
                    let parsedSDK = readUInt32LE(data, at: cursor + 12)
                    if minOSVersion == nil && parsedMinOS != 0 {
                        minOSVersion = parsedMinOS
                    }
                    if sdkVersion == nil && parsedSDK != 0 {
                        sdkVersion = parsedSDK
                    }
                }

            case UInt32(LC_RPATH):
                if cmdSize >= 12 {
                    let strOffset = Int(readUInt32LE(data, at: cursor + 8))
                    if let path = readLoadCommandString(data, cmdStart: cursor, cmdSize: cmdSize, strOffset: strOffset) {
                        rpaths.append(path)
                        if isExecutablePathReference(path) {
                            execRefs.append(path)
                        }
                    }
                }

            default:
                if dylibLoadCommandTypes.contains(cmd), cmdSize >= 24 {
                    let strOffset = Int(readUInt32LE(data, at: cursor + 8))
                    if let path = readLoadCommandString(data, cmdStart: cursor, cmdSize: cmdSize, strOffset: strOffset) {
                        linkedDylibs.append(path)
                        if isExecutablePathReference(path) {
                            execRefs.append(path)
                        }
                    }
                }
            }

            cursor += cmdSize
        }

        let availablePadding = computeAvailableHeaderPadding(
            in: data,
            headerOffset: headerOffset,
            commandsStart: commandsStart,
            commandsEnd: commandsEnd,
            ncmds: ncmds,
            sliceEnd: sliceEnd
        )

        return MachOSliceInspection(
            offset: headerOffset,
            size: sliceSize,
            cpuSubtype: cpuSubtype,
            fileType: fileType,
            flags: flags,
            ncmds: ncmds,
            sizeofcmds: sizeofcmds,
            platform: platform,
            minOSVersion: minOSVersion,
            sdkVersion: sdkVersion,
            isEncrypted: isEncrypted,
            hasIdDylib: hasIdDylib,
            idDylibName: idDylibName,
            hasLoadDylinker: hasLoadDylinker,
            hasPageZero: hasPageZero,
            pageZeroVMAddr: pageZeroVMAddr,
            pageZeroVMSize: pageZeroVMSize,
            hasCodeSignature: hasCodeSignature,
            availableHeaderPadding: availablePadding,
            mainEntryOffset: mainEntryOffset,
            linkedDylibs: linkedDylibs,
            rpaths: rpaths,
            executablePathReferences: execRefs
        )
    }

    // MARK: - Main Executable & Bundle Patching

    /// Patches the guest's main executable and all embedded frameworks/dylibs inside `appBundleURL`,
    /// returning a full patch report including a deterministic SHA-256 hash of all Mach-O binaries.
    static func patchAppBundle(
        at appBundleURL: URL,
        executableName: String
    ) throws -> ContainerPatchReport {
        let mainExecURL = appBundleURL.appendingPathComponent(executableName)
        guard FileManager.default.fileExists(atPath: mainExecURL.path) else {
            throw ContainerError.missingExecutable(executableName)
        }

        var notes: [String] = []
        let mainResult = try patchMainExecutable(at: mainExecURL)
        notes.append(contentsOf: mainResult.notes)

        let embeddedBinaries = discoverEmbeddedMachOBinaries(
            in: appBundleURL,
            excludingMainExecutable: mainExecURL
        )
        var patchedEmbeddedCount = 0
        var totalExecPathRewrites = mainResult.rewrittenExecutablePathCount

        for binaryURL in embeddedBinaries {
            guard let info = try? inspect(binaryURL: binaryURL) else { continue }
            if info.isEncrypted {
                throw ContainerError.encryptedBinary(binaryURL.lastPathComponent)
            }
            if !info.executablePathReferences.isEmpty {
                let rewrites = try rewriteEmbeddedExecutablePaths(
                    binaryURL: binaryURL,
                    appBundleURL: appBundleURL,
                    references: info.executablePathReferences
                )
                if rewrites > 0 {
                    patchedEmbeddedCount += 1
                    totalExecPathRewrites += rewrites
                }
            }
        }

        let binaryHash = try computeBinaryTreeSHA256(
            appBundleURL: appBundleURL,
            mainExecutableURL: mainExecURL,
            embeddedBinaries: embeddedBinaries
        )

        return ContainerPatchReport(
            patchedAt: Date(),
            mainExecutableConvertedToDylib: mainResult.convertedToDylib,
            pageZeroShrunk: mainResult.pageZeroShrunk,
            rewrittenExecutablePathCount: totalExecPathRewrites,
            patchedEmbeddedBinaryCount: patchedEmbeddedCount,
            binaryTreeSHA256: binaryHash,
            notes: notes
        )
    }

    /// Patches a guest main executable in place across all ARM64 slices (`MH_EXECUTE` -> `MH_DYLIB`,
    /// sets `MH_NO_REEXPORTED_DYLIBS`, clears `MH_PIE`, shrinks `__PAGEZERO`, injects `LC_ID_DYLIB`,
    /// and rewrites `@executable_path/` references to `@loader_path/`).
    static func patchMainExecutable(
        at executableURL: URL
    ) throws -> (convertedToDylib: Bool, pageZeroShrunk: Bool, rewrittenExecutablePathCount: Int, notes: [String]) {
        let inspection = try inspect(binaryURL: executableURL)

        if inspection.isEncrypted {
            throw ContainerError.encryptedBinary(executableURL.lastPathComponent)
        }
        guard inspection.slices.allSatisfy({ $0.isExecutable || $0.isDylib }) else {
            throw ContainerError.patchFailed(
                "Unexpected Mach-O filetype (\(inspection.fileType)) for '\(executableURL.lastPathComponent)'."
            )
        }

        var data = try Data(contentsOf: executableURL)
        var notes: [String] = []
        var modified = false
        var convertedToDylib = inspection.slices.allSatisfy(\.isDylib)
        var pageZeroShrunk = inspection.slices.allSatisfy { slice in
            !slice.hasPageZero
                || (slice.pageZeroVMAddr == patchedPageZeroVMAddr && slice.pageZeroVMSize == patchedPageZeroVMSize)
        }
        var rewrittenPathCount = 0

        for (sliceIndex, slice) in inspection.slices.enumerated() {
            let headerOffset = slice.offset
            let sliceEnd = slice.offset + slice.size
            let sliceLabel = inspection.slices.count > 1 ? " [slice \(sliceIndex)]" : ""

            // 1. Ensure MH_DYLIB filetype, MH_NO_REEXPORTED_DYLIBS set, and MH_PIE cleared
            if slice.isExecutable {
                writeUInt32LE(UInt32(MH_DYLIB), into: &data, at: headerOffset + 12)
                convertedToDylib = true
                modified = true
                notes.append("Converted Mach-O header MH_EXECUTE → MH_DYLIB\(sliceLabel).")
            }

            let desiredFlags = (slice.flags | UInt32(MH_NO_REEXPORTED_DYLIBS)) & ~UInt32(MH_PIE)
            if desiredFlags != slice.flags {
                writeUInt32LE(desiredFlags, into: &data, at: headerOffset + 24)
                modified = true
                notes.append("Updated Mach-O flags (set MH_NO_REEXPORTED_DYLIBS, cleared MH_PIE)\(sliceLabel).")
            }

            // 2. Walk load commands inside this ARM64 slice
            let ncmds = Int(readUInt32LE(data, at: headerOffset + 16))
            let sizeofcmds = Int(readUInt32LE(data, at: headerOffset + 20))
            let commandsStart = headerOffset + MemoryLayout<mach_header_64>.size
            let commandsEnd = min(commandsStart + sizeofcmds, sliceEnd)

            var dylinkerCommand: (offset: Int, size: Int)?
            var cursor = commandsStart
            for _ in 0..<ncmds {
                guard cursor + 8 <= commandsEnd else { break }
                let cmd = readUInt32LE(data, at: cursor)
                let cmdSize = Int(readUInt32LE(data, at: cursor + 4))
                guard cmdSize >= 8, cursor + cmdSize <= commandsEnd else { break }

                if cmd == UInt32(LC_SEGMENT_64), cmdSize >= MemoryLayout<segment_command_64>.size {
                    let segName = readFixedCString(data, at: cursor + 8, maxLength: 16)
                    if segName == "__PAGEZERO" {
                        let currentVMAddr = readUInt64LE(data, at: cursor + 24)
                        let currentVMSize = readUInt64LE(data, at: cursor + 32)
                        if currentVMAddr != patchedPageZeroVMAddr || currentVMSize != patchedPageZeroVMSize {
                            writeUInt64LE(patchedPageZeroVMAddr, into: &data, at: cursor + 24)
                            writeUInt64LE(patchedPageZeroVMSize, into: &data, at: cursor + 32)
                            pageZeroShrunk = true
                            modified = true
                            notes.append("Shrunk __PAGEZERO to 0xFFFFC000 (16 KiB) for in-process dlopen\(sliceLabel).")
                        }
                    }
                } else if cmd == UInt32(LC_LOAD_DYLINKER) {
                    if dylinkerCommand == nil {
                        dylinkerCommand = (cursor, cmdSize)
                    }
                } else if cmd == UInt32(LC_RPATH) || dylibLoadCommandTypes.contains(cmd) {
                    let minSize = (cmd == UInt32(LC_RPATH)) ? 12 : 24
                    if cmdSize >= minSize {
                        let strOffset = Int(readUInt32LE(data, at: cursor + 8))
                        if let currentPath = readLoadCommandString(data, cmdStart: cursor, cmdSize: cmdSize, strOffset: strOffset),
                           isExecutablePathReference(currentPath) {
                            let rewritten = currentPath == executablePathToken
                                ? loaderPathToken
                                : loaderPathPrefix + currentPath.dropFirst(executablePathPrefix.count)
                            // @loader_path (12 bytes) is strictly shorter than @executable_path (16 bytes),
                            // so writing in-place and zero-padding the tail is always bounds-safe.
                            if writeLoadCommandStringInPlace(rewritten, into: &data, cmdStart: cursor, cmdSize: cmdSize, strOffset: strOffset) {
                                rewrittenPathCount += 1
                                modified = true
                            }
                        }
                    }
                }

                cursor += cmdSize
            }

            // 3. Inject LC_ID_DYLIB if missing (required by dyld for MH_DYLIB)
            if !slice.hasIdDylib {
                let installName = try insertOrReuseIdDylibCommand(
                    executableName: executableURL.lastPathComponent,
                    hasCodeSignature: slice.hasCodeSignature,
                    dylinkerCommand: dylinkerCommand,
                    into: &data,
                    headerOffset: headerOffset,
                    sliceEnd: sliceEnd
                )
                modified = true
                notes.append("Injected LC_ID_DYLIB (\(installName)) for dyld MH_DYLIB validation\(sliceLabel).")
            }
        }

        if rewrittenPathCount > 0 {
            notes.append("Rewrote \(rewrittenPathCount) @executable_path/ reference(s) to @loader_path/.")
        }

        if modified {
            try data.write(to: executableURL, options: .atomic)
        } else {
            notes.append("Executable was already patched for container execution.")
        }

        // 4. Re-verify on disk that every ARM64 slice is a valid container-patched MH_DYLIB with LC_ID_DYLIB
        let verified = try inspect(binaryURL: executableURL)
        guard verified.isAlreadyContainerPatched && verified.hasIdDylib else {
            throw ContainerError.patchFailed(
                "Post-patch verification failed for '\(executableURL.lastPathComponent)' (\(verified.diagnosticSummary))."
            )
        }

        return (convertedToDylib, pageZeroShrunk, rewrittenPathCount, notes)
    }

    // MARK: - Binary Tree Hashing & Discovery

    /// Computes a deterministic SHA-256 fingerprint across the main executable and all embedded Mach-O binaries.
    static func computeBinaryTreeSHA256(
        appBundleURL: URL,
        executableName: String
    ) throws -> String {
        let mainExecURL = appBundleURL.appendingPathComponent(executableName)
        guard FileManager.default.fileExists(atPath: mainExecURL.path) else {
            throw ContainerError.missingExecutable(executableName)
        }
        let embedded = discoverEmbeddedMachOBinaries(
            in: appBundleURL,
            excludingMainExecutable: mainExecURL
        )
        return try computeBinaryTreeSHA256(
            appBundleURL: appBundleURL,
            mainExecutableURL: mainExecURL,
            embeddedBinaries: embedded
        )
    }

    static func discoverEmbeddedMachOBinaries(
        in appBundleURL: URL,
        excludingMainExecutable mainExecutableURL: URL
    ) -> [URL] {
        let fm = FileManager.default
        let standardizedMain = mainExecutableURL.standardizedFileURL.path
        var results: [URL] = []

        guard let enumerator = fm.enumerator(
            at: appBundleURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true else {
                continue
            }

            let standardized = fileURL.standardizedFileURL.path
            if standardized == standardizedMain { continue }

            let ext = fileURL.pathExtension.lowercased()
            let parentExt = fileURL.deletingLastPathComponent().pathExtension.lowercased()
            let candidate = (ext == "dylib")
                || (ext.isEmpty && (parentExt == "framework" || parentExt == "bundle"))
                || (ext == "so")
            guard candidate else { continue }

            if hasMachOMagic(at: fileURL) {
                results.append(fileURL)
            }
        }

        return results.sorted { $0.path < $1.path }
    }

    static func sha256OfFile(at url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Private Helpers

    /// Inserts an `LC_ID_DYLIB` load command at the start of the slice's load command table
    /// (matching `dylibify` / LiveContainer) using existing `__TEXT` header padding, or reuses
    /// an existing `LC_LOAD_DYLINKER` load command in-place when header padding is exhausted.
    private static func insertOrReuseIdDylibCommand(
        executableName: String,
        hasCodeSignature: Bool,
        dylinkerCommand: (offset: Int, size: Int)?,
        into data: inout Data,
        headerOffset: Int,
        sliceEnd: Int
    ) throws -> String {
        let ncmds = Int(readUInt32LE(data, at: headerOffset + 16))
        let sizeofcmds = Int(readUInt32LE(data, at: headerOffset + 20))
        let commandsStart = headerOffset + MemoryLayout<mach_header_64>.size
        let commandsEnd = commandsStart + sizeofcmds

        guard commandsEnd <= sliceEnd else {
            throw ContainerError.malformedMachO("Load commands exceed slice bounds in '\(executableName)'.")
        }

        let rawPadding = computeAvailableHeaderPadding(
            in: data,
            headerOffset: headerOffset,
            commandsStart: commandsStart,
            commandsEnd: commandsEnd,
            ncmds: ncmds,
            sliceEnd: sliceEnd
        )
        // Reserve 16 bytes for Zsign's LC_CODE_SIGNATURE if not yet present (matching LCMachOUtils.m).
        let reservedForCodeSig = hasCodeSignature ? 0 : 16
        let availablePadding = max(0, rawPadding - reservedForCodeSig)

        let preferredName = executableName.isEmpty ? "a" : executableName
        let preferredCmd = buildIdDylibCommand(installName: preferredName)

        // 1. Primary path: insert LC_ID_DYLIB at index 0 using free Mach-O header padding.
        if preferredCmd.count <= availablePadding && commandsEnd + preferredCmd.count <= sliceEnd {
            let cmdSize = preferredCmd.count
            let existingCommands = data.subdata(in: commandsStart..<commandsEnd)
            data.replaceSubrange(commandsStart..<(commandsStart + cmdSize), with: preferredCmd)
            data.replaceSubrange((commandsStart + cmdSize)..<(commandsEnd + cmdSize), with: existingCommands)

            writeUInt32LE(UInt32(ncmds + 1), into: &data, at: headerOffset + 16)
            writeUInt32LE(UInt32(sizeofcmds + cmdSize), into: &data, at: headerOffset + 20)
            return preferredName
        }

        // 2. Fallback path (LiveContainer #1042): reuse LC_LOAD_DYLINKER in-place (0 extra bytes required).
        if let dylinker = dylinkerCommand,
           dylinker.size >= 28,
           dylinker.offset >= commandsStart,
           dylinker.offset + dylinker.size <= commandsEnd {
            let maxNameBytes = dylinker.size - 24
            let utf8 = Array(preferredName.utf8.prefix(max(1, maxNameBytes - 1)))
            let truncatedName = String(decoding: utf8, as: UTF8.self)

            var replacement = Data(count: dylinker.size)
            writeUInt32LE(UInt32(LC_ID_DYLIB), into: &replacement, at: 0)
            writeUInt32LE(UInt32(dylinker.size), into: &replacement, at: 4)
            writeUInt32LE(24, into: &replacement, at: 8)               // dylib.name.offset
            writeUInt32LE(2, into: &replacement, at: 12)               // dylib.timestamp
            writeUInt32LE(0x0001_0000, into: &replacement, at: 16)     // dylib.current_version (1.0.0)
            writeUInt32LE(0x0001_0000, into: &replacement, at: 20)     // dylib.compatibility_version (1.0.0)
            for (index, byte) in utf8.enumerated() {
                replacement[24 + index] = byte
            }
            replacement[24 + utf8.count] = 0

            data.replaceSubrange(dylinker.offset..<(dylinker.offset + dylinker.size), with: replacement)
            return "\(truncatedName) [reused LC_LOAD_DYLINKER]"
        }

        // 3. Last-resort compact name ("a", 32 bytes) if raw padding allows it.
        let minimalCmd = buildIdDylibCommand(installName: "a")
        if minimalCmd.count <= availablePadding && commandsEnd + minimalCmd.count <= sliceEnd {
            let cmdSize = minimalCmd.count
            let existingCommands = data.subdata(in: commandsStart..<commandsEnd)
            data.replaceSubrange(commandsStart..<(commandsStart + cmdSize), with: minimalCmd)
            data.replaceSubrange((commandsStart + cmdSize)..<(commandsEnd + cmdSize), with: existingCommands)

            writeUInt32LE(UInt32(ncmds + 1), into: &data, at: headerOffset + 16)
            writeUInt32LE(UInt32(sizeofcmds + cmdSize), into: &data, at: headerOffset + 20)
            return "a"
        }

        throw ContainerError.patchFailed(
            "Insufficient Mach-O header padding (\(availablePadding) bytes free, raw=\(rawPadding)) and no LC_LOAD_DYLINKER to reuse for LC_ID_DYLIB in '\(executableName)'."
        )
    }

    private static func buildIdDylibCommand(installName: String) -> Data {
        let headerSize = 24 // sizeof(struct dylib_command)
        let nameUTF8 = Array(installName.utf8)
        let rawSize = headerSize + nameUTF8.count + 1 // include NUL terminator
        let alignedSize = (rawSize + 7) & ~7

        var bytes = Data(count: alignedSize)
        writeUInt32LE(UInt32(LC_ID_DYLIB), into: &bytes, at: 0)
        writeUInt32LE(UInt32(alignedSize), into: &bytes, at: 4)
        writeUInt32LE(UInt32(headerSize), into: &bytes, at: 8)     // dylib.name.offset
        writeUInt32LE(2, into: &bytes, at: 12)                     // dylib.timestamp
        writeUInt32LE(0x0001_0000, into: &bytes, at: 16)           // dylib.current_version (1.0.0)
        writeUInt32LE(0x0001_0000, into: &bytes, at: 20)           // dylib.compatibility_version (1.0.0)

        for (index, byte) in nameUTF8.enumerated() {
            bytes[headerSize + index] = byte
        }
        return bytes
    }

    /// Computes how many unused header-padding bytes lie between the end of load commands
    /// and the earliest section or segment payload inside the ARM64 slice.
    private static func computeAvailableHeaderPadding(
        in data: Data,
        headerOffset: Int,
        commandsStart: Int,
        commandsEnd: Int,
        ncmds: Int,
        sliceEnd: Int
    ) -> Int {
        let sliceSize = sliceEnd - headerOffset
        var firstDataOffset = sliceSize

        var cursor = commandsStart
        for _ in 0..<ncmds {
            guard cursor + 8 <= commandsEnd else { break }
            let cmd = readUInt32LE(data, at: cursor)
            let cmdSize = Int(readUInt32LE(data, at: cursor + 4))
            guard cmdSize >= 8, cursor + cmdSize <= commandsEnd else { break }

            if cmd == UInt32(LC_SEGMENT_64), cmdSize >= MemoryLayout<segment_command_64>.size {
                let fileoff = readUInt64LE(data, at: cursor + 40)
                let filesize = readUInt64LE(data, at: cursor + 48)
                let nsects = Int(readUInt32LE(data, at: cursor + 64))

                if fileoff > 0, filesize > 0, fileoff < UInt64(firstDataOffset) {
                    firstDataOffset = Int(fileoff)
                }

                let sectionSize = MemoryLayout<section_64>.size // 80 bytes
                var sectCursor = cursor + MemoryLayout<segment_command_64>.size
                for _ in 0..<nsects {
                    guard sectCursor + sectionSize <= cursor + cmdSize else { break }
                    let sectOffset = readUInt32LE(data, at: sectCursor + 48)
                    let sectFlags = readUInt32LE(data, at: sectCursor + 64)
                    let sectType = sectFlags & UInt32(SECTION_TYPE)
                    let isZeroFill = (sectType == UInt32(S_ZEROFILL))
                        || (sectType == UInt32(S_GB_ZEROFILL))
                        || (sectType == UInt32(S_THREAD_LOCAL_ZEROFILL))

                    if !isZeroFill, sectOffset > 0, Int(sectOffset) < firstDataOffset {
                        firstDataOffset = Int(sectOffset)
                    }
                    sectCursor += sectionSize
                }
            }

            cursor += cmdSize
        }

        let firstDataAbsolute = headerOffset + firstDataOffset
        return max(0, firstDataAbsolute - commandsEnd)
    }

    private static func rewriteEmbeddedExecutablePaths(
        binaryURL: URL,
        appBundleURL: URL,
        references: [String]
    ) throws -> Int {
        guard !references.isEmpty else { return 0 }

        let appComponents = appBundleURL.standardizedFileURL.pathComponents
        let binaryDirComponents = binaryURL.deletingLastPathComponent().standardizedFileURL.pathComponents
        let relativeDirComponents: [String]
        if binaryDirComponents.count >= appComponents.count {
            relativeDirComponents = Array(binaryDirComponents.dropFirst(appComponents.count))
        } else {
            relativeDirComponents = []
        }

        func loaderRelativePath(for executableRef: String) -> String {
            let suffix: String
            if executableRef == executablePathToken {
                suffix = ""
            } else if executableRef.hasPrefix(executablePathPrefix) {
                suffix = String(executableRef.dropFirst(executablePathPrefix.count))
            } else {
                return executableRef
            }

            let targetComponents = suffix
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)

            var commonPrefix = 0
            while commonPrefix < relativeDirComponents.count,
                  commonPrefix < targetComponents.count,
                  relativeDirComponents[commonPrefix] == targetComponents[commonPrefix] {
                commonPrefix += 1
            }

            let upCount = relativeDirComponents.count - commonPrefix
            let tail = Array(targetComponents.dropFirst(commonPrefix))
            let combined = Array(repeating: "..", count: upCount) + tail
            if combined.isEmpty {
                return loaderPathToken
            }
            return loaderPathPrefix + combined.joined(separator: "/")
        }

        var data = try Data(contentsOf: binaryURL)
        let located = try locateARM64Slices(in: data, binaryName: binaryURL.lastPathComponent)
        var rewriteCount = 0
        var modified = false
        var fallbackDylibPairs: [(old: String, new: String)] = []

        for slice in located.slices {
            let headerOffset = slice.offset
            let sliceEnd = slice.offset + slice.size
            guard headerOffset + MemoryLayout<mach_header_64>.size <= data.count,
                  sliceEnd <= data.count,
                  readUInt32LE(data, at: headerOffset) == MH_MAGIC_64 else {
                continue
            }

            let ncmds = Int(readUInt32LE(data, at: headerOffset + 16))
            let sizeofcmds = Int(readUInt32LE(data, at: headerOffset + 20))
            let commandsStart = headerOffset + MemoryLayout<mach_header_64>.size
            let commandsEnd = min(commandsStart + sizeofcmds, sliceEnd)

            var cursor = commandsStart
            for _ in 0..<ncmds {
                guard cursor + 8 <= commandsEnd else { break }
                let cmd = readUInt32LE(data, at: cursor)
                let cmdSize = Int(readUInt32LE(data, at: cursor + 4))
                guard cmdSize >= 8, cursor + cmdSize <= commandsEnd else { break }

                if cmd == UInt32(LC_RPATH) || dylibLoadCommandTypes.contains(cmd) {
                    let minSize = (cmd == UInt32(LC_RPATH)) ? 12 : 24
                    if cmdSize >= minSize {
                        let strOffset = Int(readUInt32LE(data, at: cursor + 8))
                        if let currentPath = readLoadCommandString(data, cmdStart: cursor, cmdSize: cmdSize, strOffset: strOffset),
                           isExecutablePathReference(currentPath) {
                            let newPath = loaderRelativePath(for: currentPath)
                            if writeLoadCommandStringInPlace(newPath, into: &data, cmdStart: cursor, cmdSize: cmdSize, strOffset: strOffset) {
                                rewriteCount += 1
                                modified = true
                            } else if dylibLoadCommandTypes.contains(cmd) {
                                fallbackDylibPairs.append((currentPath, newPath))
                            }
                        }
                    }
                }

                cursor += cmdSize
            }
        }

        if modified {
            try data.write(to: binaryURL, options: .atomic)
        }

        if !fallbackDylibPairs.isEmpty {
            var seen: Set<String> = []
            for pair in fallbackDylibPairs where seen.insert(pair.old).inserted {
                if Zsign.changeDylibPath(appExecutable: binaryURL.path, for: pair.old, with: pair.new) {
                    rewriteCount += 1
                }
            }
        }

        return rewriteCount
    }

    private static func computeBinaryTreeSHA256(
        appBundleURL: URL,
        mainExecutableURL: URL,
        embeddedBinaries: [URL]
    ) throws -> String {
        var hasher = SHA256()
        let basePath = appBundleURL.standardizedFileURL.path
        let allBinaries = ([mainExecutableURL] + embeddedBinaries).sorted { $0.path < $1.path }

        for url in allBinaries {
            let relative = url.standardizedFileURL.path.replacingOccurrences(of: basePath, with: "")
            hasher.update(data: Data(relative.utf8))
            hasher.update(data: Data([0x00]))
            let fileData = try Data(contentsOf: url, options: .mappedIfSafe)
            hasher.update(data: fileData)
            hasher.update(data: Data([0x00]))
        }

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hasMachOMagic(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        let le = readUInt32LE(header, at: 0)
        return le == MH_MAGIC_64 || le == FAT_MAGIC || le == FAT_CIGAM || le == FAT_MAGIC_64 || le == FAT_CIGAM_64
    }

    private static func locateARM64Slices(
        in data: Data,
        binaryName: String
    ) throws -> (slices: [(offset: Int, size: Int)], isUniversal: Bool) {
        let magicLE = readUInt32LE(data, at: 0)

        if magicLE == MH_MAGIC_64 {
            let cpuType = readUInt32LE(data, at: 4)
            guard cpuType == arm64CPUType else {
                throw ContainerError.unsupportedArchitecture("'\(binaryName)' is not an ARM64 binary (cpuType=0x\(String(cpuType, radix: 16))).")
            }
            return ([(0, data.count)], false)
        }

        if magicLE == FAT_MAGIC || magicLE == FAT_CIGAM {
            let isBigEndian = (magicLE == FAT_CIGAM)
            let archCount = Int(isBigEndian ? readUInt32BE(data, at: 4) : readUInt32LE(data, at: 4))
            var slices: [(offset: Int, size: Int)] = []
            var offset = 8
            for _ in 0..<archCount {
                guard offset + 20 <= data.count else { break }
                let cpuType = isBigEndian ? readUInt32BE(data, at: offset) : readUInt32LE(data, at: offset)
                let sliceOffset = Int(isBigEndian ? readUInt32BE(data, at: offset + 8) : readUInt32LE(data, at: offset + 8))
                let sliceSize = Int(isBigEndian ? readUInt32BE(data, at: offset + 12) : readUInt32LE(data, at: offset + 12))
                if cpuType == arm64CPUType {
                    slices.append((sliceOffset, sliceSize))
                }
                offset += 20
            }
            guard !slices.isEmpty else {
                throw ContainerError.unsupportedArchitecture("Universal binary '\(binaryName)' does not contain an ARM64 slice.")
            }
            return (slices, true)
        }

        if magicLE == FAT_MAGIC_64 || magicLE == FAT_CIGAM_64 {
            let isBigEndian = (magicLE == FAT_CIGAM_64)
            let archCount = Int(isBigEndian ? readUInt32BE(data, at: 4) : readUInt32LE(data, at: 4))
            var slices: [(offset: Int, size: Int)] = []
            var offset = 8
            for _ in 0..<archCount {
                guard offset + 32 <= data.count else { break }
                let cpuType = isBigEndian ? readUInt32BE(data, at: offset) : readUInt32LE(data, at: offset)
                let sliceOffset = Int(isBigEndian ? readUInt64BE(data, at: offset + 8) : readUInt64LE(data, at: offset + 8))
                let sliceSize = Int(isBigEndian ? readUInt64BE(data, at: offset + 16) : readUInt64LE(data, at: offset + 16))
                if cpuType == arm64CPUType {
                    slices.append((sliceOffset, sliceSize))
                }
                offset += 32
            }
            guard !slices.isEmpty else {
                throw ContainerError.unsupportedArchitecture("Universal 64-bit binary '\(binaryName)' does not contain an ARM64 slice.")
            }
            return (slices, true)
        }

        throw ContainerError.malformedMachO("Unrecognized Mach-O magic 0x\(String(magicLE, radix: 16)) in '\(binaryName)'.")
    }

    private static func readFixedCString(_ data: Data, at offset: Int, maxLength: Int) -> String {
        let end = min(offset + maxLength, data.count)
        guard offset < end else { return "" }
        let slice = data[offset..<end]
        let nullIndex = slice.firstIndex(of: 0) ?? end
        return String(decoding: data[offset..<nullIndex], as: UTF8.self)
    }

    private static func readLoadCommandString(
        _ data: Data,
        cmdStart: Int,
        cmdSize: Int,
        strOffset: Int
    ) -> String? {
        guard strOffset >= 8, strOffset < cmdSize else { return nil }
        let start = cmdStart + strOffset
        let end = min(cmdStart + cmdSize, data.count)
        guard start < end else { return nil }
        let slice = data[start..<end]
        let nullIndex = slice.firstIndex(of: 0) ?? end
        return String(decoding: data[start..<nullIndex], as: UTF8.self)
    }

    private static func writeLoadCommandStringInPlace(
        _ value: String,
        into data: inout Data,
        cmdStart: Int,
        cmdSize: Int,
        strOffset: Int
    ) -> Bool {
        let utf8 = Array(value.utf8)
        let available = cmdSize - strOffset
        guard strOffset >= 8, utf8.count + 1 <= available else { return false }

        let start = cmdStart + strOffset
        guard start + available <= data.count else { return false }

        for (index, byte) in utf8.enumerated() {
            data[start + index] = byte
        }
        for padIndex in (start + utf8.count)..<(start + available) {
            data[padIndex] = 0
        }
        return true
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(data, at: offset))
        let hi = UInt64(readUInt32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, at: offset))
        let lo = UInt64(readUInt32BE(data, at: offset + 4))
        return (hi << 32) | lo
    }

    private static func writeUInt32LE(_ value: UInt32, into data: inout Data, at offset: Int) {
        data[offset] = UInt8(truncatingIfNeeded: value)
        data[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        data[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        data[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    private static func writeUInt64LE(_ value: UInt64, into data: inout Data, at offset: Int) {
        writeUInt32LE(UInt32(truncatingIfNeeded: value), into: &data, at: offset)
        writeUInt32LE(UInt32(truncatingIfNeeded: value >> 32), into: &data, at: offset + 4)
    }
}
