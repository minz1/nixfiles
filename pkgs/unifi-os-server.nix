{
  lib,
  stdenvNoCC,
  fetchurl,
  binwalk,
  coreutils,
  findutils,
  gnugrep,
  gnutar,
}:

let
  version = "5.1.42";
  imageTag = "c9603dec9010";
in
stdenvNoCC.mkDerivation {
  pname = "unifi-os-server";
  inherit version;

  src = fetchurl {
    url = "https://fw-download.ubnt.com/data/unifi-os-server/5172-linux-x64-${version}-12e9e3cf-8f8b-4e54-928c-76b80a10c8a4.42-x64";
    hash = "sha256-9hEek5akLHQBb13emwH770hqb+ae/hN5Nebji3wi+U0=";
  };

  nativeBuildInputs = [
    binwalk
    coreutils
    findutils
    gnugrep
    gnutar
  ];

  dontUnpack = true;

  installPhase = ''
    set -euo pipefail
    runHook preInstall

    work="$PWD/work"
    mkdir -p "$work"
    cp "$src" "$work/unifi-os-installer"
    chmod u+w "$work/unifi-os-installer"
    cd "$work"

    binwalk --threads 1 -e ./unifi-os-installer > /dev/null

    image_tar="$(find . -type f -name image.tar | head -n1)"
    if [ -z "$image_tar" ]; then
      echo "Could not find embedded image.tar in UniFi OS Server installer" >&2
      exit 1
    fi

    tar -xOf "$image_tar" manifest.json | grep -q "\"uosserver:${imageTag}\""

    mkdir -p "$out"
    cp "$image_tar" "$out/image.tar"

    runHook postInstall
  '';

  passthru = {
    inherit imageTag;
  };

  meta = {
    description = "Extracted OCI image archive from the Ubiquiti UniFi OS Server installer";
    homepage = "https://help.ui.com/hc/en-us/articles/34210126298775-Self-Hosting-UniFi";
    license = lib.licenses.unfree;
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
