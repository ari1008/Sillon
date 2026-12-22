#!/bin/sh
# Construit le programme du Mac avec les fichiers de l'app dont il se sert : outils/mac/construire.sh dossier
set -eu
cd "$(dirname "$0")/../.."
app=YourPods/YourPods; sortie=${1:-build-mac}
mkdir -p "$sortie"
swiftc -O -swift-version 6 -parse-as-library -o "$sortie/sillon-mac" outils/mac/*.swift "$app"/Ads/AdReport.swift "$app"/Ads/AdFinder.swift \
  "$app"/Services/Transcription/SpeechAnalyzerTranscriptEngine.swift "$app"/Services/Transcription/MacSpeechInputAdapter.swift "$app"/Services/Transcription/MacSpeechLocalePolicy.swift
