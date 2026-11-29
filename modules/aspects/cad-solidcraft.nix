# deniac.cad.solidcraft — SolidCraft, the pure-Rust parametric 3D CAD app,
# installed from its own pinned upstream flake.
#
# SolidCraft (github.com/tangency-labs/solidcraft) is a clean-room Rust
# parametric CAD: sketch + constraint solver, feature timeline, a B-rep
# kernel built on truck, and four front-ends over one engine — desktop,
# browser (wasm), headless CLI, and an MCP server for agents.
#
# Why this aspect exists: upstream ships a good flake of its own
# (`flake.nix`: `rustPlatform.buildRustPackage` + a `wrapProgram` that
# supplies the dlopen'd Wayland/EGL/dbus libraries). This aspect pins that
# flake, installs the result, and — the part that matters on a managed
# system — sets the environment that makes a Nix install behave like one:
#
#   SOLIDCRAFT_MANAGED_BY=nix   the app stops offering to replace its own
#                               files and points at the package manager
#                               instead (update.rs:286-299).
#   SOLIDCRAFT_UPDATE_CHECK=0   no update GETs at all (update.rs:656,710).
#                               Nix owns updates; the in-app updater is
#                               unsigned today anyway (PUBLIC_KEY = None).
#
# Both default ON for a Nix install, which is the safe direction: a
# package manager that does not own its own updates is not a package
# manager. Flip `checkForUpdates = true` only if you want the nag back.
#
# What this aspect CANNOT do (verified 2026-10-31 against upstream 0.28.0):
#
#   SUPERSEDED at v0.44.0 — read this whole block, then the `policy`
#   option. Upstream added an administrator policy layer
#   (`crates/ui-egui/src/policy.rs`) whose `LOCKS` table can mandatorily
#   set AgentControl, ConnectAiApps, AiFeatures and AiPermissions from
#   `/etc/solidcraft/policy.json`. A policy value beats the saved
#   preference AND the safe-mode default, so it also closes upstream
#   issue #10217 described below. The text below is kept because it is
#   accurate for the version it was written against, and because the
#   delta is the useful part.
#
#   * Force the MCP control channel off. `agent_control` defaults to true,
#     so a stock install listens on 127.0.0.1:27878 at start-up. It is
#     loopback-only, per-launch-token-authenticated (0600 file in a 0700
#     dir) and file-access-scoped, but there is NO environment override —
#     only Preferences > AI. `controlPort` here only relocates it.
#   * Stop `connect_ai_apps` (default true) from adding a `solidcraft` MCP
#     entry to other installed AI clients' config files. Same story: a
#     per-user preference with no environment override.
#   * Suppress either of them in safe mode. Safe mode skips preference loading
#     entirely, so both fall back to their `true` defaults — a user who
#     turned them off gets them back on a `--safe-mode` run. Reported
#     upstream as https://github.com/tangency-labs/solidcraft/issues/10217.
#
# Both are per-user preferences in `app.ron`, which stays user-owned: a
# declarative read-only settings file would break the app's ability to save
# its own preferences. Turn them off in the app, or wait on the upstream
# issue above — if a `SOLIDCRAFT_AGENT_CONTROL` env override lands there,
# it drops straight into `extraWrapperEnv` below with no code change.
#
# NOTE on the env-override hope above: it did NOT land as an env var. What
# landed instead is the policy file, which is stronger — mandatory, system-
# wide, and it survives safe mode. Use `policy`, not `extraWrapperEnv`.
#
# Usage (a desktop host that gets SolidCraft):
#
#   den.aspects.desktop.includes = [ deniac.cad.solidcraft ];
#   den.aspects.desktop.nixos.deniac.cad.solidcraft.enable = true;
#
# That is the whole thing — the upstream package already carries the
# .desktop entry, the MIME types and the hicolor icons, so installing it
# into `environment.systemPackages` gives full desktop integration.

{ inputs, lib, ... }:
let
  # Capture the upstream flake now: the `nixos` content below is evaluated
  # later inside the host's nixosSystem eval, where `inputs` is not a
  # module argument.
  solidcraftFlake = inputs.solidcraft;
