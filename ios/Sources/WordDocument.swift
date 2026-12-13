import Foundation

/// A DOCX contains only three XML files here. A stored ZIP keeps the exporter
/// available offline and avoids a dependency just for a small Office document.
enum WordDocument {
    static func data(paragraphs: [String]) throws -> Data {
        let header = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
        let contentTypes = "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/word/document.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml\"/></Types>"
        let relationship = "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"word/document.xml\"/></Relationships>"
        let body = paragraphs.map { text in
            "<w:p><w:r><w:t xml:space=\"preserve\">\(escape(text))</w:t></w:r></w:p>"
        }.joined()
        let content = "<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body>\(body)<w:sectPr/></w:body></w:document>"
        let files = [("[Content_Types].xml", header + contentTypes), ("_rels/.rels", header + relationship), ("word/document.xml", header + content)]
        var payload = Data(), directory = Data()
        for (name, value) in files {
            let path = Data(name.utf8), document = Data(value.utf8)
            guard let size = UInt32(exactly: document.count), let offset = UInt32(exactly: payload.count) else {
                throw AppError.message("Документ слишком велик для формата DOCX.")
            }
            let checksum = crc32(document)
            var record = Data()
            record.put(UInt16(20)) // minimum ZIP version
            record.put(UInt16(0x0800)) // UTF-8 filenames
            record.put(UInt16(0)) // stored data
            record.put(UInt16(0)) // DOS time
            record.put(UInt16(33)) // DOS date, 1980-01-01
            record.put(checksum)
            record.put(size)
            record.put(size)
            record.put(UInt16(path.count))
            record.put(UInt16(0)) // no extra fields
            payload.put(UInt32(0x04034b50))
            payload.append(record); payload.append(path); payload.append(document)
            directory.put(UInt32(0x02014b50))
            directory.put(UInt16(20))
            directory.append(record)
            for _ in 0..<3 { directory.put(UInt16(0)) } // comment, disk, internal attributes
            directory.put(UInt32(0))
            directory.put(offset)
            directory.append(path)
        }
        guard let offset = UInt32(exactly: payload.count), let count = UInt32(exactly: directory.count) else {
            throw AppError.message("Документ слишком велик для формата DOCX.")
        }
        payload.append(directory)
        payload.put(UInt32(0x06054b50))
        payload.put(UInt16(0)); payload.put(UInt16(0))
        payload.put(UInt16(files.count)); payload.put(UInt16(files.count))
        payload.put(count); payload.put(offset); payload.put(UInt16(0))
        return payload
    }

    private static let table: [UInt32] = (0..<256).map { value in
        (0..<8).reduce(UInt32(value)) { crc, _ in
            (crc >> 1) ^ (crc & 1 == 1 ? 0xedb88320 : 0)
        }
    }
    private static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(UInt32.max) { (crc, byte) in (crc >> 8) ^ table[Int((crc ^ UInt32(byte)) & 0xff)] }
    }
    private static func escape(_ value: String) -> String {
        String(value.unicodeScalars.filter { $0.value >= 32 || $0 == "\t" })
            .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
