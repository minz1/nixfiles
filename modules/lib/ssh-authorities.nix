{ lib }:
let
  trust = [
    "AuthorizedPrincipalsCommand"
    "AuthorizedPrincipalsFile"
    "TrustedUserCAKeys"
  ];
  strings =
    value:
    if lib.isStringLike value then
      [ (toString value) ]
    else if lib.isList value then
      lib.concatMap strings value
    else if lib.isAttrs value then
      lib.attrNames value ++ lib.concatMap strings (lib.attrValues value)
    else
      [ ];
  oneLine = value: !lib.any (text: lib.hasInfix "\n" text || lib.hasInfix "\r" text) (strings value);
  named =
    text:
    lib.filter (keyword: lib.hasInfix (lib.toLower keyword) (lib.toLower text)) (
      trust ++ [ "Include" ]
    );
  isTrust = key: lib.elem (lib.toLower key) (map lib.toLower trust);
  unset =
    value:
    lib.elem value [
      null
      "none"
    ];
  hasMatch =
    text:
    lib.any (line: builtins.match "[[:space:]]*match([[:space:]=].*)?" (lib.toLower line) != null) (
      lib.splitString "\n" text
    );
  heredocUnsafe =
    text:
    lib.any (token: lib.hasInfix token text) [
      "$"
      "`"
      "\\"
    ]
    || lib.any (line: lib.trim line == "EOL") (lib.splitString "\n" text);
in
{
  inherit
    hasMatch
    heredocUnsafe
    named
    oneLine
    trust
    ;

  inSettings =
    settings:
    lib.filter (
      key:
      let
        value = settings.${key};
      in
      !oneLine [
        key
        value
      ]
      || hasMatch key
      || lib.any (text: named text != [ ]) (strings value)
      || (named key != [ ] && !(isTrust key && unset value))
    ) (lib.attrNames settings);
}
