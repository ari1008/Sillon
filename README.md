# Sillon

Podcasts et livres audio pour iPhone et iPad, sans compte et sans suivi. Usage personnel.

**D'où vient l'application.** Sillon est une version modifiée de
[YourPods 26.11.0](https://github.com/asecretcompany/yourpods-source), de A Secret Company, LLC, publiée sous licence
GPLv3. Elle n'est ni faite, ni approuvée par ses auteurs : ne leur signalez pas les problèmes de Sillon.
Leur présentation d'origine est gardée dans [README-YourPods.md](README-YourPods.md).

## Ce qui change

- Pas de compte, d'achat ni de service en ligne : les SDK Firebase et RevenueCat sont retirés, l'app n'a aucune dépendance.
- Nouveau nom, nouvelle icône, identifiants propres : elle s'installe à côté de l'original.
- L'application Mac d'origine n'est plus construite ici.

## Installer

**Depuis Xcode 27** : `brew install xcodegen`, puis `xcodegen generate`, ouvrir `YourPods.xcodeproj`, choisir son équipe dans
« Signing & Capabilities » et lancer le schéma `YourPods` sur l'appareil. CarPlay demande une autorisation d'Apple : sans elle,
retirer `com.apple.developer.carplay-audio` de `project.yml`.

**IPA non signé** : sur la page [Releases](https://github.com/ari1008/Sillon/releases), à signer avec son propre compte (AltStore,
SideStore, Sideloadly). Les widgets et CarPlay peuvent ne pas y fonctionner.

## Licence

[GNU GPL v3](LICENSE), comme l'original. Les fichiers tiers sont listés dans [NOTICE.md](NOTICE.md).
