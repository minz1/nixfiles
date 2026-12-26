{
  outputs =
    _:
    let
      lab = builtins.fromJSON (builtins.readFile ./lab.json);
      system = "x86_64-linux";
      stored = path: builtins.appendContext path { ${path}.path = true; };
      base = stored lab.toplevel;
      built =
        name: script: inputs:
        derivation (
          {
            inherit name system;
            builder = "${base}/sw/bin/bash";
            args = [
              "-euc"
              script
            ];
            PATH = "${base}/sw/bin";
            allowSubstitutes = false;
          }
          // inputs
        );

      random = built "lab-random" "cat /proc/sys/kernel/random/uuid > $out" { };
      etc =
        built "etc"
          ''
            cp -a --no-preserve=ownership "$base" "$out"
            chmod -R u+w "$out"
            printf %s "$release" > "$out/lab-release"
            ln -s "$out/lab-release" "$out/etc/lab-release"
            ln -s "$random" "$out/etc/lab-random"
          ''
          {
            inherit random;
            base = stored lab.etc;
            release = builtins.readFile ./release;
          };
      toplevel =
        built lab.name
          ''
            cp -a --no-preserve=ownership "$base" "$out"
            chmod -R u+w "$out"
            ln -sfn "$etc/etc" "$out/etc"
            grep -rlF -e "$base" -e "$baseEtc" "$out" \
              | xargs sed -i -e "s|$base|$out|g" -e "s|$baseEtc|$etc|g"
          ''
          {
            inherit base etc;
            baseEtc = stored lab.etc;
          };
    in
    {
      packages.${system} = { inherit random; };
      checks.${system} = builtins.listToAttrs (
        map (name: {
          inherit name;
          value = built name "echo ok > $out" { };
        }) lab.checks
      );
      nixosConfigurations.${lab.host}.config.system = {
        build.toplevel = toplevel;
        nixos.revision = lab.revision;
      };
    };
}
