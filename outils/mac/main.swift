import Foundation

// Sillon sur le Mac : `sillon-mac analyser fichier.mp3` écrit la transcription et les pubs, en JSON.
@main
struct SillonMac {
    static func main() async {
        do {
            let arguments = CommandLine.arguments.dropFirst()
            guard arguments.first == "analyser", let path = arguments.dropFirst().first else {
                print("Usage : sillon-mac analyser fichier.mp3 [langue]")
                exit(2)
            }
            let file = URL(fileURLWithPath: path)
            let sentences = try await Analysis.sentences(of: file, language: arguments.dropFirst(2).first ?? "fr-FR")
            let spans = try await AdFinder.spans(in: sentences, judge: Ollama())
            struct Output: Encodable { let phrases: [TranscriptCue]; let pubs: [AdSpan] }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            print(String(decoding: try encoder.encode(Output(phrases: sentences, pubs: spans)), as: UTF8.self))
        } catch {
            FileHandle.standardError.write(Data("Erreur : \(error)\n".utf8))
            exit(1)
        }
    }
}
