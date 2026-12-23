let
  caddyPlugins = {
    crowdsecBouncer = {
      name = "github.com/hslatman/caddy-crowdsec-bouncer/http";
      module = "github.com/hslatman/caddy-crowdsec-bouncer";
      version = "v0.15.2";
    };
    forwardproxy = {
      name = "github.com/caddyserver/forwardproxy";
      version = "v0.0.0-20260321230143-0aab84dad4fc";
    };
    layer4 = {
      name = "github.com/mholt/caddy-l4";
      version = "v0.1.3";
    };
  };

  spec = plugin: "${plugin.name}@${plugin.version}";
in
{
  images = {
    actRunner = {
      image = "ghcr.io/catthehacker/ubuntu:act-24.04@sha256:19619a010b204f44c5340bff7d39b68551109fe6a56a53f75201ea91e05d4270";
    };
    bindery = {
      image = "ghcr.io/vavallee/bindery:v1.57.0@sha256:6f07142bec247e27bcbfb764e3f10068f13ba80a879791e3119550e062fd247a";
    };
    comet = {
      image = "ghcr.io/g0ldyy/comet:latest@sha256:31a41fa64ed2e174fe0bae915a168a0c77ae4bca17b7efb8fa3a31d7c9f164ea";
    };
    flaresolverr = {
      image = "ghcr.io/flaresolverr/flaresolverr:latest@sha256:c80ae007ce2ccdcd217a12426e4f039ef763ff90738c808d38810c3e59323767";
    };
    minecraftServer = {
      image = "docker.io/itzg/minecraft-server:java21@sha256:91a15127cc8c92f0cbd0464377c04f1224bf1c96e46c9a1c1fb1dc92842f4aea";
    };
    seadexerr = {
      image = "ghcr.io/ryder-c/seadexerr:v3.2.0@sha256:a4ae04b9eb29120d16a6adaf9520c810cd3d24e2fddcd72209ba24b2971d0483";
    };
    zilean = {
      image = "ipromknight/zilean:latest@sha256:1b828ac0604235de7adb7757d11c88c1b3bb1a6319071b0c9d99325bc0f9d477";
    };
    zileanPostgres = {
      image = "docker.io/library/postgres:18-alpine@sha256:1018733457011bf88d81db98cf43aac6d5150afc18787dbe204771fedf80ff95";
    };
  };

  caddyBuilds = with caddyPlugins; {
    authentik = {
      plugins = map spec [ layer4 ];
      hash = "sha256-twZqaTXvLUkywYEut5nYvFM3zoXa8AotXltz+gUZV30=";
    };
    edge = {
      plugins = map spec [
        crowdsecBouncer
        layer4
      ];
      hash = "sha256-iJDmSt7GIswZnF2ni5kZHBUjPXOCkPM9Q4qeD50+Y44=";
    };
    game = {
      plugins = map spec [ forwardproxy ];
      hash = "sha256-EZYpYvAryPsRLQ7cg4wOXREOYqjg/MPCgowxHo25XJE=";
    };
  };
}
