# `nix/` — Nix flake outputs

The Nix packaging for greywall lives here. The repo's `flake.nix` at the root is intentionally thin — it just declares inputs and delegates per-system outputs to `nix/default.nix`. The overlay stays in the root flake because its shape (a function over `final, prev`) is system-agnostic.

If you're a user who just wants to build/run greywall, you don't need to read this. The README at the repo root has the install commands. This file is for people changing the Nix packaging.

## Layout

```
flake.nix            # thin: inputs + overlay; imports ./nix
nix/
  default.nix        # per-system outputs (devShell, packages, apps)
  README.md          # this file
```

Add new files (`nix/greywall.nix`, `nix/devshell.nix`, etc.) and import them from `default.nix` if/when the file gets long enough to warrant it.

## What `nix/default.nix` produces

Per-system attrs (consumed by `flake-utils.lib.eachDefaultSystem`):

| Attr | What it is |
| --- | --- |
| `devShells.default` | Dev shell with Go 1.25, gofumpt, golangci-lint, gopls, plus runtime deps. Also exposes `greywall` and `greyproxy` on `PATH`. |
| `packages.greywall` | Wrapped greywall binary. `buildGoModule` + a small bash wrapper (see "Wrapper" below). |
| `packages.greyproxy` | greyproxy v0.4.3 from upstream tag, vendor hash pinned. |
| `packages.default` | Alias for `packages.greywall`. |
| `apps.greyproxy` | `nix run .#greyproxy -- <subcommand>`. Direct binary passthrough. |
| `apps.greyproxy-serve` | `nix run .#greyproxy-serve`. One-shot foreground serve, equivalent to `greyproxy serve`. |

The root `flake.nix` adds `overlays.default` which re-exports both packages so downstream flakes can pull them in via `pkgs.greywall` and `pkgs.greyproxy`.

## Wrapper — what it does and why

`packages.greywall` produces a small bash wrapper around the Go binary (the "real" binary is moved to `bin/.greywall-unwrapped`; the wrapper sits at `bin/greywall`). Three reasons it exists:

1. **`exec.LookPath("bash")` resolution** (`internal/sandbox/linux.go:1037-1038`). Greywall passes the resolved bash path to bwrap. On NixOS, your `$PATH` typically leads with `/run/current-system/sw/bin`, which is a symlink chain into `/nix/store`. bwrap canonicalizes the symlink target, so the symbolic path `/run/current-system/sw/bin/bash` doesn't exist inside the sandbox. The wrapper prepends `${pkgs.bash}/bin` to `PATH` so `LookPath` returns a `/nix/store/...` path that's bound read-only inside the sandbox.

2. **`/nix` is excluded from default-readable paths** (`internal/sandbox/linux.go:870`). `defaultDenyRead` mode skips `/nix` (along with `/snap`, `/opt/homebrew`, etc.) when computing user-tooling paths. Reasonable for FHS distros, broken on NixOS where every binary lives in `/nix/store`. The wrapper ships `share/greywall/nixos-defaults.json` with `allowRead` for `/nix/store`, `/run/current-system`, `/run/wrappers`, `/etc/static` and auto-injects `--settings` pointing at it — *only* when the user hasn't supplied their own `--settings`/`-s` and doesn't have `~/.config/greywall/greywall.json`.

3. **Sandbox-interior PATH** for tools the sandboxed command uses (`ls`, `sleep`, `grep`, etc.). Same canonicalization issue: those binaries live in `/nix/store` but the symbolic paths users have on `$PATH` aren't reachable inside the sandbox. The wrapper bakes `coreutils`, `findutils`, `gnugrep`, `gnused`, `gawk`, `gnutar`, `gzip`, `which`, `procps` into `PATH`.

The wrapper preserves all original CLI semantics — flags, settings files, profiles, learning mode all pass through to the real binary.

## tun2socks staging

Greywall embeds prebuilt `tun2socks-linux-{amd64,arm64}` binaries via `//go:embed bin/tun2socks-linux-*` (`internal/sandbox/tun2socks_embed.go`). The Makefile downloads them from upstream releases — those binaries reference `/lib64/ld-linux-x86-64.so.2` which doesn't exist on NixOS.

