import Foundation

/// 轻量 OLE2 / CFBF（Compound File Binary Format）读取器。
/// 仅需从 .doc 中取出 WordDocument / 0Table / 1Table 三个流，故只实现顺序读所需部分：
/// 头 -> FAT -> 目录项 -> 普通流链 + MiniFAT + Mini 流链。
enum OLE2Reader {

    private static let headerSize = 512
    private static let freeSector: UInt32 = 0xFFFFFFFF
    private static let endOfChain: UInt32 = 0xFFFFFFFE
    private static let fatSector: UInt32 = 0xFFFFFFFD
    private static let maxSector: UInt32 = 0xFFFFFFFA

    struct Stream {
        let name: String
        let data: [UInt8]
    }

    private struct DirEntry {
        let name: String
        let objType: UInt8
        let startSector: UInt32
        let size: UInt64
        let left: UInt32
        let right: UInt32
        let child: UInt32
    }

    static func read(data: [UInt8]) throws -> [String: [UInt8]] {
        guard data.count >= headerSize else { throw DOCError.format("OLE2 文件过小") }
        // 签名 D0 CF 11 E0 A1 B1 1A E1
        let sig: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
        guard Array(data[0..<8]) == sig else { throw DOCError.format("不是 OLE2 复合文档") }

        let sectorShift = Int(u16(data, 30))          // 通常 9 -> 512
        let miniSectorShift = Int(u16(data, 32))      // 通常 6 -> 64
        let sectorSize = 1 << sectorShift
        let miniSectorSize = 1 << miniSectorShift
        guard sectorSize == 512 || sectorSize == 4096 else {
            throw DOCError.format("不支持的扇区大小 \(sectorSize)")
        }

        let numFATSectors = Int(u32(data, 44))
        let firstDirSector = u32(data, 48)
        let miniStreamCutoff = u32(data, 56)
        let firstMiniFATSector = u32(data, 60)
        let numMiniFATSectors = Int(u32(data, 64))
        let firstDIFATSector = u32(data, 68)
        let numDIFATSectors = Int(u32(data, 72))

        // 收集 FAT 扇区号：头里 109 个 DIFAT 项 + DIFAT 扇区链
        var fatSectorIDs: [UInt32] = []
        for i in 0..<109 {
            let sid = u32(data, 76 + i * 4)
            if sid < maxSector { fatSectorIDs.append(sid) }
        }
        // DIFAT 链（大文件才有）
        var difatSector = firstDIFATSector
        var difatGuard = 0
        while difatSector < maxSector && difatGuard < numDIFATSectors + 4 {
            let entriesPerSector = sectorSize / 4 - 1
            let base = sectorOffset(difatSector, sectorSize: sectorSize)
            guard base + sectorSize <= data.count else { break }
            for i in 0..<entriesPerSector {
                let sid = u32(data, base + i * 4)
                if sid < maxSector { fatSectorIDs.append(sid) }
            }
            difatSector = u32(data, base + entriesPerSector * 4)
            difatGuard += 1
        }
        if fatSectorIDs.count > numFATSectors { fatSectorIDs = Array(fatSectorIDs.prefix(numFATSectors)) }

        // 读取 FAT：把所有 FAT 扇区按 FAT 顺序拼起来
        var fat: [UInt32] = []
        fat.reserveCapacity(fatSectorIDs.count * (sectorSize / 4))
        for sid in fatSectorIDs {
            let base = sectorOffset(sid, sectorSize: sectorSize)
            guard base + sectorSize <= data.count else { continue }
            for i in 0..<(sectorSize / 4) {
                fat.append(u32(data, base + i * 4))
            }
        }
        guard !fat.isEmpty else { throw DOCError.format("FAT 为空") }

        // 目录流 -> 目录项
        let dirData = readChain(firstDirSector, fat: fat, data: data, sectorSize: sectorSize)
        var dirs: [DirEntry] = []
        var off = 0
        while off + 128 <= dirData.count {
            let entry = parseDirEntry(Array(dirData[off..<(off + 128)]))
            if entry.objType == 0 { off += 128; continue }   // 未使用
            dirs.append(entry)
            off += 128
        }

        // 找 root entry 获取 mini 流
        guard let root = dirs.first(where: { $0.objType == 5 }) else {
            throw DOCError.format("缺少 Root Entry")
        }
        let miniStreamData = readChain(root.startSector, fat: fat, data: data, sectorSize: sectorSize)

        // MiniFAT
        var miniFAT: [UInt32] = []
        if firstMiniFATSector < maxSector {
            let miniFATData = readChain(firstMiniFATSector, fat: fat, data: data, sectorSize: sectorSize)
            var i = 0
            while i + 4 <= miniFATData.count {
                miniFAT.append(u32(miniFATData, i)); i += 4
            }
        }

        // 取所有流
        var result: [String: [UInt8]] = [:]
        for dir in dirs where dir.objType == 2 {    // stream
            let size = Int(dir.size)
            let streamData: [UInt8]
            if UInt32(dir.size) < miniStreamCutoff {
                // mini 流
                streamData = readMiniChain(dir.startSector, miniFAT: miniFAT,
                                           miniStream: miniStreamData,
                                           miniSectorSize: miniSectorSize, size: size)
            } else {
                streamData = Array(readChain(dir.startSector, fat: fat, data: data, sectorSize: sectorSize).prefix(size))
            }
            result[dir.name] = streamData
        }
        return result
    }

