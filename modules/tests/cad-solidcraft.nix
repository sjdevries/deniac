# Tests for `cad.solidcraft` — same fresh-eval pattern as tests/ai-comfyui.nix.
#
# What is under test is the aspect's own logic: the option surface, the
# type of the package it resolves to, and the environment it derives for
# the wrapper (`wrapperEnv`). The wrapper *build* (symlinkJoin +
# wrapProgram over the upstream package) is not exercised here — forcing
# it would build SolidCraft, which is a ~758k-line Rust app and belongs
# in a real build, not a unit test.

{ denTest, ... }:
{
  flake.tests.cad-solidcraft = {

    test-namespace-export = denTest (
      { inputs, den, deniac, igloo, ... }:
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };

        expr = {
          hasDescription = deniac.cad.solidcraft.description != null;
          hasNixosModule = builtins.isFunction deniac.cad.solidcraft.nixos;
        };
        expected = {
          hasDescription = true;
          hasNixosModule = true;
        };
      }
    );

    # Not enabled: nothing installed, but the derived wrapper environment is
    # still the Nix-safe default — managed by nix, no update checks, no
    # window-system pin, control channel left on the app's own port.
    test-inert-by-default = denTest (
      { inputs, den, deniac, igloo, ... }:
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };
        den.aspects.igloo.includes = [ deniac.cad.solidcraft ];

        expr = {
          enable = igloo.deniac.cad.solidcraft.enable;
          managedBy = igloo.deniac.cad.solidcraft.managedBy;
          checkForUpdates = igloo.deniac.cad.solidcraft.checkForUpdates;
          windowSystem = igloo.deniac.cad.solidcraft.windowSystem;
          controlPort = igloo.deniac.cad.solidcraft.controlPort;
          wrapperEnv = igloo.deniac.cad.solidcraft.wrapperEnv;
        };
        expected = {
          enable = false;
          managedBy = "nix";
          checkForUpdates = false;
          windowSystem = null;
          controlPort = null;
          wrapperEnv = {
            SOLIDCRAFT_MANAGED_BY = "nix";
            SOLIDCRAFT_UPDATE_CHECK = "0";
          };
        };
      }
    );

    # Every knob set: each one lands in the wrapper environment with the
    # value upstream expects (wayland -> "1", x11 -> "0", port -> string).
    test-wrapper-env-all-knobs = denTest (
      { inputs, den, deniac, igloo, ... }:
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };
        den.aspects.igloo.includes = [ deniac.cad.solidcraft ];
        den.aspects.igloo.nixos.deniac.cad.solidcraft = {
          enable = true;
          managedBy = "nix-testbed";
          checkForUpdates = true;
          windowSystem = "wayland";
          controlPort = 27900;
        };

        expr = {
          enable = igloo.deniac.cad.solidcraft.enable;
          env = igloo.deniac.cad.solidcraft.wrapperEnv;
        };
        expected = {
          enable = true;
          # checkForUpdates = true means the variable is NOT set.
          env = {
            SOLIDCRAFT_MANAGED_BY = "nix-testbed";
            SOLIDCRAFT_WAYLAND = "1";
            SOLIDCRAFT_CONTROL_PORT = "27900";
          };
        };
      }
    );

    # x11 is the "0" side of the same option, and managedBy = null drops
    # the variable entirely (the app may then self-update — not what you
    # want on NixOS, but the option must be able to say it).
    test-wrapper-env-x11-and-unmanaged = denTest (
      { inputs, den, deniac, igloo, ... }:
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };
        den.aspects.igloo.includes = [ deniac.cad.solidcraft ];
        den.aspects.igloo.nixos.deniac.cad.solidcraft = {
          enable = true;
          managedBy = null;
          windowSystem = "x11";
        };

        expr = {
          env = igloo.deniac.cad.solidcraft.wrapperEnv;
          hasManagedBy = builtins.hasAttr "SOLIDCRAFT_MANAGED_BY" igloo.deniac.cad.solidcraft.wrapperEnv;
          hasControlPort = builtins.hasAttr "SOLIDCRAFT_CONTROL_PORT" igloo.deniac.cad.solidcraft.wrapperEnv;
        };
        expected = {
          env = { SOLIDCRAFT_WAYLAND = "0"; SOLIDCRAFT_UPDATE_CHECK = "0"; };
          hasManagedBy = false;
          hasControlPort = false;
        };
      }
    );

    # The escape hatch: extra variables this aspect does not model ride
    # along via extraWrapperEnv, merged over the derived set rather than
    # replacing it.
    test-wrapper-env-extra-variable = denTest (
      { inputs, den, deniac, igloo, ... }:
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };
        den.aspects.igloo.includes = [ deniac.cad.solidcraft ];
        den.aspects.igloo.nixos.deniac.cad.solidcraft.extraWrapperEnv = {
          SOLIDCRAFT_RENDERER = "gl";
        };

        expr = {
          renderer = igloo.deniac.cad.solidcraft.wrapperEnv.SOLIDCRAFT_RENDERER;
          stillManaged = igloo.deniac.cad.solidcraft.wrapperEnv.SOLIDCRAFT_MANAGED_BY;
          extra = igloo.deniac.cad.solidcraft.extraWrapperEnv.SOLIDCRAFT_RENDERER;
        };
        expected = {
          renderer = "gl";
          stillManaged = "nix";
          extra = "gl";
        };
      }
    );
    # The check that was missing when this aspect first shipped, and the
    # reason it reached a real build broken: selecting `packages.<system>`
    # instead of `packages.<system>.solidcraft` hands the package-typed
    # option the whole per-system SET ({ default, solidcraft }). The
    # module system rejects that at activation — AFTER every
    # env-derivation test above had already passed green.
    #
    # Note on the idiom: `builtins.isDerivation` does NOT exist (verified
    # via builtins.hasAttr). A derivation here is a plain set carrying
    # outPath/pname/version, so those leaves are what distinguish a real
    # package from the attrset — on the SET they all resolve to null/false
    # and this test goes red instead of the build.
    test-package-resolves-to-derivation = denTest (
      { inputs, den, deniac, igloo, ... }:
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };
        den.aspects.igloo.includes = [ deniac.cad.solidcraft ];

        expr = {
          pname = igloo.deniac.cad.solidcraft.package.pname or null;
          version = igloo.deniac.cad.solidcraft.package.version or null;
          hasOutPath = igloo.deniac.cad.solidcraft.package ? outPath;
        };
        expected = {
          pname = "solidcraft";
          # BUMP TRIPWIRE — this literal MUST be updated in the same commit
          # that moves the `solidcraft` flake pin. It is not a real
          # breakage when it goes red on a bump; it is the guard doing its
          # job by proving the new pin actually took effect. Verified
          # 2026-11-14: bumping 0.28.0 -> 0.41.0 failed exactly here and
          # nowhere else (5/6 green), which is the intended signal.
          # 2026-11-15: bumping 0.41.0 -> 0.42.0 failed exactly here too
          # (actual resolved to 0.42.0), same intended signal.
          # 2026-11-29: bumping 0.42.0 -> 0.51.2 failed exactly here too
          # (actual resolved to 0.51.2), same intended signal — 5/6 green,
          # the other five including all four wrapper-env cases unaffected.
          # 2026-12-07: bumping 0.51.2 -> 0.58.1, same intended signal.
          # 2026-12-10: bumping 0.58.1 -> 0.60.2, same intended signal.
          # 2026-12-11: bumping 0.60.2 -> 0.61.0, same intended signal.
          # 2026-12-14: bumping 0.61.0 -> 0.64.0, same intended signal.
          # 2026-12-17: bumping 0.64.0 -> 0.67.1, same intended signal.
          version = "0.67.1";
          hasOutPath = true;
        };
      }
    );

    # The policy option is opt-in: with the default `{ }` NO file is
    # written at all, so adopting the new pin changes nothing on a host
    # that has not asked for a policy.
    test-policy-default-writes-nothing = denTest (
      { inputs, den, deniac, igloo, ... }:
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };
        den.aspects.igloo.includes = [ deniac.cad.solidcraft ];
        den.aspects.igloo.nixos.deniac.cad.solidcraft.enable = true;

        expr = {
          policy = igloo.deniac.cad.solidcraft.policy;
          hasFile = igloo.environment.etc ? "solidcraft/policy.json";
        };
        expected = {
          policy = { };
          hasFile = false;
        };
      }
    );

    # The conversion that actually matters: Nix booleans must reach the
    # wire as 0/1, never as JSON true/false. Upstream's Layer::read matches
    # only JSON numbers and strings, so a `true` on the wire is silently
    # dropped and the policy would look applied while enforcing nothing.
    test-policy-writes-int-switches = denTest (
      { inputs, den, deniac, igloo, ... }:
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };
        den.aspects.igloo.includes = [ deniac.cad.solidcraft ];
        den.aspects.igloo.nixos.deniac.cad.solidcraft = {
          enable = true;
          policy = {
            AgentControl = false;
            ConnectAiApps = false;
            AiPermissions = "ask";
          };
        };

        expr = {
          hasFile = igloo.environment.etc ? "solidcraft/policy.json";
          text = igloo.environment.etc."solidcraft/policy.json".text or null;
          mode = igloo.environment.etc."solidcraft/policy.json".mode or null;
        };
        expected = {
          hasFile = true;
          text = ''{"AgentControl":0,"AiPermissions":"ask","ConnectAiApps":0}'';
          mode = "0644";
        };
      }
    );
  };
}
