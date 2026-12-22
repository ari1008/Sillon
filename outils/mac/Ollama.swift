import Foundation

/// L'IA locale : un modèle servi par Ollama sur ce Mac. Rien ne sort de la machine.
struct Ollama: AdJudge {
    var model = "qwen3.5:4b"

    static let question = """
    Voici un extrait numéroté de la transcription d'un podcast. Repère uniquement les passages publicitaires : message d'un annonceur ou d'un sponsor (marque, offre, prix, code promo, site de la marque), film ou livre promu par une annonce, partenaire présenté par l'animateur. Ne compte PAS comme publicité : le sujet de l'émission, les nouvelles, les récits, le générique, les crédits. La plupart des extraits n'ont aucune publicité : réponds alors avec une liste vide.
    Réponds en JSON : {"pubs":[{"debut":numéro,"fin":numéro,"annonceur":"nom"}]}


    """

    private struct Answer: Decodable { struct Message: Decodable { let content: String }; let message: Message }
    private struct Ads: Decodable { struct Ad: Decodable { let debut, fin: Int; let annonceur: String? }; let pubs: [Ad] }

    func ads(in lines: [String]) async throws -> [AdFinding] {
        let ad: [String: Any] = ["type": "object", "required": ["debut", "fin", "annonceur"],
                                 "properties": ["debut": ["type": "integer"], "fin": ["type": "integer"], "annonceur": ["type": "string"]]]
        let body: [String: Any] = [
            "model": model, "stream": false, "think": false, "keep_alive": "2m",
            "format": ["type": "object", "required": ["pubs"], "properties": ["pubs": ["type": "array", "items": ad]]],
            "messages": [["role": "user", "content": Self.question + lines.enumerated().map { "[\($0)] \($1)" }.joined(separator: "\n")]],
            "options": ["temperature": 0, "num_ctx": 6144, "num_predict": 300]
        ]
        var request = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/chat")!, timeoutInterval: 180)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        // Une réponse coupée ou mal formée ne doit rien faire sauter.
        guard let ads = try? JSONDecoder().decode(Ads.self, from: Data(JSONDecoder().decode(Answer.self, from: data).message.content.utf8)) else { return [] }
        return ads.pubs.map { AdFinding(first: $0.debut, last: $0.fin, name: $0.annonceur) }
    }
}
