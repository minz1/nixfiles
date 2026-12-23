import contextlib
import copy
import http.server
import io
import json
import os
import tempfile
import threading
import unittest
import unittest.mock
import urllib.parse
import xml.etree.ElementTree as ET

import jellyfin_network_xml as nx
import jellyfin_reconcile as jr

LDAP = "958aad6637844d2ab89aa7b6fab6e25c"
HOME = "b8298e012697407ab44daa8dc795e850"
ENHANCED = "f69e946a4b3c4e9a8f0a8d7c1b2c4d9b"
FANART = "170a157fac6c437aabddca9c25cebd39"
REPO = "https://repo.example/manifest.json"
TOKEN = "tok-secret"
SECRETS = {
    "admin_password": "admin-secret",
    "ldap_bind_password": "ldap-secret",
    "sonarr_api_key": "sonarr-secret",
}


def base_spec():
    return {
        "username": "admin",
        "readyTimeout": 0,
        "system": {"ServerName": "media", "PluginRepositories": [{"Name": "R", "Url": REPO, "Enabled": True}]},
        "network": {"AutoDiscovery": False, "LocalNetworkAddresses": ["127.0.0.1"]},
        "encoding": {"EnableSegmentDeletion": True},
        "libraries": {"TV": {"types": {"Episode": {"MetadataFetchers": ["TheMovieDb"]}}}},
        "plugins": [
            {"name": "Fanart", "id": FANART, "version": "15.0.0.0", "repository": REPO},
            {
                "name": "LDAP Authentication", "id": LDAP, "version": "24.0.0.0", "repository": REPO,
                "settings": {"LdapServer": "auth.internal"},
                "secrets": {"LdapBindPassword": "ldap_bind_password"},
                "preserve": ["LdapUsers", "EnabledFolders"],
            },
            {
                "name": "Home Screen Sections", "id": HOME, "version": "3.0.4.0", "repository": REPO,
                "settings": {"Enabled": True},
                "secrets": {"JellyseerrApiKey": "seerr_api_key"},
                "newSection": {"AllowUserOverride": True},
                "sections": [{"SectionId": "Discover", "Enabled": False}, {"SectionId": "Genre", "Enabled": True, "OrderIndex": 5}],
            },
            {
                "name": "Jellyfin Enhanced", "id": ENHANCED, "version": "12.19.0.0", "repository": REPO,
                "secrets": {"SonarrApiKey": "sonarr_api_key"},
                "preserve": ["MdblistApiKey", "Shortcuts"],
                "instances": {"SonarrInstances": {
                    "secret": "sonarr_api_key",
                    "entries": [{"Name": "Sonarr", "Url": "https://arr/sonarr", "UrlMappings": "a|b", "Enabled": True}],
                }},
            },
        ],
    }