in
{
  deniac.cad.solidcraft = {
    description = ''
      SolidCraft — the pure-Rust parametric 3D CAD application
      (github.com/tangency-labs/solidcraft) — installed from its own
      pinned upstream flake, with the environment that makes a Nix-managed
      copy behave like one.

      `managedBy` (default "nix") and `checkForUpdates` (default false)
      keep the app from self-updating; `windowSystem` pins Wayland vs
      X11/XWayland; `controlPort` relocates the agent control channel.

      `policy` (empty by default) writes `/etc/solidcraft/policy.json`,
      upstream's mandatory administrator policy — the only way to actually
      CLOSE the agent control channel, stop the app editing without
      asking, or stop it writing into other AI clients' configs. Unlike a
      user preference it survives `--safe-mode`.
    '';

    nixos =
    { config, lib, pkgs, ... }:
    let
      cfg = config.deniac.cad.solidcraft;

      # The upstream package for this host's system. SolidCraft's flake
      # builds x86_64-linux, aarch64-linux and aarch64-darwin; anything
      # else gets a message that says so instead of "attribute missing".
      #
      # The trailing `.solidcraft` is load-bearing: `packages.<system>` is
      # the whole per-system SET ({ default, solidcraft }), not a package,
      # so selecting only the system hands the `package`-typed option an
      # attrset and the module system rejects it at activation time.
      # `pkgs.system` is deprecated on nixpkgs 27.05pre: every evaluation
      # of this aspect emitted "'system' has been renamed to/replaced by
      # 'stdenv.hostPlatform.system'". Same value, non-deprecated accessor.
      upstreamPackage = solidcraftFlake.packages.${pkgs.stdenv.hostPlatform.system}.solidcraft
        or (builtins.throw ''
          deniac.cad.solidcraft: upstream solidcraft has no package for system
          "${pkgs.stdenv.hostPlatform.system}". Its flake builds x86_64-linux, aarch64-linux and
          aarch64-darwin only.
        '');

      wrapBins = [ "solidcraft" "solidcraft-cli" ];

      # What the knobs above add up to. `wrapperEnv` (below) is this, plus
      # whatever the caller puts in `extraWrapperEnv`.
      derivedEnv =
        (lib.optionalAttrs (cfg.managedBy != null) { SOLIDCRAFT_MANAGED_BY = cfg.managedBy; })
        // (lib.optionalAttrs (!cfg.checkForUpdates) { SOLIDCRAFT_UPDATE_CHECK = "0"; })
        // (lib.optionalAttrs (cfg.windowSystem != null) {
             SOLIDCRAFT_WAYLAND = if cfg.windowSystem == "wayland" then "1" else "0";
           })
        // (lib.optionalAttrs (cfg.controlPort != null) {
             SOLIDCRAFT_CONTROL_PORT = toString cfg.controlPort;
           });

      wrapArgs = lib.concatStringsSep " " (
        lib.mapAttrsToList (k: v: lib.escapeShellArgs [ "--set" k v ]) cfg.wrapperEnv
      );

      # The JSON for /etc/solidcraft/policy.json. Booleans become 0/1
      # because upstream's parser only reads JSON numbers and strings and
      # silently drops a `true` — see the `policy` option.
      policyJson = builtins.toJSON (
        lib.mapAttrs (_: v: if builtins.isBool v then (if v then 1 else 0) else v) cfg.policy
      );

      # Nothing to inject: use the package as built. Otherwise join it and
      # wrap the two entry points, so the env travels with the program
      # rather than with the whole session.
      finalPackage =
        if cfg.wrapperEnv == { } then
          cfg.package
        else
          pkgs.symlinkJoin {
            name = "solidcraft-wrapped";
            paths = [ cfg.package ];
            nativeBuildInputs = [ pkgs.makeWrapper ];
            postBuild = ''
              ${lib.concatMapStrings (bin: ''
                wrapProgram $out/bin/${bin} ${wrapArgs}
              '') wrapBins}
            '';
          };
    in
    {
      options.deniac.cad.solidcraft = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Install SolidCraft on this host.";
        };

        package = lib.mkOption {
          type = lib.types.package;
          default = upstreamPackage;
          defaultText = "inputs.solidcraft.packages.\${system}.solidcraft";
          description = ''
            The SolidCraft package to install. Defaults to the pinned
            upstream flake's package for this host's system. The package
            provides both `bin/solidcraft` (the desktop app) and
            `bin/solidcraft-cli` (headless CLI + MCP server).
          '';
        };

        managedBy = lib.mkOption {
          type = with lib.types; nullOr str;
          default = "nix";
          description = ''
            Value of `SOLIDCRAFT_MANAGED_BY`. When set, the app treats
            this copy as owned by that launcher: the update window points
            at it instead of replacing files in place. `null` leaves the
            variable unset, so the app will offer to self-update.

            Keep this set on a NixOS host — an in-place self-update would
            replace a store-backed binary with something the store does
            not know about.
          '';
        };

        checkForUpdates = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Allow the app's own update check (a GET to GitHub's
            `releases/latest` at start-up and once a day; no identifiers
            or usage data are sent).

            `false` (the default here) sets `SOLIDCRAFT_UPDATE_CHECK=0`,
            which stops the checks entirely — the right setting when Nix
            owns the package. `true` leaves the variable unset so the
            default behaviour applies.
          '';
        };

        windowSystem = lib.mkOption {
          type = with lib.types; nullOr (enum [ "wayland" "x11" ]);
          default = null;
          description = ''
            Pin the window system: `"wayland"` sets `SOLIDCRAFT_WAYLAND=1`,
            `"x11"` sets `SOLIDCRAFT_WAYLAND=0`, `null` (default) leaves
            it unset and lets the app auto-detect.

            The environment variable wins over the app's own
            Preferences > Graphics > Window system. Note that winit has
            no file drag-and-drop on native Wayland, so `"x11"` (through
            XWayland) is what you want if you drop files in from a file
            manager.
          '';
        };

        controlPort = lib.mkOption {
          type = with lib.types; nullOr port;
          default = null;
          description = ''
            Relocate the localhost MCP/agent control channel by setting
            `SOLIDCRAFT_CONTROL_PORT`. `null` (default) leaves it unset,
            so the app uses its own default, 27878.

            This moves the channel; it does NOT close it. Closing it is
            the `agent_control` preference (default on), which has no
            environment override upstream.
          '';
        };

        policy = lib.mkOption {
          type = with lib.types; attrsOf (oneOf [ bool int str ]);
          default = { };
          example = {
            AgentControl = 0;
            ConnectAiApps = 0;
            AiPermissions = "ask";
          };
          description = ''
            Mandatory system-wide policy, written to
            `/etc/solidcraft/policy.json` — the file upstream reads at
            start-up as the organisation's answer. A value set here
            REPLACES the user's own preference, shows in the UI as set by
            the organisation, and — unlike the preference — survives
            `--safe-mode`, which is what makes this worth having.

            Empty by default: NO policy file is written and nothing changes.
            Opt in per host.

            Recognised keys are upstream's `LOCKS` / `ALLOWS` tables. The
            security-relevant ones:

              `AgentControl`     0 closes the MCP control channel entirely
                               (default upstream: on).
              `ConnectAiApps`    0 stops the app writing a `solidcraft`
                               MCP entry into other AI clients' configs.
              `AiFeatures`       0 turns off all AI features.
              `AiPermissions`    "ask" | "edits" | "all". "ask" keeps the
                               agent able to drive the app but forces it
                               to request before editing — the balanced
                               setting if you want CAD-over-MCP without
                               silent edits.
              `AgentTurnLimit`   0..200, caps agent chat turns.
              `CheckForUpdates`  0 locks update checks off.
              `UsageStatistics`  0 disables them AND stops the user
                               re-enabling them.
              `AllowEasyPrint` / `AllowProblemReports`
                               0 blocks features that send data outside
                               the machine.
              `OrganizationName` shown in the UI as who manages the app.

            SWITCHES ARE 0 / 1, NOT true / false. Upstream's parser
            (`policy.rs`, `Layer::read`) matches only JSON numbers and
            strings — a JSON `true` is not a case it handles and is
            silently dropped, so a policy written with booleans would look
            applied while enforcing nothing. This option accepts Nix
            booleans and converts them to 0/1 on the way out, so the
            footgun cannot be hit from here; the wire format is always
            integers.

            Only the top level is honoured. Upstream parses a `Recommended`
            sub-object but does not apply it yet, so do not set it.
          '';
        };

        extraWrapperEnv = lib.mkOption {
          type = with lib.types; attrsOf str;
          default = { };
          description = ''
            Extra environment for the wrapped `solidcraft` and
            `solidcraft-cli` binaries, for variables this aspect does not
            model. Merged over the derived set, so a key here wins.
          '';
        };

        wrapperEnv = lib.mkOption {
          type = with lib.types; attrsOf str;
          default = derivedEnv // cfg.extraWrapperEnv;
          defaultText = "Derived from managedBy / checkForUpdates / windowSystem / controlPort, plus extraWrapperEnv.";
          description = ''
            The environment actually injected into the wrapper: the values
            derived from the options above, merged with `extraWrapperEnv`.
            Read this to see what the wrapper will carry; set
            `extraWrapperEnv` instead of this, so the derived values are
            not replaced wholesale. An empty set means no wrapper is built.
          '';
        };
      };

      config = lib.mkIf cfg.enable {
        environment.systemPackages = [ finalPackage ];

        # Written only when a policy was actually requested, so the default
        # of `{ }` leaves /etc alone entirely.
        environment.etc."solidcraft/policy.json" = lib.mkIf (cfg.policy != { }) {
          text = policyJson;
          mode = "0644";
        };
      };
    };
  };
}
