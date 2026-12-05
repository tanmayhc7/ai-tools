import Foundation

// Shared helper (identical copy in leakguard/ and contextpack/).

enum SafeRead {
    /// Reads a file only if it is a regular file, without following symlinks and without
    /// blocking. Checking first and reading later would leave a gap in which the file could
    /// be swapped for a symlink (escaping the folder) or a named pipe (hanging the scan
    /// forever); opening once and checking the open handle closes that gap.
    static func regularFile(at path: String, maxBytes: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let size = Int(info.st_size)
        guard size <= maxBytes else { return nil }
        guard size > 0 else { return Data() }

        var data = Data(count: size)
        var total = 0
        let ok = data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) -> Bool in
            while total < size {
                let n = read(fd, buf.baseAddress! + total, size - total)
                if n == 0 { break }          // file shrank while reading
                if n < 0 { return errno == EINTR ? true : false }
                total += n
            }
            return true
        }
        guard ok else { return nil }
        data.count = total
        return data
    }

    /// The text of a file's bytes, or nil when it is binary. UTF-16 text (it starts with a byte
    /// order mark and is full of NUL bytes, like Xcode's Localizable.strings) is decoded rather
    /// than mistaken for binary. Invalid UTF-8 becomes U+FFFD and never crashes.
    static func text(from data: Data) -> String? {
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
            if (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF) {
                if let s = String(data: data, encoding: .utf16) { return s }
            }
        }
        if data.prefix(8_000).contains(0) { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