`nix/default.nix` instead uses `pkgs.tun2socks` (built from the same upstream source by nixpkgs, currently v2.6.0; project pin is v2.5.2 — same upstream, compatible CLI). The `stageTun2socks` snippet copies it into `internal/sandbox/bin/tun2socks-linux-${arch}` before `go build` runs, both inside the package's `preBuild` and inside the dev shell's `shellHook`.

**Tradeoff**: `nix build .#greywall` produces a binary with a Nix-store-linked tun2socks embedded, so it's not portable to non-NixOS hosts. That's fine for local-dev use. Release artifacts continue to come from the upstream Makefile path with the static prebuilts.

## Pinned hashes

When updating versions, expect to re-derive these (set to `lib.fakeHash` and rebuild — Nix prints the real hash on first failure):

| Where | What | Value when last set |
| --- | --- | --- |
| `greyproxySrc.hash` | greyproxy source tarball | `sha256-KL3Ck...` (v0.4.3) |
| `greyproxy.vendorHash` | greyproxy go modules | `sha256-R6E5T...` (v0.4.3) |
| `greywall.vendorHash` | greywall go modules | `sha256-HT5Dl...` (current `go.sum`) |

If `go.mod` or `go.sum` change in greywall, re-derive `greywall.vendorHash`. If we bump `greyproxyVersion`, re-derive both greyproxy hashes.

## Source path quirk

`packages.greywall.src` uses `lib.cleanSource (self.outPath or self)` rather than `./..`. `self` is the flake source (resolved by Nix tooling) and works whether the flake is fetched via a github URL or a local clone. `./..` would also work but couples this file to its position in the tree.

`self.outPath or self` handles both cases: in some flake-evaluation contexts `self` is already a path; in others it's an attrset with `.outPath`. The fallback makes both work.

## Testing changes

```bash
# Quick: just evaluate
nix flake check --no-build

# Full: build everything
nix build .#greywall .#greyproxy

# Functional sandbox test
./result/bin/greywall -c "echo ok && uname -s"

# Dev shell sanity
nix develop --command bash -c 'which greywall greyproxy && go version'
```

If you change wrapper logic, `cat ./result/bin/greywall` to inspect the generated bash. The wrapper is small enough to read in one go.

## Known upstream issues that affect Nix users

These aren't fixable in the flake — see the project's issue tracker and `~/.claude/plans/greywall-nixos-flake.md` (if present) for details:

- **DNS bridge is asymmetric in no-netns fallback mode** — when bwrap can't `--unshare-net` (some kernels / NixOS configs), greywall sets up a host-side DNS bridge but no in-sandbox UDP listener. DNS hangs silently. Forces users to either configure greyproxy fully or run greywall in fallback-mode-without-DNS.
- **Greyproxy private CA key is bind-mounted into the sandbox** — `--ro-bind .../greyproxy/ca-key.pem` exposes the MITM CA's private key to sandboxed processes. Should be `ca-cert.pem` only.
- **No way to disable greywall's proxy/DNS bridging entirely** — empty `proxyUrl`/`dnsAddr` get re-defaulted. You can override `dnsAddr` to a real upstream (e.g. `1.1.1.1:53`) to bypass greyproxy for DNS, but the bridge always exists.

## Decisions log

- **Refactored into `nix/`**: flake outgrew a single file. `flake.nix` at root stays minimal so `nix build .` and `nix run github:GreyhavenHQ/greywall` continue to work without `?dir=` quirks.
- **Single `nix/default.nix` rather than further splits**: at ~250 lines including comments, splitting into `nix/greywall.nix`, `nix/greyproxy.nix`, `nix/devshell.nix` is overkill. Split when one of those grows independently meaningful.
- **`pkgs.tun2socks` over patchelfed prebuilts**: hash-free, same upstream source. If reproducibility-with-upstream-release-bytes matters, switch to `fetchurl` + `autoPatchelfHook` — it's a one-derivation change.
- **Wrapper auto-injects `--settings`**: opinionated convenience for first-run UX. Maintainers can gate this behind a build-arg if it's controversial — the file `share/greywall/nixos-defaults.json` is shipped regardless, so users can always reference it manually.
