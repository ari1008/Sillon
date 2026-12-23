import Foundation
import Network

/// Découpe un flux MP3 ou AAC en trames entières, avec leur durée.
struct RadioFrames {
    enum Kind: String, Sendable { case mp3, aac }

    struct Frame: Equatable { let data: Data, seconds: Double }

    let kind: Kind
    private var rest: [UInt8] = []
    private var isAligned = false

    init(kind: Kind) { self.kind = kind }

    mutating func add(_ bytes: [UInt8]) -> [Frame] {
        rest += bytes
        var frames: [Frame] = [], place = 0
        while place + 7 <= rest.count {
            guard let (size, seconds) = header(at: place) else {
                isAligned = false
                place += 1
                continue
            }
            // Deux octets ressemblent souvent à un début de trame : la suivante doit le confirmer.
            guard place + size + (isAligned ? 0 : 7) <= rest.count else { break }
            if !isAligned, header(at: place + size) == nil {
                place += 1
                continue
            }
            isAligned = true
            frames.append(Frame(data: Data(rest[place..<place + size]), seconds: seconds))
            place += size
        }
        rest.removeFirst(place)
        return frames
    }

    private func header(at place: Int) -> (size: Int, seconds: Double)? {
        guard rest[place] == 0xFF else { return nil }
        let second = Int(rest[place + 1]), third = Int(rest[place + 2])
        switch kind {
        case .aac:
            guard second & 0xF6 == 0xF0 else { return nil }
            let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
            let rate = third >> 2 & 0xF
            let size = (Int(rest[place + 3]) & 3) << 11 | Int(rest[place + 4]) << 3 | Int(rest[place + 5]) >> 5
            guard rate < rates.count, size > 7 else { return nil }
            return (size, Double(1024 * ((Int(rest[place + 6]) & 3) + 1)) / Double(rates[rate]))
        case .mp3:
            let version = second >> 3 & 3, bitrate = third >> 4, rate = third >> 2 & 3
            guard second & 0xE0 == 0xE0, version != 1, second >> 1 & 3 == 1, 1...14 ~= bitrate, rate < 3 else { return nil }
            let isFirst = version == 3
            let kilobits = (isFirst ? [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320] : [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160])[bitrate - 1]
            let hertz = [44100, 48000, 32000][rate] / (isFirst ? 1 : version == 2 ? 2 : 4), samples = isFirst ? 1152 : 576
            return (samples / 8 * kilobits * 1000 / hertz + (third >> 1 & 1), Double(samples) / Double(hertz))
        }
    }
}

/// Sépare le son des titres qu'une radio glisse dans son flux.
struct RadioTitles {
    let interval: Int
    private var untilTitle: Int
    private var titleSize: Int?
    private var text: [UInt8] = []

    init(interval: Int) {
        self.interval = interval
        untilTitle = interval
    }

    mutating func add(_ bytes: [UInt8]) -> (audio: [UInt8], titles: [String]) {
        guard interval > 0 else { return (bytes, []) }
        var audio: [UInt8] = [], titles: [String] = [], place = 0
        while place < bytes.count {
            if untilTitle > 0 {
                let count = min(untilTitle, bytes.count - place)
                audio += bytes[place..<place + count]
                untilTitle -= count
                place += count
            } else if let size = titleSize {
                let count = min(size - text.count, bytes.count - place)
                text += bytes[place..<place + count]
                place += count
                if text.count == size { finish(&titles) }
            } else {
                titleSize = Int(bytes[place]) * 16
                place += 1
                if titleSize == 0 { finish(&titles) }
            }
        }
        return (audio, titles)
    }

    private mutating func finish(_ titles: inout [String]) {
        // Lu comme du Latin-1, ainsi que le fait le système : `RadioPlayer.readable` répare.
        if let block = String(bytes: text.filter { $0 != 0 }, encoding: .isoLatin1), let start = block.range(of: "StreamTitle='") {
            let tail = block[start.upperBound...]
            titles.append(String(tail[..<(tail.range(of: "';")?.lowerBound ?? tail.endIndex)]))
        }
        text = []
        titleSize = nil
        untilTitle = interval
    }
}

/// Une liste HLS, lue juste assez pour garder ses morceaux.
struct RadioPlaylist: Equatable {
    struct Piece: Equatable { let number: Int, url: URL, seconds: Double, breaks: Bool }

    /// La version à suivre, quand la liste en propose plusieurs.
    private(set) var variant: URL?
    private(set) var pieces: [Piece] = []
    private(set) var target = 4
    /// Chiffrés ou découpés autrement : ces morceaux ne peuvent pas être gardés tels quels.
    private(set) var isKeepable = true

