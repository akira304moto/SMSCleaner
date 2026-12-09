import Foundation

// MARK: - 零拷贝 attributedBody (typedstream) 纯文本提取

enum TypedStreamParser {
    private static let markerBytes: [UInt8] = Array("NSString".utf8)

    static func extractText(bytes ptr: UnsafeRawPointer, count: Int) -> String? {
        guard count > markerBytes.count + 4 else { return nil }
        let buf = UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: count)

        guard let found = markerBytes.withUnsafeBufferPointer({ mBuf -> UnsafeMutableRawPointer? in
            guard let mBase = mBuf.baseAddress else { return nil }
            return memmem(ptr, count, mBase, mBuf.count)
        }) else {
            return nil
        }

        let idx = ptr.distance(to: found)
        var j = idx + markerBytes.count
        let limit = min(j + 16, count - 2)
        while j < limit && buf[j] != 0x2B { j += 1 }
        guard j < limit else { return nil }

        let tagIndex = j + 1
        guard tagIndex < count else { return nil }
        let tag = buf[tagIndex]

        let len: Int
        let start: Int
        if tag < 0x80 {
            len = Int(tag)
            start = tagIndex + 1
        } else if tag == 0x81 {
            guard tagIndex + 2 < count else { return nil }
            len = Int(buf[tagIndex + 1]) | (Int(buf[tagIndex + 2]) << 8)
            start = tagIndex + 3
        } else if tag == 0x82 {
            guard tagIndex + 4 < count else { return nil }
            len = Int(buf[tagIndex + 1])
                | (Int(buf[tagIndex + 2]) << 8)
                | (Int(buf[tagIndex + 3]) << 16)
                | (Int(buf[tagIndex + 4]) << 24)
            start = tagIndex + 5
        } else {
            // 未知高位长度标签，拒绝解析以免读出乱码
            return nil
        }

        guard len > 0, start <= count, len <= count - start else { return nil }
        let slice = UnsafeBufferPointer(start: buf.baseAddress! + start, count: len)
        return String(bytes: slice, encoding: .utf8)
    }

    static func extractText(_ data: Data) -> String? {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            return extractText(bytes: base, count: raw.count)
        }
    }
}

func extractText(_ data: Data) -> String? {
    TypedStreamParser.extractText(data)
}
