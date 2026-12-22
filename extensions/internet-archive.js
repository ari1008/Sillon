// Internet Archive : les livres audio en français, hors LibriVox, qui a déjà sa place dans l'app.
const COLLECTIONS = [["livre_audio", "Livre audio"], ["audio_bookspoetry", "Livres et poésie"]];
const SCOPE = "mediatype:audio AND -collection:librivoxaudio";

function categories() {
  return COLLECTIONS.map(([id, name]) => ({ id, name }));
}

function ask(clauses, page, recent) {
  const size = 50;
  const query = [["q", clauses.join(" AND ")], ["rows", size], ["page", page], ["output", "json"],
    ["sort[]", recent ? "addeddate desc" : "downloads desc"]]
    .concat(["identifier", "title", "creator", "description"].map((f) => ["fl[]", f]))
    .map(([k, v]) => encodeURIComponent(k) + "=" + encodeURIComponent(v)).join("&");
  const { numFound, docs } = JSON.parse(get("https://archive.org/advancedsearch.php?" + query)).response;
  const one = (v) => Array.isArray(v) ? v.join(", ") : v == null ? null : String(v);
  return {
    items: docs.map((d) => ({ feed: "https://archive.org/details/" + d.identifier, title: one(d.title) || d.identifier,
      author: one(d.creator), description: text(one(d.description)), cover: "https://archive.org/services/img/" + d.identifier })),
    more: page * size < numFound,
  };
}

const IN_FRENCH = '(collection:livre_audio OR (collection:audio_bookspoetry AND language:(fre OR fra OR french)))';

function search(query, page, recent) {
  // La recherche du site a sa propre syntaxe : seuls les lettres et les chiffres passent.
  const words = (query.match(/[\p{L}\p{N}]+/gu) || []).filter((w) => !["AND", "OR", "NOT", "TO"].includes(w));
  if (!words.length) return { items: [], more: false };
  return ask([SCOPE, IN_FRENCH].concat(words.map((w) => `(title:${w} OR creator:${w})`)), page, recent);
}

function browse(category, page, recent) {
  return ask([SCOPE, category === "livre_audio" ? "collection:livre_audio"
    : "collection:audio_bookspoetry AND language:(fre OR fra OR french)"], page, recent);
}
