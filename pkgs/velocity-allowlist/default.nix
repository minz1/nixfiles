{
  lib,
  stdenvNoCC,
  velocity,
  jdk25_headless,
}:

stdenvNoCC.mkDerivation {
  pname = "velocity-allowlist";
  version = "1.0.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./src
      ./test
    ];
  };

  nativeBuildInputs = [ jdk25_headless ];

  classpath = "${velocity}/share/velocity/velocity.jar";

  buildPhase = ''
    runHook preBuild

    mkdir classes test-classes
    javac -encoding UTF-8 -Xlint:all,-processing,-path,-classfile -Werror \
      -cp "$classpath" \
      -processor com.velocitypowered.api.plugin.ap.PluginAnnotationProcessor \
      -d classes $(find src -name '*.java')
    test -f classes/velocity-plugin.json
    jar --create --date=1980-01-01T00:00:02Z --file velocity-allowlist.jar -C classes .

    runHook postBuild
  '';

  doCheck = true;

  checkPhase = ''
    runHook preCheck

    javac -encoding UTF-8 -proc:none -cp "velocity-allowlist.jar:$classpath" \
      -d test-classes $(find test -name '*.java')
    java -cp "test-classes:velocity-allowlist.jar:$classpath" com.minz1.velocityallowlist.AllowlistTest

    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall

    install -Dm444 velocity-allowlist.jar $out/share/velocity-allowlist/velocity-allowlist.jar

    runHook postInstall
  '';
}
