# Extensions de Sillon

Une extension est un petit script JavaScript qui apprend à Sillon à lire un site de livres audio. L'app lit `index.json`,
publié sur la branche `extensions` ; quand une version augmente, elle met l'extension à jour toute seule.

Une liste personnelle s'ajoute dans l'app : **Ajouter > Extensions > Ajouter une liste**, avec l'adresse de son `index.json`.

## Ce qu'un script définit

| Fonction | Rend |
| --- | --- |
| `search(query, page, recent)` | `{ items, more }` |
| `book(id)` | `{ title, author, description, cover, page, date, chapters }` |
| `categories()` (facultatif) | `[{ id, name }]` |
| `browse(category, page, recent)` (avec `categories`) | `{ items, more }`, les plus récents d'abord si `recent` |

- Un élément de `items` : `{ id, title, author, description, cover, duration }`. `id` est ce que `book` recevra. Pour un livre
  d'Internet Archive, `feed: "https://archive.org/details/…"` remplace `id`, et `book` n'est pas appelé.
- `chapters` : `[{ title, url, duration }]`, durées en secondes. `archive: "identifiant"` laisse l'app trouver les chapitres sur
  Internet Archive. `unavailable: "raison"` dit pourquoi le livre ne peut pas s'écouter.

## Ce qu'un script peut utiliser

- `get(url, { days })` : le texte d'une page, gardé `days` jours si on le demande. En https, et seulement vers `domains`.
- `text(html)` : le texte sans balises. `find(texte, /(…)/)` : le premier groupe. `all(texte, /…/g)` : toutes les correspondances.

Il n'a ni la bibliothèque, ni les réglages, ni les mots de passe. Les sons et les images doivent aussi venir de `domains`.
Un site qui refuse les robots n'a pas sa place ici.

## Publier

Augmenter `version` dans `extensions.json`, puis `python3 outils/extensions.py <copie de la branche extensions>`.
