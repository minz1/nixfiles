{ pkgs }:
pkgs.runCommand "lab-attic-token-key" { nativeBuildInputs = [ pkgs.openssl ]; } ''
  openssl genrsa -traditional 2048 | base64 -w0 > $out
''
