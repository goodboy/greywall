{
  description = "greywall — deny-by-default command sandbox";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils, ... }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
        lib = pkgs.lib;

        # greyproxy: external SOCKS5/HTTP proxy that greywall delegates network
        # filtering to. greywall auto-starts it via `greyproxy service start`
        # (internal/proxy/start.go:22) when found on PATH.
        greyproxyVersion = "0.4.3";
        greyproxySrc = pkgs.fetchFromGitHub {
          owner = "GreyhavenHQ";
          repo = "greyproxy";
          rev = "v${greyproxyVersion}";
          hash = "sha256-KL3CkYdmGSrHOva6cJUw0fvPdBmMyM/RPFh1fQHBdJY=";
        };

        greyproxy = pkgs.buildGoModule {
          pname = "greyproxy";
          version = greyproxyVersion;
          src = greyproxySrc;

          vendorHash = "sha256-R6E5T8gYIFd87PgdKDFoE1w/Dhmb6or/mMH0Y48XoLA=";

          subPackages = [ "cmd/greyproxy" ];

          ldflags = [
            "-s"
            "-w"
            "-X main.version=${greyproxyVersion}"
          ];

          meta = with lib; {
            description = "SOCKS5/HTTP proxy with domain filtering and credential substitution, paired with greywall";
            homepage = "https://github.com/GreyhavenHQ/greyproxy";
            license = licenses.asl20;
            mainProgram = "greyproxy";
            platforms = platforms.linux ++ platforms.darwin;
          };
        };

        goArch =
          if pkgs.stdenv.hostPlatform.isAarch64 then "arm64"
          else if pkgs.stdenv.hostPlatform.isx86_64 then "amd64"
          else throw "greywall: unsupported architecture ${pkgs.stdenv.hostPlatform.system}";

        # Stage the Nix-built tun2socks under the filename greywall's
        # //go:embed bin/tun2socks-linux-* directive expects.
        # Using pkgs.tun2socks (built from source) sidesteps the prebuilt-binary
        # dynamic-linker problem on NixOS. Upstream pin is v2.5.2; nixpkgs is
        # currently at v2.6.0 — same upstream, compatible CLI.
        stageTun2socks = ''
          mkdir -p internal/sandbox/bin
          dst=internal/sandbox/bin/tun2socks-linux-${goArch}
          install -m 0755 ${pkgs.tun2socks}/bin/tun2socks "$dst"
        '';

        # bash MUST come first: greywall does exec.LookPath("bash") to find the
        # shell it tells bwrap to exec inside the sandbox. If $PATH leads with
        # /run/current-system/sw/bin (NixOS default), greywall canonicalizes
        # the symlink and bwrap can't reach the path inside the sandbox. With
        # ${pkgs.bash}/bin first, LookPath returns a /nix/store path that we
        # already bind read-only.
        #
        # Standard utilities are also baked in so commands inside the sandbox
        # (ls, sleep, grep, etc.) resolve to /nix/store paths directly rather
        # than via /run/current-system/sw/bin symlinks that don't exist inside.
        runtimeBins = lib.makeBinPath ([
          greyproxy
        ] ++ (with pkgs; [
          bash
          bubblewrap
          socat
          coreutils
          findutils
          gnugrep
          gnused
          gawk
          gnutar
          gzip
          which
          procps
        ]));

        # greywall's defaultDenyRead mode explicitly skips /nix (linux.go:870),
        # but on NixOS every binary — including the bash that bwrap exec's to
        # run -c — lives under /nix/store. These read-only binds are the bare
        # minimum to make the sandbox usable on NixOS hosts.
        nixosDefaults = pkgs.writeText "greywall-nixos-defaults.json" (builtins.toJSON {
          filesystem = {
            allowRead = [
              "/nix/store"
              "/run/current-system"
              "/run/wrappers"
              "/etc/static"
            ];
          };
        });
      in
      {
        devShells.default = pkgs.mkShell {
          name = "greywall";

          # The packaged greywall (with NixOS wrapper) is included so `greywall`
          # resolves on PATH inside the shell. Note: it's built from the source
          # at evaluation time and is NOT re-built when you change source files.
          # For iterating on source, use `go build ./cmd/greywall` and run the
          # resulting `./greywall` directly.
          packages = (with pkgs; [
            go_1_25
            gopls
            gofumpt
            golangci-lint
            gnumake
            git
            curl
            unzip
          ]) ++ lib.optionals pkgs.stdenv.isLinux [
            pkgs.bubblewrap
            pkgs.socat
            pkgs.tun2socks
            greyproxy
            self.packages.${system}.greywall
          ];

          shellHook = lib.optionalString pkgs.stdenv.isLinux ''
            ${stageTun2socks}
            echo "greywall dev shell ready (tun2socks staged for linux-${goArch})."
            echo "  build:  go build ./cmd/greywall"
            echo "  test:   make test"
            echo
            echo "Note: 'make build' will try to curl prebuilt tun2socks tarballs;"
            echo "      the Nix-staged binary is already in place, so plain"
            echo "      'go build ./cmd/greywall' is the smoother path."
          '' + lib.optionalString pkgs.stdenv.isDarwin ''
            echo "greywall dev shell ready (darwin — tun2socks not needed)."
            echo "  build:  go build ./cmd/greywall"
          '';
        };

        packages.default = self.packages.${system}.greywall;
        packages.greyproxy = greyproxy;

        apps.greyproxy = {
          type = "app";
          program = "${greyproxy}/bin/greyproxy";
        };

        apps.greyproxy-serve = {
          type = "app";
          program = "${pkgs.writeShellScript "greyproxy-serve" ''
            exec ${greyproxy}/bin/greyproxy serve "$@"
          ''}";
        };

        packages.greywall = pkgs.buildGoModule {
          pname = "greywall";
          version = "0.0.0-dev";

          src = lib.cleanSource ./.;

          vendorHash = "sha256-HT5Dl79B0XoVLEbTIRsnQHYQxKlIXgxy0C78WD5a/V0=";

          subPackages = [ "cmd/greywall" ];

          nativeBuildInputs = [ pkgs.makeWrapper ];

          preBuild = lib.optionalString pkgs.stdenv.isLinux stageTun2socks;

          ldflags = [ "-s" "-w" ];

          postInstall = lib.optionalString pkgs.stdenv.isLinux ''
            install -Dm 0644 ${nixosDefaults} $out/share/greywall/nixos-defaults.json

            mv $out/bin/greywall $out/bin/.greywall-unwrapped
            cat > $out/bin/greywall <<WRAPPER
            #!${pkgs.bash}/bin/bash
            # NixOS wrapper: auto-injects --settings pointing at a config that
            # makes /nix/store and friends readable inside the sandbox, unless
            # the user has already supplied --settings or has a config file at
            # \$XDG_CONFIG_HOME/greywall/greywall.json.
            set -eu
            export PATH="${runtimeBins}\''${PATH:+:\$PATH}"

            need_defaults=1
            config_dir="\''${XDG_CONFIG_HOME:-\$HOME/.config}"
            if [ -e "\$config_dir/greywall/greywall.json" ]; then
              need_defaults=0
            else
              for arg in "\$@"; do
                case "\$arg" in
                  --settings|--settings=*|-s|-s=*) need_defaults=0; break ;;
                esac
              done
            fi

            if [ "\$need_defaults" = 1 ]; then
              exec "$out/bin/.greywall-unwrapped" --settings "$out/share/greywall/nixos-defaults.json" "\$@"
            else
              exec "$out/bin/.greywall-unwrapped" "\$@"
            fi
            WRAPPER
            chmod +x $out/bin/greywall
          '';

          meta = with lib; {
            description = "Deny-by-default command sandbox with transparent network proxying via greyproxy";
            homepage = "https://github.com/GreyhavenHQ/greywall";
            license = licenses.asl20;
            mainProgram = "greywall";
            platforms = platforms.linux ++ platforms.darwin;
          };
        };
      })
    // {
      overlays.default = final: prev: {
        greywall = self.packages.${prev.stdenv.hostPlatform.system}.greywall;
        greyproxy = self.packages.${prev.stdenv.hostPlatform.system}.greyproxy;
      };
    };
}
