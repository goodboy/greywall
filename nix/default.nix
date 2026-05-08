# Per-system flake outputs for greywall.
#
# Called from the root flake.nix once per system via flake-utils. Returns the
# per-system attrset (devShells, packages, apps). The overlay lives in the root
# flake.nix because it's system-agnostic in shape.
#
# See nix/README.md for layout, design choices, and the NixOS-specific quirks
# the wrapper papers over.

{ self, nixpkgs, system }:

let
  pkgs = import nixpkgs { inherit system; };
  lib = pkgs.lib;

  # ---------------------------------------------------------------------------
  # greyproxy: external SOCKS5/HTTP proxy that greywall delegates network
  # filtering to. greywall auto-starts it via `greyproxy service start`
  # (internal/proxy/start.go:22) when found on PATH.
  # ---------------------------------------------------------------------------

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

  # ---------------------------------------------------------------------------
  # tun2socks staging: greywall embeds prebuilt tun2socks binaries via
  # //go:embed bin/tun2socks-linux-*. Stage pkgs.tun2socks under the expected
  # filename so `go build` resolves the embed and produces a binary that runs
  # on NixOS without prebuilt-binary dynamic-linker issues.
  # ---------------------------------------------------------------------------

  goArch =
    if pkgs.stdenv.hostPlatform.isAarch64 then "arm64"
    else if pkgs.stdenv.hostPlatform.isx86_64 then "amd64"
    else throw "greywall: unsupported architecture ${pkgs.stdenv.hostPlatform.system}";

  stageTun2socks = ''
    mkdir -p internal/sandbox/bin
    dst=internal/sandbox/bin/tun2socks-linux-${goArch}
    install -m 0755 ${pkgs.tun2socks}/bin/tun2socks "$dst"
  '';

  # ---------------------------------------------------------------------------
  # NixOS wrapper PATH: bash MUST come first because greywall does
  # exec.LookPath("bash") (internal/sandbox/linux.go:1037-1038) to find the
  # shell to hand to bwrap. With ${pkgs.bash}/bin first, LookPath returns a
  # /nix/store path that we already bind read-only.
  #
  # Standard utilities are also baked in so commands inside the sandbox
  # (ls, sleep, grep, etc.) resolve to /nix/store paths directly rather
  # than via /run/current-system/sw/bin symlinks that don't exist inside.
  # ---------------------------------------------------------------------------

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

  # ---------------------------------------------------------------------------
  # NixOS-default settings: greywall's defaultDenyRead mode explicitly skips
  # /nix when computing readable paths (internal/sandbox/linux.go:870), but on
  # NixOS every binary lives under /nix/store. These read-only binds are the
  # bare minimum to make the sandbox usable on a NixOS host. Auto-injected by
  # the wrapper unless the user has their own settings.
  # ---------------------------------------------------------------------------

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

  # ---------------------------------------------------------------------------
  # The greywall package — buildGoModule + a thin bash wrapper.
  # ---------------------------------------------------------------------------

  greywall = pkgs.buildGoModule {
    pname = "greywall";
    version = "0.0.0-dev";

    src = lib.cleanSource (self.outPath or self);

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
      greywall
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

  packages = {
    default = greywall;
    inherit greywall greyproxy;
  };

  apps = {
    greyproxy = {
      type = "app";
      program = "${greyproxy}/bin/greyproxy";
    };

    greyproxy-serve = {
      type = "app";
      program = "${pkgs.writeShellScript "greyproxy-serve" ''
        exec ${greyproxy}/bin/greyproxy serve "$@"
      ''}";
    };
  };
}