    private static func sectorOffset(_ sid: UInt32, sectorSize: Int) -> Int {
        headerSize + Int(sid) * sectorSize
    }

    private static func readChain(_ start: UInt32, fat: [UInt32], data: [UInt8], sectorSize: Int) -> [UInt8] {
        var out: [UInt8] = []
        var sid = start
        var guardCount = 0
        while sid < maxSector, guardCount < fat.count + 8 {
            let base = sectorOffset(sid, sectorSize: sectorSize)
            guard base + sectorSize <= data.count else { break }
            out.append(contentsOf: data[base..<(base + sectorSize)])
            guard Int(sid) < fat.count else { break }
            sid = fat[Int(sid)]
            guardCount += 1
        }
        return out
    }

    private static func readMiniChain(_ start: UInt32, miniFAT: [UInt32], miniStream: [UInt8],
                                      miniSectorSize: Int, size: Int) -> [UInt8] {
        var out: [UInt8] = []
        var sid = start
        var guardCount = 0
        while sid < maxSector, guardCount < miniFAT.count + 8, out.count < size {
            let base = Int(sid) * miniSectorSize
            guard base + miniSectorSize <= miniStream.count else { break }
            out.append(contentsOf: miniStream[base..<(base + miniSectorSize)])
            guard Int(sid) < miniFAT.count else { break }
            sid = miniFAT[Int(sid)]
            guardCount += 1
        }
        return Array(out.prefix(size))
    }

    private static func parseDirEntry(_ b: [UInt8]) -> DirEntry {
        // 名字：UTF-16LE，字节长度在 0x40（含结尾的 0x0000）
        let nameLen = Int(u16(b, 0x40))
        let take = max(0, min(nameLen - 2, 64))   // 去掉结尾 \0
        var nameBytes: [UInt8] = []
        nameBytes.reserveCapacity(take)
        for i in 0..<take { nameBytes.append(b[i]) }
        let name = String(bytes: nameBytes, encoding: .utf16LittleEndian) ?? ""
        let objType = b[0x42]
        let left = u32(b, 0x44)
        let right = u32(b, 0x48)
        let child = u32(b, 0x4C)
        let startSector = u32(b, 0x74)
        let sizeLow = u32(b, 0x78)
        let sizeHigh = u32(b, 0x7C)
        let size = UInt64(sizeLow) | (UInt64(sizeHigh) << 32)
        return DirEntry(name: name, objType: objType, startSector: startSector,
                        size: size, left: left, right: right, child: child)
    }

    private static func u16(_ d: [UInt8], _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }
    private static func u32(_ d: [UInt8], _ o: Int) -> UInt32 {
        UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
    }
}

enum DOCError: LocalizedError {
    case format(String)
    var errorDescription: String? {
        switch self {
        case .format(let m): return "DOC 解析失败：\(m)"
        }
    }
}
