{
  fetchurl,
  mongodb-ce,
}:

let
  version = "8.0.38";
in
mongodb-ce.overrideAttrs {
  inherit version;
  src = fetchurl {
    url = "https://fastdl.mongodb.org/linux/mongodb-linux-x86_64-ubuntu2404-${version}.tgz";
    hash = "sha256-KIXUOCvUe5a/rz7cfewO9ERj4+KnlHn1hNIN62GCzak=";
  };
}
