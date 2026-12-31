#!/bin/sh
# Optional local build input. Never run at build time or from the app.
set -eu
cd "$(dirname "$0")/.."
destination=Phone/OroSenseFront.mlpackage
revision=1db89e2503d4e26ea4e98c18311fd650c13b6f56
source="https://huggingface.co/LucasTakanori/orosense_lat/resolve/$revision/best.mlpackage"
if [ -e "$destination" ]; then
    printf '%s\n' "Already installed at $destination. No files changed."
    exit 0
fi
mkdir -p .build
stage=$(mktemp -d .build/orosense.XXXXXXXX)
mkdir -p "$stage/Data/com.apple.CoreML/weights"
fetch_model_file() {
    curl --fail --silent --show-error --location --proto '=https' --retry 2 "$source/$1" -o "$stage/$1"
    printf '%s  %s\n' "$2" "$stage/$1" | shasum -a 256 --check
}
fetch_model_file Manifest.json d59a8c6d38f780cd5b480701743f5e9e11b36e3c43b989594e3a81c414fcfea1
fetch_model_file Data/com.apple.CoreML/model.mlmodel ddf656cdbabaa5f169b838236e17bd2aa4ccf247ccd6e13100fe0872d9cb3383
fetch_model_file Data/com.apple.CoreML/weights/weight.bin 7a51842cdaf1edddd85f22b46d3029cbf0d362c4a20604f1d5e224dee45e34a3
mv "$stage" "$destination"
