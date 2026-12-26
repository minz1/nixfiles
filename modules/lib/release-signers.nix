{ lib }:
let
  wellFormed =
    line: builtins.match ''[^ #]+ namespaces="git" ssh-ed25519 [A-Za-z0-9+/]+=*( .*)?'' line != null;
in
{
  usable =
    text:
    let
      lines = lib.filter (line: line != "") (lib.splitString "\n" text);
    in
    lines != [ ] && lib.all wellFormed lines;
}
