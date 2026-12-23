{
  config,
  lib,
  pkgs,
  node,
  topology,
  endpoints,
  mkHardened,
  ...
}:

let
  user = "jellyfin-reconcile";
  cfg = config.services.jellyfin;
  inherit (cfg) transcoding;
  hosts = topology.contracts.publicHosts;
  port = topology.contracts.localPorts.minz-media-0.jellyfin.port;
  loopback = "127.0.0.1";
  seerrUrl = "http://${loopback}:${toString config.services.seerr.port}";
  seerrSettings = "/run/${user}/seerr-settings.json";
  ldapBase = "dc=ldap,dc=goauthentik,dc=io";

  arrUrl =
    app:
    "https://${node.networks.incus_bridge.ip}:${toString topology.services.media-caddy.port}/${app}";
  arrMapping = app: "https://${hosts.jellyfin}|https://${hosts.arr}/${app}";
  arrInstance = app: name: {
    secret = "${app}_api_key";
    entries = [
      {
        Name = name;
        Url = arrUrl app;
        UrlMappings = arrMapping app;
        Enabled = true;
      }
    ];
  };

  repositories = {
    stable = {
      Name = "Jellyfin Stable";
      Url = "https://repo.jellyfin.org/files/plugin/manifest.json";
      Enabled = true;
    };
    iamparadox = {
      Name = "IAmParadox27";
      Url = "https://www.iamparadox.dev/jellyfin/plugins/manifest.json";
      Enabled = true;
    };
    smartlists = {
      Name = "SmartLists";
      Url = "https://raw.githubusercontent.com/jyourstone/jellyfin-plugin-manifest/main/manifest.json";
      Enabled = true;
    };
    enhanced = {
      Name = "Jellyfin Enhanced";
      Url = "https://raw.githubusercontent.com/n00bcodr/jellyfin-plugins/main/manifest.json";
      Enabled = true;
    };
  };

  tmdb = "TheMovieDb";
  omdb = "The Open Movie Database";
  tvdb = "TheTVDB";
  embedded = "Embedded Image Extractor";
  grabber = "Screen Grabber";

  section = OrderIndex: SectionId: limit: ViewMode: {
    inherit SectionId OrderIndex ViewMode;
    Enabled = true;
    LowerLimit = limit;
    UpperLimit = limit;
  };
  disabledSection = SectionId: {
    inherit SectionId;
    Enabled = false;
  };

  spec = {
    url = "http://${loopback}:${toString port}";
    username = "admin";
    readyTimeout = 240;
    inherit seerrSettings;
    secretFiles = {
      admin_password = config.sops.secrets.jellyfin_reconcile_admin_password.path;
      ldap_bind_password = config.sops.secrets.jellyfin_ldap_bind_password.path;
      sonarr_api_key = config.sops.secrets.jellyfin_sonarr_api_key.path;
      radarr_api_key = config.sops.secrets.jellyfin_radarr_api_key.path;
    };

    system = {
      ServerName = config.networking.hostName;
      UICulture = "en-US";
      PreferredMetadataLanguage = "en";
      MetadataCountryCode = "US";
      RemoteClientBitrateLimit = 20000000;
      EnableMetrics = false;
      QuickConnectAvailable = true;
      EnableSlowResponseWarning = true;
      SlowResponseThresholdMs = 500;
      ActivityLogRetentionDays = 30;
      PluginRepositories = [
        repositories.stable
        repositories.iamparadox
        repositories.smartlists
        repositories.enhanced
      ];
    };

    network = {
      InternalHttpPort = port;
      PublicHttpPort = port;
      InternalHttpsPort = 8920;
      PublicHttpsPort = 8920;
      EnableHttps = false;
      RequireHttps = false;
      AutoDiscovery = false;
      EnableIPv4 = true;
      EnableIPv6 = false;
      EnableRemoteAccess = true;
      LocalNetworkAddresses = [ loopback ];
      LocalNetworkSubnets = [
        "192.168.0.0/24"
        "10.10.0.0/24"
      ];
      KnownProxies = [ loopback ];
      IgnoreVirtualInterfaces = true;
      VirtualInterfaceNames = [ "veth" ];
      EnablePublishedServerUriByRequest = false;
    };

    encoding = {
      HardwareAccelerationType = cfg.hardwareAcceleration.type;
      QsvDevice = cfg.hardwareAcceleration.device;
      EncodingThreadCount = if transcoding.threadCount == null then -1 else transcoding.threadCount;
      EnableHardwareEncoding = transcoding.enableHardwareEncoding;
      EnableThrottling = transcoding.throttleTranscoding;
      ThrottleDelaySeconds = 180;
      EnableSegmentDeletion = transcoding.deleteSegments;
      SegmentKeepSeconds = 720;
      EnableTonemapping = transcoding.enableToneMapping;
      TonemappingAlgorithm = "bt2390";
      EnableSubtitleExtraction = transcoding.enableSubtitleExtraction;
      H264Crf = transcoding.h264Crf;
      H265Crf = transcoding.h265Crf;
      AllowHevcEncoding = transcoding.hardwareEncodingCodecs.hevc;
      AllowAv1Encoding = transcoding.hardwareEncodingCodecs.av1;
      EnableIntelLowPowerH264HwEncoder = transcoding.enableIntelLowPowerEncoding;
      EnableIntelLowPowerHevcHwEncoder = transcoding.enableIntelLowPowerEncoding;
      EnableDecodingColorDepth10Hevc = transcoding.hardwareDecodingCodecs.hevc10bit;
      EnableDecodingColorDepth10HevcRext = transcoding.hardwareDecodingCodecs.hevcRExt10bit;
      EnableDecodingColorDepth12HevcRext = transcoding.hardwareDecodingCodecs.hevcRExt12bit;
      HardwareDecodingCodecs = lib.attrNames (
        lib.filterAttrs (
          name: enabled: enabled && !lib.hasSuffix "bit" name
        ) transcoding.hardwareDecodingCodecs
      );
    };

    libraries = {
      TV.types = {
        Series = {
          MetadataFetchers = [
            tmdb
            omdb
          ];
          ImageFetchers = [
            tmdb
            "Fanart"
          ];
          ImageFetcherOrder = [
            "Fanart"
            tmdb
          ];
        };
        Season = {
          MetadataFetchers = [ tmdb ];
          ImageFetchers = [
            tmdb
            "Fanart"
          ];
          ImageFetcherOrder = [
            "Fanart"
            tmdb
          ];
        };
        Episode = {
          MetadataFetchers = [ tmdb ];
          MetadataFetcherOrder = [ tmdb ];
          ImageFetchers = [
            tmdb
            omdb
            embedded
            grabber
          ];
        };
      };
      Movies.types.Movie = {
        MetadataFetchers = [
          tmdb
          omdb
        ];
        MetadataFetcherOrder = [
          tmdb
          omdb
        ];
        ImageFetchers = [
          tmdb
          omdb
          embedded
          grabber
          "Fanart"
        ];
        ImageFetcherOrder = [
          embedded
          "Fanart"
          grabber
          omdb
          tmdb
        ];
      };
      Anime.types = {
        Series = {
          MetadataFetchers = [
            tvdb
            tmdb
            omdb
          ];
          ImageFetchers = [
            tvdb
            tmdb
            "Fanart"
          ];
          ImageFetcherOrder = [
            "Fanart"
            tmdb
            tvdb
          ];
        };
        Season = {
          MetadataFetchers = [
            tvdb
            tmdb
          ];
          ImageFetchers = [
            tvdb
            tmdb
            "Fanart"
          ];
          ImageFetcherOrder = [
            "Fanart"
            tmdb
            tvdb
          ];
        };
        Episode.MetadataFetchers = [
          tvdb
          tmdb
          omdb
        ];
      };
      "Fan Edits" = {
        collectionType = "tvshows";
        paths = [ "/data/library/custom-tv" ];
        options = {
          MetadataSavers = [ ];
          DisabledLocalMetadataReaders = [ ];
          LocalMetadataReaderOrder = [ "Nfo" ];
          AutomaticRefreshIntervalDays = 0;
          EnableInternetProviders = false;
          EnableChapterImageExtraction = false;
          ExtractChapterImagesDuringLibraryScan = false;
          EnableTrickplayImageExtraction = false;
          SaveLocalMetadata = false;
        };
        types = {
          Series = {
            MetadataFetchers = [ ];
            ImageFetchers = [ ];
          };
          Season = {
            MetadataFetchers = [ ];
            ImageFetchers = [ ];
          };
          Episode = {
            MetadataFetchers = [ ];
            ImageFetchers = [ grabber ];
          };
        };
      };
    };

    plugins = [
      {
        name = "Chapter Segments Provider";
        id = "698b6f3314ca49b59d79fc3c0ab941f5";
        version = "5.0.0.0";
        repository = repositories.stable.Url;
      }
      {
        name = "Fanart";
        id = "170a157fac6c437aabddca9c25cebd39";
        version = "15.0.0.0";
        repository = repositories.stable.Url;
      }
      {
        name = "File Transformation";
        id = "5e87cc92571a4d8d8d98d2d4147f9f90";
        version = "3.0.3.0";
        repository = repositories.iamparadox.Url;
      }
      {
        name = "Playback Reporting";
        id = "5c53438191a343cb907a35aa02eb9d2c";
        version = "19.0.0.0";
        repository = repositories.stable.Url;
      }
      {
        name = "LDAP Authentication";
        id = "958aad6637844d2ab89aa7b6fab6e25c";
        version = "24.0.0.0";
        repository = repositories.stable.Url;
        secrets.LdapBindPassword = "ldap_bind_password";
        preserve = [
          "LdapUsers"
          "EnabledFolders"
        ];
        settings = {
          LdapServer = "${topology.services.authentik-ldaps.host}.internal";
          LdapPort = endpoints.authentik-ldaps.port;
          UseSsl = true;
          UseStartTls = false;
          SkipSslVerify = false;
          LdapBindUser = "cn=ldap-bind,ou=service-accounts,ou=goauthentik.io,${ldapBase}";
          LdapBaseDn = ldapBase;
          LdapSearchFilter = "(memberOf=cn=jellyfin-users,ou=groups,${ldapBase})";
          LdapAdminBaseDn = "";
          LdapAdminFilter = "(enabledService=JellyfinAdministrator)";
          EnableLdapAdminFilterMemberUid = false;
          LdapSearchAttributes = "uid, cn, mail, displayName";
          CreateUsersFromLdap = true;
          AllowPassChange = false;
          LdapUidAttribute = "uid";
          LdapUsernameAttribute = "cn";
          LdapPasswordAttribute = "userPassword";
          EnableLdapProfileImageSync = false;
          RemoveImagesNotInLdap = false;
          EnableAllFolders = true;
          PasswordResetUrl = "https://${hosts.auth}/if/flow/account-recovery/";
        };
      }
      {
        name = "Home Screen Sections";
        id = "b8298e012697407ab44daa8dc795e850";
        version = "3.0.4.0";
        repository = repositories.iamparadox.Url;
        secrets.JellyseerrApiKey = "seerr_api_key";
        settings = {
          Enabled = true;
          LazyLoadEnabled = false;
          NumSectionsPerPage = 14;
          AllowUserOverride = true;
          JellyseerrUrl = seerrUrl;
          JellyseerrExternalUrl = "https://${hosts.seerr}";
          JellyseerrPreferredLanguages = "en";
          FilterUpcomingByLibraryAccess = true;
          DeveloperMode = false;
          CacheTimeoutSeconds = 86400;
        };
        newSection.AllowUserOverride = true;
        sections =
          map disabledSection [
            "Discover"
            "DiscoverTV"
            "DiscoverMovies"
            "UpcomingShows"
            "UpcomingMovies"
            "UpcomingMusic"
            "UpcomingBooks"
          ]
          ++ [
            (section 0 "MyMedia" 1 "Small")
            (section 1 "ContinueWatchingNextUp" 1 "Landscape")
            (section 2 "RecentlyAddedInLibrary" 3 "Portrait")
            (section 4 "BecauseYouWatched" 2 "Portrait")
            (section 5 "Genre" 2 "Portrait")
            (section 6 "HiddenGems" 1 "Portrait")
            (section 7 "Decade" 1 "Portrait")
            (section 8 "Starring" 1 "Portrait")
            (section 11 "MyJellyseerrRequests" 1 "Portrait")
          ];
      }
      {
        name = "Jellyfin Enhanced";
        id = "f69e946a4b3c4e9a8f0a8d7c1b2c4d9b";
        version = "12.19.0.0";
        repository = repositories.enhanced.Url;
        secrets = {
          JellyseerrApiKey = "seerr_api_key";
          SonarrApiKey = "sonarr_api_key";
          RadarrApiKey = "radarr_api_key";
        };
        preserve = [
          "MdblistApiKey"
          "Shortcuts"
        ];
        settings = {
          JellyseerrEnabled = true;
          JellyseerrUrls = seerrUrl;
          ArrLinksEnabled = true;
          SonarrUrl = arrUrl "sonarr";
          RadarrUrl = arrUrl "radarr";
          BazarrUrl = arrUrl "bazarr";
          SonarrUrlMappings = arrMapping "sonarr";
          RadarrUrlMappings = arrMapping "radarr";
          BazarrUrlMappings = arrMapping "bazarr";
          SpoilerBlurEnabled = true;
        };
        instances = {
          SonarrInstances = arrInstance "sonarr" "Sonarr";
          RadarrInstances = arrInstance "radarr" "Radarr";
        };
      }
      {
        name = "SmartLists";
        id = "a0a2a7b2747a41138b39757a9d267c79";
        version = "12.3.1.0";
        repository = repositories.smartlists.Url;
        settings = {
          PlaylistNamePrefix = "";
          PlaylistNameSuffix = "";
          DefaultAutoRefresh = "OnLibraryChanges";
          ShowSmartListBadge = true;
          EnableUserPage = true;
        };
      }
      {
        name = "TheTVDB";
        id = "a677c0dafac54cde941a7134223f14c8";
        version = "24.0.0.0";
        repository = repositories.stable.Url;
        settings = {
          OriginalTitle = true;
          IncludeMissingSpecials = true;
        };
      }
    ];
  };

  pyScript =
    name: file:
    lib.getExe (
      pkgs.writers.writePython3Bin name { flakeIgnore = [ "E501" ]; } (
        builtins.readFile ../../scripts/${file}
      )
    );
  jsonFile = name: value: pkgs.writeText "${name}.json" (builtins.toJSON value);

  ownedSecret = key: sopsFile: {
    inherit key sopsFile;
    owner = user;
  };

  logging.Serilog.MinimumLevel.Override."Emby.Server.Implementations.Session.SessionManager" =
    "Warning";
