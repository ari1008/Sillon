// Audiocité : livres audio en français. Le catalogue tient sur une page, que l'on garde une journée.
const SITE = "https://www.audiocite.net/";
const RAYONS = [["romans", "Romans"], ["nouvelles", "Nouvelles"], ["feuilletons", "Feuilletons"], ["contes", "Contes"],
  ["poesies", "Poésies"], ["science-fiction", "Science-fiction"], ["philosophies", "Philosophies"], ["religions", "Religions"],
  ["documents", "Documents"], ["histoire", "Histoire"], ["animaux", "Animaux"], ["theatre", "Théâtre"],
  ["audiocite-juniors", "Audiocité juniors"], ["planete-actuelle", "Planète actuelle"], ["cuisine", "Cuisine"], ["charme", "Charme"]];

function categories() {
  return [{ id: "nouveautes", name: "Nouveautés" }].concat(RAYONS.map(([id, name]) => ({ id, name })));
}

const simple = (s) => s.normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[’']/g, " ").toLowerCase();
const cover = (number) => number ? SITE + "illustrationlivres/Pochette-" + number + ".jpg" : null;

// « 1h37min », « 24min » ou « 00h45min »
function seconds(s) {
  const m = /(?:(\d+)\s*h)?\s*(?:(\d+)\s*min)?/i.exec(s || "");
  return m && (m[1] || m[2]) ? (Number(m[1] || 0) * 60 + Number(m[2] || 0)) * 60 : null;
}

function search(query, page) {
  const words = simple(query).split(/\s+/).filter(Boolean);
  const found = all(get(SITE + "catalogue.html", { days: 1 }),
    /<span class="bolder">([^<]*)<\/span>([^<]*)<a href="(livres-audio-gratuits-[^"]+)">([^<]*)<\/a>/g)
    .map(([, last, first, id, title]) => ({ id, title: text(title), author: text(first.replace(/[-:"]/g, " ") + " " + last) }))
    .filter((b) => { const s = simple(b.title + " " + b.author); return words.every((w) => s.includes(w)); });
  const size = 100;
  return { items: found.slice((page - 1) * size, page * size), more: found.length > page * size };
}

function browse(category, page) {
  if (category === "nouveautes") return { items: news(), more: false };
  const html = get(SITE + "livres-audio-gratuits-" + category + "/" + (page > 1 ? "page" + page : "index") + ".html");
  const items = html.split(/<div id="\d+"><\/div>/).slice(1).map((b) => ({
    id: find(b, /href="\.\.\/(livres-audio-gratuits-[^"]+)"[^>]*>Voir la fiche/),
    title: text(find(b, /class="titrenouveaute">([\s\S]*?)<\/span>/)),
    author: text(find(b, /class="auteurnouveaute">([\s\S]*?)<\/span>/)),
    description: text(find(b, /class="extraitnouveaute">([\s\S]*?)Dur&?[^:]*:/)),
    duration: seconds(find(b, /Dur[^:]*: *<span class="bolder">([^<]*)/)),
    cover: cover(find(b, /Pochette-(\d+)/)),
  })).filter((b) => b.id && b.title);
  return { items, more: />Suivante</.test(html) };
}

function news() {
  return get(SITE + "news.xml").split("<item>").slice(1).map((b) => {
    const [author, title] = split(text(find(b, /alt="([^"]*)"/)));
    return { id: find(b, /<link>https?:\/\/www\.audiocite\.net\/(livres-audio-gratuits-[^<]+)<\/link>/), title, author,
      duration: seconds(find(b, /Dur[^:]*: *([^<]*)/)), cover: cover(find(b, /Pochette-(\d+)/)) };
  }).filter((b) => b.id && b.title);
}

// « Louis Dantin: Contes de Noël »
function split(s) {
  const i = s.indexOf(":");
  return i < 0 ? ["", s] : [s.slice(0, i).trim(), s.slice(i + 1).trim()];
}

function book(id) {
  const html = get(SITE + id);
  const heads = all(html, /<h1[^>]*>([\s\S]*?)<\/h1>/g).map((m) => text(m[1]));
  const result = {
    title: heads[1] || heads[0], author: heads.length > 1 ? heads[0] : null,
    description: (text(find(html, /<div class="paragraphes">([\s\S]*?)<\/div>/)) || "").slice(0, 4000),
    cover: cover(find(html, /Pochette-(\d+)/)), date: find(html, /Publication : (\d{4}-\d\d-\d\d)/), page: SITE + id,
  };
  // Les liens d'une page ne valent que pour elle : on s'arrête avant les commentaires et les autres livres.
  const links = all(html.split('<a id="com">')[0], /href="([^"]+)"/g).map((m) => text(m[1]));
  const sounds = [...new Set(links.filter((l) => /^https?:.*\.mp3$/i.test(l)))].map((l) => l.replace(/^http:/, "https:"));
  if (sounds.length) {
    const length = seconds(find(html, /Livre audio de\s*<span class="bolder">([^<]*)/));
    result.chapters = sounds.map((url, i) => ({
      title: sounds.length > 1 ? result.title + " " + (i + 1) : result.title, url, duration: sounds.length > 1 ? null : length }));
    return result;
  }
  const zip = links.find((l) => /archive\.org\/.*zip/i.test(l));
  result.archive = zip && find(zip, /archive\.org\/(?:download|compress|details|\d+\/items)\/([^\/?&]+)/);
  if (!result.archive) result.unavailable = "Audiocité ne propose ce livre qu'en un seul fichier ZIP, à télécharger sur son site.";
  return result;
}