    var seconds: Double { pieces.reduce(0) { $0 + $1.seconds } }

    init?(_ text: String, at base: URL) {
        guard text.hasPrefix("#EXTM3U") else { return nil }
        var number = 0, seconds: Double?, breaks = false, bandwidth: Int?, best = -1
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
            func value(_ tag: String) -> Substring? { line.hasPrefix(tag) ? line.dropFirst(tag.count) : nil }
            if let found = value("#EXT-X-MEDIA-SEQUENCE:") { number = Int(found) ?? 0 }
            else if let found = value("#EXT-X-TARGETDURATION:") { target = max(1, Int(found) ?? 4) }
            else if let found = value("#EXTINF:") { seconds = Double(found.prefix { $0 != "," }) }
            else if line == "#EXT-X-DISCONTINUITY" { breaks = true }
            else if let found = value("#EXT-X-STREAM-INF:") {
                bandwidth = found.firstRange(of: "BANDWIDTH=").flatMap { Int(found[$0.upperBound...].prefix(while: \.isNumber)) } ?? 0
            } else if value("#EXT-X-KEY:")?.contains("METHOD=NONE") == false || value("#EXT-X-MAP:") != nil || value("#EXT-X-BYTERANGE:") != nil {
                isKeepable = false
            } else if !line.hasPrefix("#"), let url = URL(string: line, relativeTo: base)?.absoluteURL {
                if let rate = bandwidth {
                    if rate > best, rate <= 400_000 || variant == nil { (variant, best) = (url, rate) }
                    bandwidth = nil
                } else if let length = seconds {
                    pieces.append(Piece(number: number, url: url, seconds: length, breaks: breaks))
                    number += 1
                    seconds = nil
                    breaks = false
                }
            }
        }
    }
}

