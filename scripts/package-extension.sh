#!/bin/bash
# Packages vscode-extension/ into build/switchboard-companion.vsix (plain zip, no vsce needed).
set -euo pipefail
cd "$(dirname "$0")/.."
VER=$(cat VERSION)
STAGE=build/vsix
rm -rf "$STAGE" build/switchboard-companion.vsix
mkdir -p "$STAGE/extension"
cp vscode-extension/package.json vscode-extension/extension.js "$STAGE/extension/"
cp LICENSE "$STAGE/extension/LICENSE.txt"
# Keep the extension's version in step with ./VERSION.
python3 - "$STAGE/extension/package.json" "$VER" <<'PY'
import json, sys
p, v = sys.argv[1:]
d = json.load(open(p)); d["version"] = v
json.dump(d, open(p, "w"), indent=2)
PY
cat > "$STAGE/extension.vsixmanifest" <<XML
<?xml version="1.0" encoding="utf-8"?>
<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011" xmlns:d="http://schemas.microsoft.com/developer/vsx-schema-design/2011">
  <Metadata>
    <Identity Language="en-US" Id="switchboard" Version="$VER" Publisher="mauricejansz" />
    <DisplayName>Switchboard companion</DisplayName>
    <Description xml:space="preserve">Lets the Switchboard window answer, reply to, stop, close and jump to the Claude Code sessions running in your terminals.</Description>
    <Categories>Other</Categories>
    <GalleryFlags>Public</GalleryFlags>
    <Properties><Property Id="Microsoft.VisualStudio.Code.Engine" Value="^1.75.0" /></Properties>
  </Metadata>
  <Installation><InstallationTarget Id="Microsoft.VisualStudio.Code"/></Installation>
  <Dependencies/>
  <Assets><Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true" /></Assets>
</PackageManifest>
XML
cat > "$STAGE/[Content_Types].xml" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension=".json" ContentType="application/json"/><Default Extension=".js" ContentType="application/javascript"/><Default Extension=".vsixmanifest" ContentType="text/xml"/><Default Extension=".txt" ContentType="text/plain"/></Types>
XML
(cd "$STAGE" && zip -qr ../switchboard-companion.vsix '[Content_Types].xml' extension.vsixmanifest extension)
echo "Packaged build/switchboard-companion.vsix ($VER)"
