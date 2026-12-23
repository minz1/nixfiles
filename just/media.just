flake := justfile_directory()

[doc("Call a media app API on minz-media-0: <sonarr|radarr|prowlarr|seerr|jellyfin> METHOD PATH [body|@file|-]. Non-GET needs --write; secrets are redacted on the host.")]
[no-cd]
[positional-arguments]
api *args:
    @nix run {{ flake }}#media-api-remote -- "$@"