/// Garde ce qu'une radio diffuse pendant l'écoute, pour pouvoir y revenir. Rien n'en reste une fois la radio fermée.
actor RadioRecorder {
    struct Segment: Equatable { let number: Int, seconds: Double, date: Date, breaks: Bool }

    /// Quatre heures, comme les radios qui offrent elles-mêmes le retour en arrière.
    static let longest: Double = 4 * 3600
    /// À partir de là, le flux de la radio suffit : rien n'est gardé sur l'appareil.
    static let enough: Double = 600
    static let length = 4.0
    static let folder = FileManager.default.temporaryDirectory.appending(path: "radio", directoryHint: .isDirectory)

    private let source: URL
    private let place: URL
    private let session: URLSession
    private(set) var segments: [Segment] = []
    private var titles: [(date: Date, text: String)] = []
    private var target = 4
    private var breaksSoFar = 0
    private var next = 0
    private var hasGap = false
    private var kind = "mp3"
    private(set) var isOver = false
    private var work: Task<Void, Never>?

    init(source: URL, session: URLSession? = nil) {
        self.source = source
        place = Self.folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 15
        settings.timeoutIntervalForResource = 7 * 24 * 3600
        settings.urlCache = nil
        self.session = session ?? URLSession(configuration: settings)
    }

    /// Ce qu'un arrêt brutal de l'app a pu laisser.
    static func clean() { try? FileManager.default.removeItem(at: folder) }

    /// Commence à garder la radio. Faux quand son flux ne s'y prête pas, ou n'en a pas besoin.
    func begin() async -> Bool {
        try? FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        work = Task { await run() }
        for _ in 0..<150 where !isOver && !isReady && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(80)) }
        if !isReady || isOver { end() }
        return isReady && !isOver
    }

    private var isReady: Bool { segments.count > 1 && segments.reduce(0) { $0 + $1.seconds } >= 2 }

    func end() {
        work?.cancel()
        isOver = true
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: place)
    }

    /// Le titre annoncé à ce moment de l'émission.
    func title(at date: Date) -> String? { titles.last { $0.date <= date }?.text }

    /// À combien de secondes du début de ce qui est gardé se trouve ce moment.
    func offset(of date: Date) -> Double? {
        guard let place = segments.lastIndex(where: { $0.date <= date }) else { return segments.isEmpty ? nil : 0 }
        return segments[..<place].reduce(0) { $0 + $1.seconds } + min(date.timeIntervalSince(segments[place].date), segments[place].seconds)
    }

    func file(_ name: String) -> Data? {
        guard let number = Int(name.prefix { $0 != "." }), segments.contains(where: { $0.number == number }) else { return nil }
        return try? Data(contentsOf: path(number))
    }

    func playlist() -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:\(target)", "#EXT-X-MEDIA-SEQUENCE:\(segments.first?.number ?? 0)",
                     "#EXT-X-DISCONTINUITY-SEQUENCE:\(breaksSoFar)"]
        for (index, segment) in segments.enumerated() {
            if segment.breaks, index > 0 { lines.append("#EXT-X-DISCONTINUITY") }
            if segment.breaks || index == 0 { lines.append("#EXT-X-PROGRAM-DATE-TIME:\(segment.date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted)))") }
            lines.append("#EXTINF:\(String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), segment.seconds)),")
            lines.append("\(segment.number).\(kind)")
        }
        if isOver { lines.append("#EXT-X-ENDLIST") }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - L'enregistrement

    private func path(_ number: Int) -> URL { place.appending(path: "\(number)") }

    private func run() async {
        var failures = 0
        while !Task.isCancelled {
            let before = next
            let canGoOn = (try? await listen()) ?? true
            guard !Task.isCancelled else { return }
            failures = next > before ? 0 : failures + 1
            // Une radio perdue une minute est rendue au lecteur, qui sait chercher sa nouvelle adresse.
            if !canGoOn || segments.isEmpty || failures > 5 { return isOver = true }
            hasGap = true
            try? await Task.sleep(for: .seconds(1 << failures))
        }
    }

    /// Suit la radio tant qu'elle répond. Faux quand son flux ne peut pas être gardé.
    private func listen() async throws -> Bool {
        var request = URLRequest(url: source)
        request.setValue(HTTPUserAgent.thirdParty, forHTTPHeaderField: "User-Agent")
        request.setValue("1", forHTTPHeaderField: "Icy-MetaData")
        let (bytes, response) = try await session.bytes(for: request)
        guard let answer = response as? HTTPURLResponse, answer.statusCode == 200 else { throw URLError(.badServerResponse) }
        let type = answer.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let found = answer.url ?? source
        if type.contains("mpegurl") || found.pathExtension.lowercased() == "m3u8" {
            bytes.task.cancel()
            return try await follow(found)
        }
        let sound: RadioFrames.Kind
        switch type.prefix(while: { $0 != ";" }) {
        case "audio/mpeg", "audio/mp3", "audio/x-mpeg": sound = .mp3
        case "audio/aac", "audio/aacp", "audio/x-aac", "audio/x-aacp": sound = .aac
        default:
            bytes.task.cancel()
            return false
        }
        kind = sound.rawValue
        var frames = RadioFrames(kind: sound), icy = RadioTitles(interval: Int(answer.value(forHTTPHeaderField: "icy-metaint") ?? "") ?? 0)
        var buffer: [UInt8] = [], pending = Data(), seconds = 0.0, unread = 0
        for try await byte in bytes {
            buffer.append(byte)
            guard buffer.count >= 2048 else { continue }
            let (audio, heard) = icy.add(buffer)
            buffer.removeAll(keepingCapacity: true)
            let whole = frames.add(audio)
            unread = whole.isEmpty ? unread + audio.count : 0
            // Un son d'une autre sorte que celle annoncée.
            if unread > 200_000 { return false }
            for frame in whole {
                // Des morceaux courts au départ, pour que le son vienne vite.
                if seconds + frame.seconds > (next < 4 ? 1 : Self.length) {
                    try keep(Self.stamp(elapsed) + pending, seconds: seconds)
                    pending = Data()
                    seconds = 0
                }
                pending += frame.data
                seconds += frame.seconds
            }
            for title in heard { titles.append((upcoming.addingTimeInterval(seconds), title)) }
        }
        return true
    }

    private func follow(_ url: URL) async throws -> Bool {
        var url = url, last = -1
        while !Task.isCancelled {
            let (data, answer) = try await fetch(url)
            url = answer
            guard let list = RadioPlaylist(String(decoding: data, as: UTF8.self), at: url) else { return false }
            if let variant = list.variant {
                url = variant
                continue
            }
            guard list.isKeepable, let first = list.pieces.first, segments.isEmpty == false || list.seconds < Self.enough else { return false }
            if segments.isEmpty { target = max(list.target, Int(list.pieces.map(\.seconds).max()!.rounded())) }
            if last >= 0, first.number > last + 1 || (list.pieces.last?.number ?? 0) < last { hasGap = true }
            if (list.pieces.last?.number ?? 0) < last { last = -1 }
            for piece in list.pieces where piece.number > last {
                let (sound, from) = try await fetch(piece.url)
                kind = from.pathExtension.isEmpty ? "ts" : from.pathExtension.lowercased()
                if piece.breaks { hasGap = true }
                try keep(sound, seconds: piece.seconds)
                last = piece.number
            }
            try await Task.sleep(for: .seconds(max(1, Double(list.target) * 0.6)))
        }
        return true
    }

    private func fetch(_ url: URL) async throws -> (Data, URL) {
        var request = URLRequest(url: url)
        request.setValue(HTTPUserAgent.thirdParty, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return (data, response.url ?? url)
    }

    private var elapsed = 0.0

    /// Le moment où commencera le prochain morceau.
    private var upcoming: Date {
        guard let last = segments.last else { return Date() }
        let end = last.date.addingTimeInterval(last.seconds)
        return hasGap ? max(end, Date()) : end
    }

    private func keep(_ sound: Data, seconds: Double) throws {
        try Task.checkCancellation()
        try sound.write(to: path(next))
        segments.append(Segment(number: next, seconds: seconds, date: upcoming, breaks: hasGap && !segments.isEmpty))
        hasGap = false
        next += 1
        elapsed += seconds
        guard let first = segments.first, let last = segments.last, last.date.timeIntervalSince(first.date) > Self.longest else { return }
        segments.removeFirst()
        if segments.first?.breaks == true { breaksSoFar += 1 }
        try? FileManager.default.removeItem(at: path(first.number))
        let start = segments[0].date
        if titles.count > 1, titles[1].date <= start { titles.removeFirst() }
    }

    /// L'heure que le système attend en tête d'un morceau de son seul.
    static func stamp(_ seconds: Double) -> Data {
        let owner = Data("com.apple.streaming.transportStreamTimestamp\0".utf8)
        let ticks = UInt64(seconds * 90000) & 0x1_FFFF_FFFF
        return Data("ID3".utf8) + [4, 0, 0, 0, 0, 0, 63] + Data("PRIV".utf8) + [0, 0, 0, 53, 0, 0] + owner + (0..<8).map { UInt8(truncatingIfNeeded: ticks >> (56 - $0 * 8)) }
    }
}

