// 最小 ZIP 读取器：iOS 没有系统解压命令，这里只做「查看」需要的只读解包。
// 支持 stored / deflate 两种方法，拒绝路径穿越、绝对路径与符号链接条目。

import Foundation
import Compression

struct ZipArchive {
    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
        let isDirectory: Bool
        let isSymlink: Bool
    }

    enum ZipError: LocalizedError {
        case unreadable
        case notZip
        case zip64Unsupported
        case unsafePath(String)
        case unsupportedMethod(UInt16)
        case corrupt

        var errorDescription: String? {
            switch self {
            case .unreadable: return "读不到这个压缩包。"
            case .notZip: return "这个文件不是有效的 ZIP 压缩包。"
            case .zip64Unsupported: return "暂不支持 ZIP64 格式的压缩包。"
            case .unsafePath(let name): return "压缩包里有不安全的路径（\(name)），已取消解压。"
            case .unsupportedMethod(let m): return "压缩包使用了不支持的压缩方式（\(m)）。"
            case .corrupt: return "压缩包内容损坏，无法解压。"
            }
        }
    }

    private let data: Data

    init(url: URL) throws {
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw ZipError.unreadable
        }
        guard data.count >= 22 else { throw ZipError.notZip }
    }

    /// 中央目录里的全部条目（含目录项）。
    func entries() throws -> [Entry] {
        let eocd = try findEndOfCentralDirectory()
        let count = Int(data.le16(eocd + 10))
        let directorySize = Int(data.le32(eocd + 12))
        var offset = Int(data.le32(eocd + 16))
        guard count != 0xFFFF, directorySize != 0xFFFF_FFFF, offset != 0xFFFF_FFFF else {
            throw ZipError.zip64Unsupported
        }
        guard offset >= 0, offset + directorySize <= data.count else { throw ZipError.corrupt }

        var result: [Entry] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            guard offset + 46 <= data.count, data.le32(offset) == 0x0201_4B50 else {
                throw ZipError.corrupt
            }
            let madeBy = data.le16(offset + 4)
            let method = data.le16(offset + 10)
            let compressedSize = Int(data.le32(offset + 20))
            let uncompressedSize = Int(data.le32(offset + 24))
            let nameLength = Int(data.le16(offset + 28))
            let extraLength = Int(data.le16(offset + 30))
            let commentLength = Int(data.le16(offset + 32))
            let externalAttributes = data.le32(offset + 38)
            let localOffset = Int(data.le32(offset + 42))
            let nameStart = offset + 46
            guard nameStart + nameLength <= data.count else { throw ZipError.corrupt }
            let nameData = data.subdata(in: nameStart..<(nameStart + nameLength))
            let name = String(data: nameData, encoding: .utf8)
                ?? String(decoding: nameData, as: UTF8.self)

            // 高字节是宿主系统：3 表示 Unix，此时 externalAttributes 高位是文件模式。
            let hostIsUnix = (madeBy >> 8) == 3
            let mode = (externalAttributes >> 16) & 0xF000
            let isSymlink = hostIsUnix && mode == 0xA000
            let isDirectory = name.hasSuffix("/") || (hostIsUnix && mode == 0x4000)

            result.append(Entry(
                name: name,
                method: method,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localOffset,
                isDirectory: isDirectory,
                isSymlink: isSymlink
            ))
            offset = nameStart + nameLength + extraLength + commentLength
        }
        return result
    }

    /// 解压到指定目录，返回解出的普通文件（按路径排序）。
    func extractAll(to directory: URL) throws -> [URL] {
        let fm = FileManager.default
        var files: [URL] = []
        for entry in try entries() where !entry.isDirectory {
            if entry.isSymlink {
                throw ZipError.unsafePath(entry.name)
            }
            let relative = try safeRelativePath(entry.name)
            let dest = relative.reduce(directory) { $0.appendingPathComponent($1) }
            try fm.createDirectory(
                at: dest.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let payload = try extract(entry)
            do {
                try payload.write(to: dest, options: .atomic)
            } catch {
                throw ZipError.corrupt
            }
            files.append(dest)
        }
        return files.sorted { $0.path < $1.path }
    }

    /// 取出单个条目的原始内容。
    func extract(_ entry: Entry) throws -> Data {
        let header = entry.localHeaderOffset
        guard header + 30 <= data.count, data.le32(header) == 0x0403_4B50 else {
            throw ZipError.corrupt
        }
        let nameLength = Int(data.le16(header + 26))
        let extraLength = Int(data.le16(header + 28))
        let start = header + 30 + nameLength + extraLength
        guard entry.compressedSize >= 0, start + entry.compressedSize <= data.count else {
            throw ZipError.corrupt
        }
        let payload = data.subdata(in: start..<(start + entry.compressedSize))
        switch entry.method {
        case 0:
            return payload
        case 8:
            let output = try inflate(payload, expectedSize: entry.uncompressedSize)
            if entry.uncompressedSize > 0, output.count != entry.uncompressedSize {
                // 大小不一致说明包体被截断或 CRC 不符，宁可报错也不返回半截内容。
                throw ZipError.corrupt
            }
            return output
        default:
            throw ZipError.unsupportedMethod(entry.method)
        }
    }

    // MARK: - 内部

    private func findEndOfCentralDirectory() throws -> Int {
        let signature: UInt32 = 0x0605_4B50
        let maxBack = min(data.count, 65_557)
        var index = data.count - 22
        let lowerBound = data.count - maxBack
        while index >= lowerBound {
            if data.le32(index) == signature {
                return index
            }
            index -= 1
        }
        throw ZipError.notZip
    }

    private func safeRelativePath(_ name: String) throws -> [String] {
        let normalized = name.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.hasPrefix("/"), !normalized.contains("\u{0}") else {
            throw ZipError.unsafePath(name)
        }
        let parts = normalized.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else {
            throw ZipError.unsafePath(name)
        }
        if parts.contains(where: { $0.isEmpty }) { throw ZipError.unsafePath(name) }
        return parts
    }

    /// 用 Compression 的 raw DEFLATE 解压：体积已知，整块解码即可。
    private func inflate(_ source: Data, expectedSize: Int) throws -> Data {
        guard expectedSize > 0 else { return Data() }
        if source.isEmpty { throw ZipError.corrupt }
        var output = Data(count: expectedSize)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            source.withUnsafeBytes { src -> Int in
                guard let destination = dst.bindMemory(to: UInt8.self).baseAddress,
                      let input = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    destination, expectedSize, input, source.count, nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { throw ZipError.corrupt }
        if written < expectedSize { output.removeSubrange(written..<expectedSize) }
        return output
    }
}
private extension Data {
    func le16(_ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        return UInt16(self[startIndex + offset])
            | (UInt16(self[startIndex + offset + 1]) << 8)
    }

    func le32(_ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        let b0 = UInt32(self[startIndex + offset])
        let b1 = UInt32(self[startIndex + offset + 1]) << 8
        let b2 = UInt32(self[startIndex + offset + 2]) << 16
        let b3 = UInt32(self[startIndex + offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }
}