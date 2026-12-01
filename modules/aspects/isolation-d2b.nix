# deniac.isolation.d2b — declare the fleet's trust boundaries and the only
# flows allowed between them, rendered to the d2b v3 (ADR-046) shape.
#
# This is the aspect-level counterpart to `lib/compartment.nix`, and the two
# answer different questions:
#
#   compartment.nix   what shape does ONE app get when contained?
#   this aspect       which boundaries exist, and what may cross them?
#
# A fleet of compartments with no stated flow table is not an isolation
# model. The relationships either stay implicit in whatever launcher wires
# them up, or they get written down somewhere a human can read. This aspect
# is the "somewhere": zones, flows, and credential-releases as configuration,
# rendered into an inspectable artifact and checked at eval time.
#
# ── what it actually does on a system ──────────────────────────────────
# One thing, and only one: it writes the rendered v3 policy to
# `/etc/d2b/policy.json`. It starts no service, opens no socket, and
# enforces nothing. That is deliberate and it is the most important sentence
# in this file — see the caveat below.
#
# ── the caveat, stated plainly ─────────────────────────────────────────
# **The rendered policy is a declaration, not an enforcement path.** d2b v3
# is a frontier branch (ADR-046 rewrite, tip 2026-10-04), it is not a flake
# input here, and nothing on this host consumes `/etc/d2b/policy.json`.
# That is a wiring gap, not a build limitation — the crates do build and
# test under bare cargo — so treat this as temporary and check before
# repeating "it cannot be built".
#
# A control that reports as configured while enforcing nothing is the failure
# mode worth engineering against, so the aspect says so in three places: the
# option default is `false`, the generated file carries a header field
# recording that it is unwired, and the README lists it as declared-not-live.
# When a real substrate arrives, the file is already in the shape it consumes
# and only the consumer changes.
#
# ── why the policy is not written in d2b's own syntax ──────────────────
# d2b's control plane has churned twice already. Writing flows directly in
# v3's shape means every upstream reshuffle rewrites our policy, and a
# rewrite is exactly where a policy regression hides. The vocabulary here is
# ours; `lib/d2b.nix`'s `toD2bV3` is the only thing that knows v3. When v3
# moves, one function moves.
#
# Usage:
#   den.aspects.onyxia.includes = [ deniac.isolation.d2b ];
#   den.aspects.onyxia.nixos.deniac.isolation.d2b = {
#     enable = true;
#     zones = {
#       forge = { label = "git forge (LAN-exposed)"; };
#       agent = { label = "LLM agent compartment"; };
#     };
#     credentials.forge-git = {
#       resource = "forge.d2b/git";
#       subject  = "agent.d2b";
#       scope    = [ "git:push" "git:pull" ];
#     };
#     flows.agent-git = {
#       from = "agent";  to = "forge";  service = "git";
#       credential = "forge-git";
#     };
#   };
#
#   $ cat /etc/d2b/policy.json      # read the access, don't infer it
#
# Inert by default: `enable = false`, so including the aspect changes nothing
# until a host asks for it.
{ lib, ... }:
{
  deniac.isolation.d2b = {
    description = ''
      The fleet's **isolation policy as configuration**: trust boundaries
      (`zones`), the only channels allowed between them (`flows`), and the
      scoped, brokered credentials that gate those channels
      (`credentials`) — rendered into the d2b v3 (ADR-046) declaration shape
      and written to `/etc/d2b/policy.json`.

      The model is Qubes-shaped rather than firewall-shaped. Nothing crosses
      a zone boundary implicitly: every crossing is a *named* flow carrying a
      service and gated by a credential, so reading the flow table tells you
      the access instead of making you reconstruct it from launcher code.
      A credential is never held by the zone that uses it — it is released
      per-flow under an exactly-one authority and audited.

      Three eval-time checks ride along: every emitted verb is in the closed
      D040 set, no grant names a wildcard, and every flow's credential
      actually exists. A typo or a silent widening fails the build rather
      than quietly opening a hole at runtime.

      **Declared, not enforced.** d2b v3 is a frontier branch and no broker on
      this host consumes the rendered file. The aspect is the policy of
      record and the shape a future substrate reads; it refuses nothing today.
      Inert unless `enable = true`.
    '';

    nixos =
    { config, lib, pkgs, ... }:
    let
      cfg = config.deniac.isolation.d2b;
      d = import ../../lib/d2b.nix { inherit lib; };

      # The zones/flows/credentials options are submodules, so their values
      # are already plain attrsets — but `toD2bV3` wants its own constructors'
      # shape. The identity mapping below is that conversion, and it is
      # explicit rather than implicit so a future field has to be added in
      # one visible place instead of being silently dropped.
      zones = lib.mapAttrs (
        n: z: d.mkZone {
          name = n;
          inherit (z) label description realizes;
        }
      ) cfg.zones;

      flows = lib.mapAttrs (
        n: f: d.mkFlow {
          name = n;
          inherit (f) from to service credential description;
        }
      ) cfg.flows;

      credentials = lib.mapAttrs (
        n: c: d.mkCredentialRelease {
          name = n;
          inherit (c) resource subject scope description;
        }
      ) cfg.credentials;

      v3 = d.toD2bV3 { inherit zones flows credentials; };

      policyJson = builtins.toJSON {
        # Machine-readable honesty: anything reading this file can see that
        # no enforcer is wired to it, instead of inferring safety from the
        # file's existence.
        enforcedBy = null;
        note = ''
          Declared policy in d2b v3 (ADR-046) shape. No local broker
          consumes this file yet: it records intended policy, it does not
          enforce it. See deniac.isolation.d2b.
        '';
        inherit (v3) zones grants credentialExports;
      };
    in
    {
      options.deniac.isolation.d2b = {
        enable = lib.mkOption {
          default = false;
          type = lib.types.bool;
          description = ''
            Write the rendered isolation policy to
            `{file}`{path="etc/d2b/policy.json"}``. Default false: including
            the aspect changes nothing until a host asks for it.
          '';
        };

        zones = lib.mkOption {
          type = lib.types.attrsOf d.zoneType;
          default = { };
          example = {
            forge = { label = "git forge (LAN-exposed)"; };
            agent = { label = "LLM agent compartment"; realizes = "vm"; };
          };
          description = ''
            The trust boundaries, keyed by zone name. A zone is a boundary,
            not a machine — `realizes` says how it is realized (`vm`,
            `service` or `host`), and the same zone vocabulary can span
            several hosts.
          '';
        };

        flows = lib.mkOption {
          type = lib.types.attrsOf d.flowType;
          default = { };
          example = {
            agent-git = {
              from = "agent";
              to = "forge";
              service = "git";
              credential = "forge-git";
            };
          };
          description = ''
            The only channels allowed to cross a zone boundary. Each names a
            `from` zone, a `to` zone, the `service` that crosses, and the
            `credential` that gates it. A flow that is not listed here is not
            permitted — the table is the allowlist, and reading it is the
            same as reading the access.
          '';
        };

        credentials = lib.mkOption {
          type = lib.types.attrsOf d.credentialType;
          default = { };
          example = {
            forge-git = {
              resource = "forge.d2b/git";
              subject = "agent.d2b";
              scope = [
                "git:push"
                "git:pull"
              ];
            };
          };
          description = ''
            Brokered credential-releases. `subject` is *released* a scoped,
            single-purpose credential to `resource` per flow and never holds
            it; `scope` is a closed capability list. Each renders as a
            `ResourceExport` under an exactly-one `AuthorityDescriptor`, so
            a duplicate open is refused before it happens.
          '';
        };
      };

      config = lib.mkIf cfg.enable {
        environment.etc."d2b/policy.json".text = policyJson + "\n";

        # Eval-time gates. These are the same checks `lib/d2b.nix` exposes as
        # callable functions, and the test suite feeds those functions
        # deliberately broken input to prove they can go red — an assertion
        # nobody has seen fail is a decoration.
        assertions = [
          {
            assertion = v3._assertAllVerbsClosed;
            message = ''
              deniac.isolation.d2b: a flow emitted a verb outside the closed
              D040 set. Either a service mapping in lib/d2b.nix was widened
              or a grant names a verb the substrate does not define.
            '';
          }
          {
            assertion = v3._assertNoWildcards;
            message = ''
              deniac.isolation.d2b: a grant names a wildcard subject,
              resource or verb. Wildcards are refused by design — a flow must
              name both ends.
            '';
          }
          {
            assertion = v3._assertCredentialsExist;
            message = ''
              deniac.isolation.d2b: a flow names a `credential` that no
              `credentials` entry declares. The flow would read correctly and
              gate nothing.
            '';
          }
        ];

        # The policy is only meaningful if it can be read, so it is world-
        # readable on purpose: this is a policy of record, not a secret. The
        # rendered exports are opaque handles by construction.
        environment.etc."d2b/policy.json".mode = "0444";
      };
    };
  };
}