class FakeJellyfin:
    def __init__(self):
        self.calls = []
        self.fail = {}
        self.drop_keys = set()
        self.mangle = {}
        self.redirect = None
        self.install_status = "Restart"
        self.installs = True
        self.wizard = True
        self.sessions = 0
        self.created = []
        self.config = {
            "system": {"ServerName": "old", "PluginRepositories": [], "CachePath": "/keep"},
            "network": {"AutoDiscovery": True, "LocalNetworkAddresses": [], "KnownProxies": ["127.0.0.1"]},
            "encoding": {"EnableSegmentDeletion": False, "EncoderAppPathDisplay": "/nix/ffmpeg"},
        }
        self.libraries = [{
            "Name": "TV", "ItemId": "abc",
            "LibraryOptions": {
                "PathInfos": [{"Path": "/data/library/tv"}],
                "TypeOptions": [
                    {"Type": "Series", "MetadataFetchers": ["X"]},
                    {"Type": "Episode", "MetadataFetchers": ["TheMovieDb", "OMDb"], "ImageOptions": [{"Type": "Primary"}]},
                ],
            },
        }]
        self.plugins = [
            {"Id": FANART, "Version": "16.0.0.0", "Status": "Active"},
            {"Id": LDAP, "Version": "24.0.0.0", "Status": "Active"},
            {"Id": HOME, "Version": "3.0.4.0", "Status": "Active"},
            {"Id": ENHANCED, "Version": "12.19.0.0", "Status": "Active"},
        ]
        self.plugin_config = {
            LDAP: {"LdapServer": "contoso", "LdapBindPassword": "old", "LdapUsers": [{"LdapUid": "u1"}], "EnabledFolders": ["f"]},
            HOME: {"Enabled": False, "SectionSettings": [
                {"SectionId": "TopTen", "Enabled": True, "ViewMode": "Square"},
                {"SectionId": "Discover", "Enabled": True, "AllowUserOverride": False},
            ]},
            ENHANCED: {"SonarrApiKey": "old", "MdblistApiKey": "keep", "Shortcuts": [1], "SonarrInstances": json.dumps(
                [{"Name": "Old", "Url": "https://arr/sonarr/", "ApiKey": "old", "PathMappings": "p"}])},
        }

    def posts(self):
        return [path for method, path, _ in self.calls if method == "POST" and not path.startswith(("/Users", "/Sessions"))]

    def handle(self, method, target, body, token):
        parsed = urllib.parse.urlsplit(target)
        path = urllib.parse.unquote(parsed.path)
        self.calls.append((method, path, body))
        if self.redirect and token:
            return 302, None
        if (method, path) in self.fail:
            return self.fail[(method, path)], None
        if path == "/System/Info/Public":
            return 200, {"StartupWizardCompleted": self.wizard}
        if path == "/Users/AuthenticateByName":
            if body != {"Username": "admin", "Pw": SECRETS["admin_password"]}:
                return 401, None
            self.sessions += 1
            return 200, {"AccessToken": TOKEN}
        if token != TOKEN:
            return 401, None
        if path == "/Sessions/Logout":
            self.sessions -= 1
            return 204, None
        if path.startswith("/System/Configuration"):
            return self.document(method, self.config, path.removeprefix("/System/Configuration").strip("/") or "system", body)
        if path == "/Library/VirtualFolders":
            if method == "GET":
                return 200, self.libraries
            query = dict(urllib.parse.parse_qsl(parsed.query))
            self.created.append((query, body))
            options = {**copy.deepcopy(body["LibraryOptions"]), "MetadataSavers": None, "TypeOptions": []}
            self.libraries.append({"Name": query["name"], "ItemId": "new", "LibraryOptions": options})
            return 204, None
        if path == "/Library/VirtualFolders/LibraryOptions":
            library = next(lib for lib in self.libraries if lib["ItemId"] == body["Id"])
            library["LibraryOptions"] = copy.deepcopy(body["LibraryOptions"])
            self.mangle.get(path, lambda doc: None)(library["LibraryOptions"])
            return 204, None
        if path == "/Plugins":
            return 200, self.plugins
        if path.startswith("/Packages/Installed/"):
            query = dict(urllib.parse.parse_qsl(parsed.query))
            if self.installs:
                self.plugins.append({"Id": query["assemblyGuid"], "Version": query["version"], "Status": self.install_status})
            self.installed = (path.rsplit("/", 1)[1], query)
            return 204, None
        if path.startswith("/Plugins/"):
            plugin = path.split("/")[2]
            if plugin not in self.plugin_config:
                return 404, None
            return self.document(method, self.plugin_config, plugin, body)
        return 404, None

    def document(self, method, store, key, body):
        if method == "GET":
            return 200, store[key]
        store[key] = {k: v for k, v in body.items() if k not in self.drop_keys}
        self.mangle.get(key, lambda doc: None)(store[key])
        return 204, None


