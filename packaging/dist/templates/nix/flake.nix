{
  description = "Agent Garrett desktop for Linux";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/1a679097240bd2402722c2ee3340320ee9b770c5";

  outputs = { nixpkgs, ... }:
    let
      platforms = {
        x86_64-linux = {
          cpu = "x86_64";
          sha256 = "3a60c682739748c25435e7e97cf02319b9845e79647b2a740cfe5c416b213e4a";
        };
        aarch64-linux = {
          cpu = "arm64";
          sha256 = "f63516dd726b9862d1991cb4a78686c289718a3834e801eeb026bb72bf63cf55";
        };
      };
    in {
      packages = builtins.mapAttrs (system: source:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          payload = pkgs.stdenvNoCC.mkDerivation rec {
            pname = "agent-garrett";
            version = "1.1.51";
            src = pkgs.fetchurl {
              url = "https://github.com/gary23w/agent-garrett/releases/download/v${version}/agent-garrett-${version}-linux-${source.cpu}.tar.gz";
              inherit (source) sha256;
            };
            # Keep the Zig executable byte-for-byte intact. Rewriting its dynamic
            # interpreter with patchelf breaks startup on both architectures.
            dontFixup = true;
            installPhase = ''
              mkdir -p $out
              cp -r bin lib share $out/
            '';
          };
          package = pkgs.buildFHSEnv {
            pname = "agent-garrett";
            version = payload.version;
            runScript = "${payload}/bin/agent-garrett";
            targetPkgs = p: with p; [
              coreutils xdg-utils stdenv.cc.cc.lib libGL libx11 libxcursor libxrandr
              libxi libxinerama libxext libxfixes libxrender libxkbcommon libxxf86vm
            ];
            extraInstallCommands = ''
              ln -s ${payload}/share "$out/share"
            '';
            meta = {
              description = "Desktop AI assistant for local tasks and hosted chat";
              homepage = "https://agent.garrettstimpson.ca/";
              license = pkgs.lib.licenses.mit;
              mainProgram = "agent-garrett";
              platforms = builtins.attrNames platforms;
            };
          };
        in {
          default = package;
          agent-garrett = package;
        }
      ) platforms;
    };
}
