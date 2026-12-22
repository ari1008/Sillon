#!/bin/sh
# Range l'app d'une archive non signée dans un IPA : outils/ipa.sh Sillon.xcarchive Sillon.ipa
set -eu
archive=$1; sortie=$(pwd)/$2; ici=$(pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/Payload"
cp -R "$archive/Products/Applications/Sillon.app" "$tmp/Payload/"
cp "$ici/LICENSE" "$tmp/Payload/Sillon.app/LICENSE.txt"
if find "$tmp/Payload" -name embedded.mobileprovision | grep -q .; then
  echo "Un profil de signature est dans l'app." >&2; exit 1
fi
rm -f "$sortie"; (cd "$tmp" && zip -qry "$sortie" Payload)
