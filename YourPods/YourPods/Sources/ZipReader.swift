import Compression
import Foundation

/// Sort les fichiers d'une archive ZIP, sans la charger en mémoire : un livre audio peut peser plusieurs centaines de Mo.
/// Lit ce que font les sites de livres audio : fichiers rangés ou compressés (deflate), sans mot de passe, sous 4 Go.
enum ZipReader {
    enum Failure: LocalizedError, Equatable {
        case unreadable
        var errorDescription: String? {
            String(localized: "zip.error.unreadable", defaultValue: "This ZIP archive can’t be opened.",
                   comment: "Error when a downloaded ZIP archive is damaged or of an unsupported kind.")
        }
    }

    private struct Entry { let name: String; let method: Int; let compressed: Int; let size: Int; let offset: Int }

    /// Écrit dans `folder` les fichiers que `wanted` accepte, et rend leurs adresses. Les dossiers de l'archive ne sont pas
    /// recréés tels quels : chaque fichier va dans un sous-dossier numéroté, donc aucun nom ne peut sortir de `folder`.
    static func extract(_ archive: URL, to folder: URL, wanted: (String) -> Bool) throws -> [URL] {
        let data = try Data(contentsOf: archive, options: .alwaysMapped)
        var made: [URL] = []
        for (index, entry) in try entries(in: data).enumerated() where !entry.name.hasSuffix("/") {
            let parts = entry.name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
            guard let last = parts.last, !last.hasPrefix("."), !parts.contains("__MACOSX"), wanted(last) else { continue }
            // Le nom du dossier d'origine sert de titre au livre quand les fichiers n'en portent pas.
            let parent = parts.count > 1 && parts[parts.count - 2] != ".." ? parts[parts.count - 2] : archive.deletingPathExtension().lastPathComponent
            let place = folder.appendingPathComponent(String(format: "%05d", index)).appendingPathComponent(parent, isDirectory: true)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            let target = place.appendingPathComponent(last)
            try write(entry, of: data, to: target)
            made.append(target)
        }
        return made
    }

    private static func write(_ entry: Entry, of data: Data, to target: URL) throws {
        // L'en-tête local répète le nom, avec une zone libre dont la taille peut différer de celle du sommaire.
        guard data.u32(entry.offset) == 0x0403_4b50, let name = data.u16(entry.offset + 26), let extra = data.u16(entry.offset + 28)
        else { throw Failure.unreadable }
        let start = entry.offset + 30 + name + extra
        guard start + entry.compressed <= data.count else { throw Failure.unreadable }
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }

        var written = 0
        func save(_ chunk: Data?) throws {
            guard let chunk else { return }
            written += chunk.count
            guard written <= entry.size else { throw Failure.unreadable }
            try output.write(contentsOf: chunk)
        }
        let filter = entry.method == 8 ? try OutputFilter(.decompress, using: .zlib, writingTo: save) : nil
        var position = start
        while position < start + entry.compressed {
            let end = min(position + 1 << 20, start + entry.compressed)
            let chunk = data.subdata(in: data.startIndex + position ..< data.startIndex + end)
            if let filter { try filter.write(chunk) } else { try save(chunk) }
            position = end
        }
        try filter?.finalize()
        guard written == entry.size else { throw Failure.unreadable }
    }

    private static func entries(in data: Data) throws -> [Entry] {
        // Le sommaire est annoncé à la fin du fichier, avant un commentaire de 64 Ko au plus.
        guard data.count >= 22 else { throw Failure.unreadable }
        var end = data.count - 22
        let floor = max(0, data.count - 22 - 65_535)
        while data.u32(end) != 0x0605_4b50 {
            end -= 1
            guard end >= floor else { throw Failure.unreadable }
        }
        guard let count = data.u16(end + 10), var position = data.u32(end + 16) else { throw Failure.unreadable }
        var entries: [Entry] = []
        for _ in 0..<count {
            guard data.u32(position) == 0x0201_4b50, let flags = data.u16(position + 8), let method = data.u16(position + 10),
                  let compressed = data.u32(position + 20), let size = data.u32(position + 24), let nameLength = data.u16(position + 28),
                  let extra = data.u16(position + 30), let comment = data.u16(position + 32), let offset = data.u32(position + 42),
                  position + 46 + nameLength <= data.count, flags & 1 == 0, method == 0 || method == 8 else { throw Failure.unreadable }
            let bytes = data.subdata(in: data.startIndex + position + 46 ..< data.startIndex + position + 46 + nameLength)
            let name = String(data: bytes, encoding: .utf8) ?? String(decoding: bytes, as: Unicode.ASCII.self)
            entries.append(Entry(name: name, method: method, compressed: compressed, size: size, offset: offset))
            position += 46 + nameLength + extra + comment
        }
        return entries
    }
}

private extension Data {
    func u16(_ offset: Int) -> Int? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        return Int(self[startIndex + offset]) | Int(self[startIndex + offset + 1]) << 8
    }
    func u32(_ offset: Int) -> Int? {
        guard let low = u16(offset), let high = u16(offset + 2) else { return nil }
        return low | high << 16
    }
}