class Base(unittest.TestCase):
    def setUp(self):
        self.fake = fake = FakeJellyfin()

        class Handler(http.server.BaseHTTPRequestHandler):
            def serve(self):
                raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                auth = self.headers.get("Authorization", "")
                token = auth.split('Token="')[1].rstrip('"') if "Token=" in auth else None
                status, reply = fake.handle(self.command, self.path, json.loads(raw) if raw else None, token)
                data = b"" if reply is None else json.dumps(reply).encode()
                self.send_response(status)
                if status == 302:
                    self.send_header("Location", fake.redirect)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_GET = do_POST = serve

            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01})
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name
        self.files = {}
        for name, value in SECRETS.items():
            self.files[name] = self.write(name, value + "\n")
        self.seerr = self.write("settings.json", json.dumps({"main": {"apiKey": "seerr-secret"}}))
        self.spec = base_spec()

    def write(self, name, text):
        path = os.path.join(self.dir, name)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text)
        return path

    def plugin(self, plugin_id):
        return next(p for p in self.fake.plugins if p["Id"] == plugin_id)

    def run_pass(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = jr.run(self.spec, jr.Jellyfin(self.url), jr.Secrets(self.files, self.seerr))
        self.output = out.getvalue()
        for secret in [*SECRETS.values(), "seerr-secret", TOKEN]:
            self.assertNotIn(secret, self.output)
        return code


class PassTest(Base):
    def test_converges_then_writes_nothing(self):
        self.assertEqual(self.run_pass(), 0)
        self.assertIn("failures=0", self.output)
        self.fake.calls.clear()
        self.assertEqual(self.run_pass(), 0)
        self.assertEqual(self.fake.posts(), [])
        self.assertIn("pass complete changes=0 failures=0", self.output)
        self.assertEqual(self.fake.sessions, 0)

    def test_undeclared_settings_survive(self):
        self.run_pass()
        self.assertEqual(self.fake.config["system"]["CachePath"], "/keep")
        self.assertEqual(self.fake.config["network"], {
            "AutoDiscovery": False, "LocalNetworkAddresses": ["127.0.0.1"], "KnownProxies": ["127.0.0.1"]})
        self.assertEqual(self.fake.config["encoding"], {
            "EnableSegmentDeletion": True, "EncoderAppPathDisplay": "/nix/ffmpeg"})

    def test_library_payload_keeps_paths_and_other_types(self):
        self.run_pass()
        body = next(b for _, p, b in self.fake.calls if p == "/Library/VirtualFolders/LibraryOptions")
        self.assertEqual(set(body), {"Id", "LibraryOptions"})
        self.assertEqual(body["LibraryOptions"], {
            "PathInfos": [{"Path": "/data/library/tv"}],
            "TypeOptions": [
                {"Type": "Series", "MetadataFetchers": ["X"]},
                {"Type": "Episode", "MetadataFetchers": ["TheMovieDb"], "ImageOptions": [{"Type": "Primary"}]},
            ],
        })

    def test_ldap_keeps_users_and_folders(self):
        self.run_pass()
        self.assertEqual(self.fake.plugin_config[LDAP], {
            "LdapServer": "auth.internal", "LdapBindPassword": "ldap-secret",
            "LdapUsers": [{"LdapUid": "u1"}], "EnabledFolders": ["f"]})

    def test_declaring_ldap_users_is_refused(self):
        self.spec["plugins"][1]["settings"]["LdapUsers"] = []
        self.assertEqual(self.run_pass(), 1)
        self.assertEqual(self.fake.plugin_config[LDAP]["LdapServer"], "contoso")

    def test_sections_merge_by_id(self):
        self.run_pass()
        self.assertEqual(self.fake.plugin_config[HOME]["SectionSettings"], [
            {"SectionId": "TopTen", "Enabled": True, "ViewMode": "Square"},
            {"SectionId": "Discover", "Enabled": False, "AllowUserOverride": False},
            {"AllowUserOverride": True, "SectionId": "Genre", "Enabled": True, "OrderIndex": 5},
        ])

    def test_empty_sections_are_never_written(self):
        for bad in ([], None, "bad", ["str"]):
            with self.subTest(sections=bad):
                self.fake.calls.clear()
                self.fake.plugin_config[HOME]["SectionSettings"] = bad
                self.assertEqual(self.run_pass(), 1)
                self.assertNotIn(f"/Plugins/{HOME}/Configuration", self.fake.posts())
                self.assertIn("refusing to write over an empty or invalid SectionSettings", self.output)

    def test_enhanced_keys_and_instances(self):
        self.run_pass()
        config = self.fake.plugin_config[ENHANCED]
        self.assertEqual((config["SonarrApiKey"], config["MdblistApiKey"], config["Shortcuts"]), ("sonarr-secret", "keep", [1]))
        self.assertEqual(json.loads(config["SonarrInstances"]), [{
            "Name": "Sonarr", "Url": "https://arr/sonarr", "ApiKey": "sonarr-secret",
            "UrlMappings": "a|b", "PathMappings": "p", "Enabled": True}])

    def test_rotated_key_touches_only_its_plugin(self):
        self.run_pass()
        self.fake.calls.clear()
        self.write("sonarr_api_key", "sonarr-secret-2")
        self.assertEqual(self.run_pass(), 0)
        self.assertEqual(self.fake.posts(), [f"/Plugins/{ENHANCED}/Configuration"])


class PluginInstallTest(Base):
    def test_newer_version_is_left_alone(self):
        self.run_pass()
        self.assertFalse([p for p in self.fake.posts() if p.startswith("/Packages")])

    def test_missing_plugin_is_installed_and_config_waits(self):
        self.fake.plugins = [p for p in self.fake.plugins if p["Id"] != LDAP]
        del self.fake.plugin_config[LDAP]
        self.assertEqual(self.run_pass(), 0)
        self.assertEqual(self.fake.installed, ("LDAP Authentication", {
            "assemblyGuid": LDAP, "version": "24.0.0.0", "repositoryUrl": REPO}))
        self.assertIn("waiting for the next Jellyfin restart before updating settings", self.output)
        self.assertNotIn(f"/Plugins/{LDAP}/Configuration", self.fake.posts())

    def test_older_version_is_upgraded_numerically(self):
        self.fake.plugins[3]["Version"] = "12.9.0.0"
        self.assertEqual(self.run_pass(), 0)
        self.assertEqual(self.fake.installed[1]["version"], "12.19.0.0")
        self.assertNotIn(f"/Plugins/{ENHANCED}/Configuration", self.fake.posts())

    def test_highest_of_two_versions_counts(self):
        self.fake.plugins.insert(0, {"Id": LDAP.upper(), "Version": "23.0.0.0", "Status": "Superseded"})
        self.assertEqual(self.run_pass(), 0)
        self.assertFalse([p for p in self.fake.posts() if p.startswith("/Packages")])

    def test_unusable_status_fails_even_when_the_settings_match(self):
        self.run_pass()
        for status in ("Malfunctioned", "Disabled", "NotSupported", "Superseded", "Deleted", None):
            with self.subTest(status=status):
                self.plugin(FANART)["Status"] = status
                self.assertEqual(self.run_pass(), 1)
                self.assertIn(f"plugin Fanart: Jellyfin reports status {status}", self.output)
                self.assertIn("changes=0 failures=1", self.output)

    def test_malfunctioned_plugin_with_config_404_fails(self):
        self.plugin(LDAP)["Status"] = "Malfunctioned"
        del self.fake.plugin_config[LDAP]
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("plugin LDAP Authentication: Jellyfin reports status Malfunctioned", self.output)
        self.assertNotIn("waiting for the next Jellyfin restart", self.output)

    def test_broken_newest_version_is_not_hidden_by_an_older_one(self):
        self.fake.plugins.append({"Id": LDAP, "Version": "25.0.0.0", "Status": "NotSupported"})
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("plugin LDAP Authentication: Jellyfin reports status NotSupported", self.output)
        self.assertEqual(self.fake.plugin_config[LDAP]["LdapServer"], "contoso")
        self.assertNotIn(f"/Plugins/{LDAP}/Configuration", self.fake.posts())

    def test_active_plugin_with_config_404_fails(self):
        del self.fake.plugin_config[LDAP]
        self.assertEqual(self.run_pass(), 1)
        self.assertIn(f"GET /Plugins/{LDAP}/Configuration returned HTTP 404", self.output)

    def test_plugin_pending_restart_skips_config_update(self):
        self.plugin(LDAP)["Status"] = "Restart"
        del self.fake.plugin_config[LDAP]
        self.assertEqual(self.run_pass(), 0)
        self.assertIn("waiting for the next Jellyfin restart before updating settings", self.output)
        self.assertNotIn(f"/Plugins/{LDAP}/Configuration", self.fake.posts())

    def test_plugin_pending_restart_does_not_post_even_when_config_exists(self):
        self.plugin(LDAP)["Status"] = "Restart"
        self.assertEqual(self.run_pass(), 0)
        self.assertIn("waiting for the next Jellyfin restart before updating settings", self.output)
        self.assertNotIn(f"/Plugins/{LDAP}/Configuration", self.fake.posts())
        self.assertEqual(self.fake.plugin_config[LDAP]["LdapServer"], "contoso")

    def test_404_on_post_fails_for_active_plugin(self):
        self.fake.fail[("POST", f"/Plugins/{LDAP}/Configuration")] = 404
        self.assertEqual(self.run_pass(), 1)
        self.assertIn(f"POST /Plugins/{LDAP}/Configuration returned HTTP 404", self.output)

    def test_404_on_verify_fails_for_active_plugin(self):
        path = f"/Plugins/{LDAP}/Configuration"
        self.fake.mangle[LDAP] = lambda doc: self.fake.fail.update({("GET", path): 404})
        self.assertEqual(self.run_pass(), 1)
        self.assertIn(f"GET {path} returned HTTP 404", self.output)

    def test_install_that_never_appears_fails(self):
        self.fake.plugins.remove(self.plugin(FANART))
        self.fake.installs = False
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("plugin Fanart: installed 15.0.0.0, but Jellyfin does not list it", self.output)

    def test_install_that_lands_broken_fails(self):
        self.fake.plugins.remove(self.plugin(FANART))
        self.fake.install_status = "Malfunctioned"
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("plugin Fanart: Jellyfin reports status Malfunctioned", self.output)

    def test_malformed_version_only_fails_its_plugin(self):
        for bad in ("not-a-version", "999", "1.2.3.4.5", None):
            with self.subTest(version=bad):
                self.fake.calls.clear()
                self.plugin(FANART)["Version"] = bad
                self.assertEqual(self.run_pass(), 1)
                self.assertIn("plugin Fanart: installed version is not dotted numbers", self.output)
                self.assertIn("failures=1", self.output)
                self.assertEqual(self.fake.plugin_config[LDAP]["LdapServer"], "auth.internal")

    def test_malformed_version_blocks_config_post_for_that_plugin(self):
        self.plugin(LDAP)["Version"] = "999"
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("plugin LDAP Authentication: installed version is not dotted numbers", self.output)
        self.assertNotIn(f"/Plugins/{LDAP}/Configuration", self.fake.posts())
        self.assertEqual(self.fake.plugin_config[LDAP]["LdapServer"], "contoso")


class PreservationTest(Base):
    def assert_detected(self, key, mangle, message):
        self.fake.mangle[key] = mangle
        self.assertEqual(self.run_pass(), 1)
        self.assertIn(message, self.output)

    def test_stripped_ldap_users_are_detected(self):
        self.assert_detected(LDAP, lambda doc: doc.pop("LdapUsers"), "LDAP Authentication: after the write Jellyfin altered undeclared LdapUsers")

    def test_emptied_ldap_users_are_detected(self):
        self.assert_detected(LDAP, lambda doc: doc["LdapUsers"].clear(), "altered undeclared LdapUsers")

    def test_emptied_enabled_folders_are_detected(self):
        self.assert_detected(LDAP, lambda doc: doc.update(EnabledFolders=[]), "altered undeclared EnabledFolders")

    def test_dropped_home_section_is_detected(self):
        def drop(doc):
            doc["SectionSettings"] = [s for s in doc["SectionSettings"] if s["SectionId"] != "TopTen"]
        self.assert_detected(HOME, drop, "Home Screen Sections: after the write Jellyfin did not keep SectionSettings")

    def test_dropped_enhanced_data_is_detected(self):
        def drop(doc):
            doc.update(MdblistApiKey="", Shortcuts=[])
        self.assert_detected(ENHANCED, drop, "altered undeclared MdblistApiKey, Shortcuts")

    def test_declared_and_undeclared_losses_are_both_named(self):
        def drop(doc):
            doc.update(LdapServer="contoso", LdapUsers=[])
        self.assert_detected(LDAP, drop, "did not keep LdapServer and altered undeclared LdapUsers")

    def test_library_losses_are_detected(self):
        def unmanaged_type(doc):
            del doc["TypeOptions"][0]

        def nested_key(doc):
            del doc["TypeOptions"][1]["ImageOptions"]

        cases = [
            (lambda doc: doc.pop("PathInfos"), "library TV: after the write Jellyfin altered undeclared PathInfos"),
            (lambda doc: doc["PathInfos"].clear(), "altered undeclared PathInfos"),
            (unmanaged_type, "library TV: after the write Jellyfin did not keep TypeOptions"),
            (nested_key, "did not keep TypeOptions"),
        ]
        pristine = copy.deepcopy(self.fake.libraries)
        for mangle, message in cases:
            with self.subTest(message=message):
                self.fake.libraries = copy.deepcopy(pristine)
                self.assert_detected("/Library/VirtualFolders/LibraryOptions", mangle, message)

    def test_defaults_added_by_jellyfin_are_accepted(self):
        def fill(doc):
            for entry in doc["TypeOptions"]:
                entry.setdefault("ImageFetcherOrder", [])
        self.fake.mangle["/Library/VirtualFolders/LibraryOptions"] = fill
        self.spec["libraries"]["TV"]["types"]["Season"] = {"MetadataFetchers": ["TheMovieDb"]}
        self.assertEqual(self.run_pass(), 0)
        self.fake.calls.clear()
        self.assertEqual(self.run_pass(), 0)
        self.assertEqual(self.fake.posts(), [])

    def test_library_without_paths_is_never_written(self):
        pristine = copy.deepcopy(self.fake.libraries)
        for paths in ([], None, "not-a-list", [{}], [{"Path": "  "}]):
            with self.subTest(paths=paths):
                self.fake.calls.clear()
                self.fake.libraries = copy.deepcopy(pristine)
                self.fake.libraries[0]["LibraryOptions"]["PathInfos"] = paths
                self.assertEqual(self.run_pass(), 1)
                self.assertNotIn("/Library/VirtualFolders/LibraryOptions", self.fake.posts())
                self.assertIn("library TV: refusing to write, Jellyfin returned no valid PathInfos", self.output)

    def test_plugin_without_its_preserved_fields_is_never_written(self):
        del self.fake.plugin_config[LDAP]["LdapUsers"]
        self.assertEqual(self.run_pass(), 1)
        self.assertNotIn(f"/Plugins/{LDAP}/Configuration", self.fake.posts())
        self.assertIn("refusing to write, Jellyfin returned no LdapUsers", self.output)

    def test_concurrent_preserve_change_retries_with_fresh_snapshot(self):
        gets = 0
        orig = self.fake.document

        def racing(method, store, key, body):
            nonlocal gets
            if key == LDAP and method == "GET":
                gets += 1
                if gets == 2:
                    store[LDAP]["LdapUsers"].append({"LdapUid": "u2"})
            return orig(method, store, key, body)

        self.fake.document = racing
        self.assertEqual(self.run_pass(), 0)
        self.assertEqual(self.fake.plugin_config[LDAP]["LdapUsers"], [{"LdapUid": "u1"}, {"LdapUid": "u2"}])
        self.assertEqual(self.fake.plugin_config[LDAP]["LdapServer"], "auth.internal")

    def test_repeated_concurrent_preserve_change_refuses_to_write(self):
        gets = 0
        orig = self.fake.document

        def racing(method, store, key, body):
            nonlocal gets
            if key == LDAP and method == "GET":
                gets += 1
                if gets in (2, 4):
                    store[LDAP]["LdapUsers"].append({"LdapUid": f"u{gets}"})
            return orig(method, store, key, body)

        self.fake.document = racing
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("protected fields changed during write", self.output)
        self.assertNotIn(f"/Plugins/{LDAP}/Configuration", self.fake.posts())


def fan_edits():
    return {
        "collectionType": "tvshows",
        "paths": ["/data/library/custom-tv"],
        "options": {"MetadataSavers": [], "LocalMetadataReaderOrder": ["Nfo"], "SaveLocalMetadata": False},
        "types": {"Series": {"MetadataFetchers": [], "ImageFetchers": []}},
    }


class LibraryTest(Base):
    def test_missing_library_is_created_then_configured(self):
        self.spec["libraries"]["Fan Edits"] = fan_edits()
        self.assertEqual(self.run_pass(), 0)
        self.assertEqual(self.fake.created, [(
            {"name": "Fan Edits", "collectionType": "tvshows", "refreshLibrary": "false"},
            {"LibraryOptions": {"PathInfos": [{"Path": "/data/library/custom-tv"}]}},
        )])
        self.assertEqual(self.fake.libraries[1]["LibraryOptions"], {
            "PathInfos": [{"Path": "/data/library/custom-tv"}],
            "MetadataSavers": [],
            "LocalMetadataReaderOrder": ["Nfo"],
            "SaveLocalMetadata": False,
            "TypeOptions": [{"Type": "Series", "MetadataFetchers": [], "ImageFetchers": []}],
        })
        self.assertIn("library Fan Edits: created", self.output)

    def test_existing_library_is_not_created_again(self):
        self.spec["libraries"]["Fan Edits"] = fan_edits()
        self.run_pass()
        self.fake.calls.clear()
        self.assertEqual(self.run_pass(), 0)
        self.assertEqual(self.fake.posts(), [])
        self.assertEqual(len(self.fake.created), 1)
        self.assertIn("changes=0 failures=0", self.output)

    def test_creation_alone_counts_as_a_change(self):
        self.run_pass()
        self.spec["libraries"]["Bare"] = {"collectionType": "movies", "paths": ["/m"], "types": {}}
        self.assertEqual(self.run_pass(), 0)
        self.assertIn("library Bare: created", self.output)
        self.assertIn("changes=1 failures=0", self.output)

    def test_options_merge_onto_an_existing_library(self):
        self.fake.libraries[0]["LibraryOptions"].update(SaveLocalMetadata=True, EnablePhotos=True)
        self.spec["libraries"]["TV"]["options"] = {"SaveLocalMetadata": False}
        self.assertEqual(self.run_pass(), 0)
        options = self.fake.libraries[0]["LibraryOptions"]
        self.assertEqual((options["SaveLocalMetadata"], options["EnablePhotos"]), (False, True))
        self.assertEqual(options["PathInfos"], [{"Path": "/data/library/tv"}])
        self.assertEqual(self.fake.created, [])
        self.assertIn("library TV: updated SaveLocalMetadata, TypeOptions", self.output)

    def test_failed_creation_is_an_error(self):
        self.fake.fail[("POST", "/Library/VirtualFolders")] = 500
        self.spec["libraries"]["Fan Edits"] = fan_edits()
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("POST /Library/VirtualFolders returned HTTP 500", self.output)
        self.assertIn("failures=1", self.output)


class FailureTest(Base):
    def test_one_failure_does_not_stop_the_rest(self):
        self.fake.fail[("POST", "/System/Configuration/network")] = 500
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("POST /System/Configuration/network returned HTTP 500", self.output)
        self.assertTrue(self.fake.config["encoding"]["EnableSegmentDeletion"])
        self.assertEqual(self.fake.plugin_config[LDAP]["LdapServer"], "auth.internal")
        self.assertEqual(self.fake.sessions, 0)

    def test_setting_that_does_not_stick_is_an_error(self):
        self.fake.drop_keys = {"EnableSegmentDeletion"}
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("encoding: after the write Jellyfin did not keep EnableSegmentDeletion", self.output)

    def test_missing_library_is_an_error(self):
        self.fake.libraries = []
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("library TV: not found", self.output)
        self.assertEqual(self.fake.created, [])

    def test_empty_secret_is_never_written(self):
        self.write("ldap_bind_password", "\n")
        self.assertEqual(self.run_pass(), 1)
        self.assertEqual(self.fake.plugin_config[LDAP]["LdapBindPassword"], "old")

    def test_missing_seerr_settings_only_fails_its_plugin(self):
        os.unlink(self.seerr)
        self.assertEqual(self.run_pass(), 1)
        self.assertFalse(self.fake.plugin_config[HOME]["Enabled"])
        self.assertEqual(self.fake.plugin_config[ENHANCED]["SonarrApiKey"], "sonarr-secret")

    def test_wrong_password_is_tried_once(self):
        self.write("admin_password", "nope")
        self.assertEqual(self.run_pass(), 1)
        self.assertEqual(len([c for c in self.fake.calls if c[1] == "/Users/AuthenticateByName"]), 1)

    def test_logout_runs_after_an_unexpected_error(self):
        with unittest.mock.patch.object(jr, "reconcile", side_effect=RuntimeError("bug")):
            with self.assertRaises(RuntimeError):
                self.run_pass()
        self.assertEqual(self.fake.sessions, 0)

    def test_losing_jellyfin_keeps_earlier_failures(self):
        self.fake.fail[("POST", "/System/Configuration/network")] = 500
        with unittest.mock.patch.object(jr, "list_plugins", side_effect=jr.Unavailable("GET /Plugins: ConnectionRefusedError")):
            self.assertEqual(self.run_pass(), 1)
        self.assertIn("stopped early", self.output)
        self.assertIn("pass stopped changes=3 failures=1", self.output)

    def test_losing_jellyfin_without_failures_is_not_an_error(self):
        with unittest.mock.patch.object(jr, "list_plugins", side_effect=jr.Unavailable("GET /Plugins: ConnectionRefusedError")):
            self.assertEqual(self.run_pass(), 0)
        self.assertIn("failures=0", self.output)

    def test_failed_logout_is_a_failure_of_its_own(self):
        self.fake.fail[("POST", "/Sessions/Logout")] = 500
        self.fake.fail[("POST", "/System/Configuration/network")] = 500
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("POST /System/Configuration/network returned HTTP 500", self.output)
        self.assertIn("logout failed: POST /Sessions/Logout returned HTTP 500", self.output)
        self.assertIn("failures=2", self.output)

    def test_logout_http_error_after_unavailable_is_still_a_failure(self):
        self.fake.fail[("POST", "/Sessions/Logout")] = 500
        with unittest.mock.patch.object(jr, "list_plugins", side_effect=jr.Unavailable("GET /Plugins: ConnectionRefusedError")):
            self.assertEqual(self.run_pass(), 1)
        self.assertIn("logout failed: POST /Sessions/Logout returned HTTP 500", self.output)
        self.assertIn("failures=1", self.output)

    def test_redirects_are_refused(self):
        seen = []

        class Sink(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append(self.headers.get("Authorization"))
                self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()

            do_POST = do_GET

            def log_message(self, *args):
                pass

        sink = http.server.HTTPServer(("127.0.0.1", 0), Sink)
        thread = threading.Thread(target=sink.serve_forever, kwargs={"poll_interval": 0.01})
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(sink.server_close)
        self.addCleanup(sink.shutdown)
        self.fake.redirect = f"http://127.0.0.1:{sink.server_port}/"
        self.assertEqual(self.run_pass(), 1)
        self.assertIn("GET /System/Configuration returned HTTP 302", self.output)
        self.assertEqual(seen, [])

    def test_proxy_environment_is_ignored(self):
        proxies = {name: "http://127.0.0.1:1" for name in ("http_proxy", "HTTP_PROXY", "all_proxy")}
        with unittest.mock.patch.dict(os.environ, {**proxies, "no_proxy": ""}):
            self.assertEqual(self.run_pass(), 0)
        self.assertIn("failures=0", self.output)

    def test_unfinished_wizard_is_skipped(self):
        self.fake.wizard = False
        self.assertEqual(self.run_pass(), 0)
        self.assertIn("skipped, Jellyfin not ready", self.output)
        self.assertEqual(len(self.fake.calls), 1)

    def test_stopped_jellyfin_is_skipped(self):
        self.url = "http://127.0.0.1:1"
        self.assertEqual(self.run_pass(), 0)
        self.assertIn("skipped, Jellyfin not ready", self.output)

    def test_wait_ready_polls_until_up(self):
        class Api:
            replies = [jr.Unavailable("down"), jr.HttpStatus("GET", "/", 503), {"startupWizardCompleted": False}, {"StartupWizardCompleted": True}]

            def get(self, path):
                reply = self.replies.pop(0)
                if isinstance(reply, Exception):
                    raise reply
                return reply

        naps = []
        self.assertTrue(jr.wait_ready(Api(), 60, sleep=naps.append, clock=lambda: len(naps) * 5))
        self.assertEqual(naps, [5, 5, 5])


class InstancesTest(unittest.TestCase):
    ENTRY = {"Name": "Sonarr", "Url": "https://arr/sonarr", "ApiKey": "k"}

    def test_equal_content_keeps_the_stored_string(self):
        raw = json.dumps([self.ENTRY], indent=2)
        self.assertIs(jr.merge_instances(raw, [self.ENTRY]), raw)

    def test_corrupt_or_missing_value_is_rebuilt(self):
        for raw in (None, "", "[]junk", "{}", "[null]"):
            self.assertEqual(json.loads(jr.merge_instances(raw, [self.ENTRY])), [self.ENTRY])

    def test_name_matches_when_the_url_moved(self):
        raw = json.dumps([{"Name": "Sonarr", "Url": "https://old", "PathMappings": "p"}])
        self.assertEqual(json.loads(jr.merge_instances(raw, [self.ENTRY])), [{**self.ENTRY, "PathMappings": "p"}])


class NetworkXmlTest(unittest.TestCase):
    DECLARED = {"AutoDiscovery": False, "InternalHttpPort": 8096, "LocalNetworkAddresses": ["127.0.0.1"], "LocalNetworkSubnets": ["a", "b"]}
    LIVE = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<NetworkConfiguration xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">'
        "<BaseUrl />"
        "<InternalHttpPort>8096</InternalHttpPort><AutoDiscovery>true</AutoDiscovery>"
        "<LocalNetworkSubnets><string>a</string><string>b</string></LocalNetworkSubnets>"
        "<LocalNetworkAddresses /><KnownProxies><string>127.0.0.1</string></KnownProxies>"
        "</NetworkConfiguration>"
    )

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name
        self.path = os.path.join(tmp.name, "network.xml")

    def apply(self):
        with contextlib.redirect_stdout(io.StringIO()):
            return nx.write_network_xml(self.path, self.DECLARED)

    def read(self):
        return {e.tag: [c.text for c in e] or e.text for e in ET.parse(self.path).getroot()}

    def test_live_file_gets_the_loopback_bind_and_keeps_the_rest(self):
        with open(self.path, "w", encoding="utf-8-sig") as fh:
            fh.write(self.LIVE)
        self.assertTrue(self.apply())
        self.assertEqual(self.read(), {
            "BaseUrl": None, "InternalHttpPort": "8096", "AutoDiscovery": "false",
            "LocalNetworkSubnets": ["a", "b"], "LocalNetworkAddresses": ["127.0.0.1"], "KnownProxies": ["127.0.0.1"]})
        inode = os.stat(self.path).st_ino
        self.assertFalse(self.apply())
        self.assertEqual(os.stat(self.path).st_ino, inode)
        self.assertEqual(os.listdir(self.dir), ["network.xml"])

    def test_missing_file_is_created(self):
        self.assertTrue(self.apply())
        self.assertEqual(self.read()["LocalNetworkAddresses"], ["127.0.0.1"])

    def put(self, text):
        with open(self.path, "w", encoding="utf-8") as fh:
            fh.write(text)

    def backups(self):
        return sorted(f for f in os.listdir(self.dir) if f.startswith("network.xml.corrupt."))

    def test_each_corrupt_file_gets_its_own_backup(self):
        broken = ["<NetworkConfiguration>", "junk", ""]
        for text in broken:
            self.put(text)
            self.assertTrue(self.apply())
            self.assertEqual(self.read()["AutoDiscovery"], "false")
        contents = []
        for name in self.backups():
            with open(os.path.join(self.dir, name), encoding="utf-8") as fh:
                contents.append(fh.read())
        self.assertEqual(contents, broken)

    def test_wrong_root_or_namespace_is_set_aside(self):
        for text in ("<EncodingOptions><AutoDiscovery>false</AutoDiscovery></EncodingOptions>", self.LIVE.replace("xmlns:xsi", "xmlns")):
            with self.subTest(text=text):
                before = len(self.backups())
                self.put(text)
                self.assertTrue(self.apply())
                self.assertEqual(ET.parse(self.path).getroot().tag, "NetworkConfiguration")
                self.assertEqual(self.read()["LocalNetworkAddresses"], ["127.0.0.1"])
                self.assertEqual(len(self.backups()), before + 1)

    def test_list_children_must_be_string_elements(self):
        self.apply()
        with open(self.path, encoding="utf-8") as fh:
            good = fh.read()
        for bad in (
            good.replace("<string>127.0.0.1</string>", "<bogus>127.0.0.1</bogus>"),
            good.replace("<string>127.0.0.1</string>", "<string>127.0.0.1<x/></string>"),
            good.replace("<string>127.0.0.1</string>", '<string a="1">127.0.0.1</string>'),
            good.replace("<LocalNetworkAddresses><string>127.0.0.1</string></LocalNetworkAddresses>", "<LocalNetworkAddresses>junk<string>127.0.0.1</string></LocalNetworkAddresses>"),
        ):
            with self.subTest(bad=bad):
                self.put(bad)
                self.assertTrue(self.apply())
                elem = ET.parse(self.path).getroot().find("LocalNetworkAddresses")
                self.assertEqual([(c.tag, len(c), c.attrib, c.text) for c in elem], [("string", 0, {}, "127.0.0.1")])

    def test_write_json_file_atomic_idempotent_and_safe(self):
        src = os.path.join(self.dir, "src.json")
        dst = os.path.join(self.dir, "logging.json")
        with open(src, "w", encoding="utf-8") as fh:
            fh.write('{"Serilog":{}}\n')
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertTrue(nx.write_json_file(src, dst))
            self.assertEqual(os.stat(dst).st_mode & 0o777, 0o600)
            inode = os.stat(dst).st_ino
            self.assertFalse(nx.write_json_file(src, dst))
            self.assertEqual(os.stat(dst).st_ino, inode)
            os.chmod(dst, 0o644)
            self.assertTrue(nx.write_json_file(src, dst))
            self.assertEqual(os.stat(dst).st_mode & 0o777, 0o600)
        os.unlink(dst)
        target = os.path.join(self.dir, "victim.json")
        with open(target, "w", encoding="utf-8") as fh:
            fh.write("keep")
        os.symlink(target, dst)
        with self.assertRaises(nx.UnsafeFile):
            nx.write_json_file(src, dst)
        os.unlink(dst)
        os.mkfifo(dst)
        with self.assertRaises(nx.UnsafeFile):
            nx.write_json_file(src, dst)
        with open(target, encoding="utf-8") as fh:
            self.assertEqual(fh.read(), "keep")

    def test_symlink_and_special_files_are_refused(self):
        target = os.path.join(self.dir, "target.xml")

        def link():
            with open(target, "w", encoding="utf-8") as fh:
                fh.write(self.LIVE)
            os.symlink(target, self.path)

        for make in (link, lambda: os.symlink("missing", self.path), lambda: os.mkfifo(self.path)):
            make()
            with self.assertRaises(nx.UnsafeFile):
                self.apply()
            os.unlink(self.path)
        with open(target, encoding="utf-8") as fh:
            self.assertEqual(fh.read(), self.LIVE)
        self.assertEqual(os.listdir(self.dir), ["target.xml"])

    def test_failed_write_leaves_the_old_file(self):
        with open(self.path, "w", encoding="utf-8") as fh:
            fh.write(self.LIVE)
        replace = nx.os.replace
        self.addCleanup(setattr, nx.os, "replace", replace)

        def broken(*args):
            raise OSError("disk full")

        nx.os.replace = broken
        with self.assertRaises(OSError):
            self.apply()
        with open(self.path, encoding="utf-8") as fh:
            self.assertEqual(fh.read(), self.LIVE)
        self.assertEqual(os.listdir(self.dir), ["network.xml"])


class MergeTest(unittest.TestCase):
    def test_inputs_are_not_mutated(self):
        current = {"SectionSettings": [{"SectionId": "a", "Enabled": True}]}
        before = copy.deepcopy(current)
        jr.merge_plugin(current, {"name": "p", "sections": [{"SectionId": "a", "Enabled": False}]}, None)
        self.assertEqual(current, before)


if __name__ == "__main__":
    unittest.main()
