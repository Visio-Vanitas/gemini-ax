// Transport.swift — MCP stdio 传输层（同时兼容换行分隔 JSON 与 LSP Content-Length 帧）

import Foundation

// MARK: - Framing & Stdio Transport

enum FramingMode {
    case newline
    case contentLength
}

struct IncomingFrame {
    let payload: Data
    let mode: FramingMode
}

final class StdioReader {
    private var buffer = Data()
    private var eof = false

    private func readMore() -> Bool {
        if eof { return false }
        var chunk = [UInt8](repeating: 0, count: 8192)
        let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
        if n <= 0 {
            eof = true
            return false
        }
        buffer.append(contentsOf: chunk[0..<n])
        return true
    }

    private func trimLeadingWhitespace() {
        while let first = buffer.first,
              first == 0x20 || first == 0x09 || first == 0x0D || first == 0x0A {
            buffer.removeFirst()
        }
    }

    func nextFrame() -> IncomingFrame? {
        while true {
            trimLeadingWhitespace()
            if buffer.isEmpty {
                if !readMore() { return nil }
                continue
            }

            let first = buffer[buffer.startIndex]

            // Case 1: Newline-delimited JSON
            if first == 0x7B || first == 0x5B { // '{' or '['
                if let nlIdx = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nlIdx)
                    buffer.removeSubrange(buffer.startIndex...nlIdx)
                    let trimmed = lineData.last == 0x0D ? lineData.dropLast() : lineData
                    if trimmed.isEmpty { continue }
                    return IncomingFrame(payload: Data(trimmed), mode: .newline)
                }
                if !readMore() {
                    let remaining = buffer
                    buffer.removeAll()
                    return remaining.isEmpty ? nil : IncomingFrame(payload: remaining, mode: .newline)
                }
                continue
            }

            // Case 2: LSP-style Content-Length framing
            let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
            let lflf = Data([0x0A, 0x0A])
            let sepRange = buffer.range(of: crlfcrlf) ?? buffer.range(of: lflf)

            guard let headerEnd = sepRange else {
                if !readMore() {
                    // Fallback: treat remaining buffer as a single line
                    let remaining = buffer
                    buffer.removeAll()
                    return remaining.isEmpty ? nil : IncomingFrame(payload: remaining, mode: .newline)
                }
                continue
            }

            let headerData = buffer.subdata(in: buffer.startIndex..<headerEnd.lowerBound)
            let headerText = String(data: headerData, encoding: .utf8) ?? ""
            var contentLength: Int?
            for line in headerText.components(separatedBy: .newlines) {
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2,
                   parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
                   let len = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)),
                   len >= 0 {
                    contentLength = len
                }
            }

            buffer.removeSubrange(buffer.startIndex..<headerEnd.upperBound)

            guard let length = contentLength else {
                continue
            }

            while buffer.count < length {
                if !readMore() { return nil }
            }

            let body = buffer.subdata(in: buffer.startIndex..<(buffer.startIndex + length))
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + length))
            return IncomingFrame(payload: body, mode: .contentLength)
        }
    }
}

func writeFrame(_ object: [String: Any], mode: FramingMode) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
        return
    }
    var out = Data()
    switch mode {
    case .newline:
        out.append(data)
        out.append(0x0A)
    case .contentLength:
        let header = "Content-Length: \(data.count)\r\n\r\n"
        out.append(Data(header.utf8))
        out.append(data)
    }
    out.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        var written = 0
        while written < out.count {
            let n = Darwin.write(STDOUT_FILENO, base.advanced(by: written), out.count - written)
            if n <= 0 { break }
            written += n
        }
    }
}