/// Donne l'émission gardée au lecteur du système, qui ne sait naviguer que dans une adresse web. Seul cet appareil peut l'ouvrir.
final class RadioServer: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "radio.server")
    /// Une autre app ne peut pas deviner l'adresse.
    private let secret = UUID().uuidString
    private let recorder: RadioRecorder

    init(recorder: RadioRecorder) throws {
        self.recorder = recorder
        let settings = NWParameters.tcp
        settings.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: settings)
    }

    func open() async -> URL? {
        listener.newConnectionHandler = { [weak self] in self?.answer($0) }
        let isOpen = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: done.resume(returning: true)
                case .failed, .cancelled: done.resume(returning: false)
                default: return
                }
                listener.stateUpdateHandler = nil
            }
            listener.start(queue: queue)
        }
        guard isOpen, let port = listener.port else { return nil }
        return URL(string: "http://127.0.0.1:\(port.rawValue)/\(secret)/live.m3u8")
    }

    func close() { listener.cancel() }

    private func answer(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, Data())
    }

    private func read(_ connection: NWConnection, _ soFar: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isDone, error in
            guard let self, let data, error == nil else { return connection.cancel() }
            let request = soFar + data
            guard request.range(of: Data("\r\n\r\n".utf8)) != nil else {
                return isDone || request.count > 32768 ? connection.cancel() : self.read(connection, request)
            }
            let words = String(decoding: request, as: UTF8.self).prefix { $0 != "\r\n" }.split(separator: " ")
            let parts = words.count > 1 ? words[1].split(separator: "/") : []
            Task {
                var body: Data?
                if parts.count == 2, parts[0] == self.secret {
                    body = parts[1] == "live.m3u8" ? Data(await self.recorder.playlist().utf8) : await self.recorder.file(String(parts[1]))
                }
                let kind = parts.last?.split(separator: ".").last.map(String.init) ?? ""
                let type = ["m3u8": "application/vnd.apple.mpegurl", "mp3": "audio/mpeg", "aac": "audio/aac", "ts": "video/mp2t"][kind] ?? "application/octet-stream"
                let head = "HTTP/1.1 \(body == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: \(type)\r\nContent-Length: \(body?.count ?? 0)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + (words.first == "HEAD" ? Data() : body ?? Data()), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }
}