in
{
  users.users.${user} = {
    isSystemUser = true;
    group = user;
  };
  users.groups.${user} = { };

  sops.secrets = {
    jellyfin_reconcile_admin_password = {
      key = "jellyfin_admin_password";
      owner = user;
    };
    jellyfin_ldap_bind_password = ownedSecret "ldap_bind_password" ../../secrets/shared/jellyfin-ldap.yaml;
    jellyfin_sonarr_api_key = ownedSecret "sonarr_api_key" ../../secrets/shared/arr.yaml;
    jellyfin_radarr_api_key = ownedSecret "radarr_api_key" ../../secrets/shared/arr.yaml;
  };

  systemd.services.jellyfin.serviceConfig.ExecStartPre = [
    "${pyScript "jellyfin-network-xml" "jellyfin_network_xml.py"} ${jsonFile "jellyfin-network" spec.network} ${cfg.configDir}/network.xml"
    "${pyScript "jellyfin-network-xml" "jellyfin_network_xml.py"} --json ${jsonFile "jellyfin-logging" logging} ${cfg.configDir}/logging.json"
  ];

  systemd.services.jellyfin-reconcile = {
    description = "Apply the declared Jellyfin settings and plugins through its API";
    restartIfChanged = false;
    reloadIfChanged = false;
    after = [
      "jellyfin.service"
      "jellyfin-init.service"
      "seerr.service"
    ];
    requisite = [ "jellyfin.service" ];
    serviceConfig = mkHardened { } // {
      Type = "oneshot";
      User = user;
      Group = user;
      ExecStart = "${pyScript "jellyfin-reconcile" "jellyfin_reconcile.py"} ${jsonFile "jellyfin-reconcile" spec}";
      BindReadOnlyPaths = [ "-/var/lib/private/seerr/settings.json:${seerrSettings}" ];
      ProtectSystem = "strict";
      TimeoutStartSec = "15min";
      SuccessExitStatus = "SIGTERM";
    };
  };
  systemd.timers.jellyfin-reconcile = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "5min";
    };
  };
  systemd.timers.jellyfin-reconcile-after-start = {
    wantedBy = [ "jellyfin.service" ];
    after = [ "jellyfin.service" ];
    partOf = [ "jellyfin.service" ];
    timerConfig = {
      Unit = "jellyfin-reconcile.service";
      OnActiveSec = "2min";
      AccuracySec = "1us";
    };
  };
}
