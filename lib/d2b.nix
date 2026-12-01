# lib/d2b.nix — the isolation POLICY vocabulary, plus a thin adapter to the
# d2b v3 (ADR-046) control-plane declaration shape.
#
# ─────────────────────────────────────────────────────────────────────────
# WHY THIS FILE EXISTS
#
# `lib/compartment.nix` answers: what shape does ONE app get when it is
# contained? It is deliberately substrate-pluggable (`bwrap`, `munix`). What
# nothing in this repo answered is the question one level up:
#
#     which trust boundaries exist, and what is allowed to cross them?
#
# A pile of compartments with no stated flow table is not an isolation model;
# it is a pile of sandboxes whose relationships are implicit. The moment two
# compartments need to talk, the relationship gets hard-coded into whichever
# launcher happens to wire them, and nobody can read the policy without
# reading the code.
#
# So this file makes the relationships the first-class object:
#
#   zone — a trust boundary. NOT a VM; a VM is one way to realize a zone.
#   flow — a NAMED, policy-gated channel: `from` zone → `to` zone, carrying a
#          `service`, gated by a `credential`. Nothing crosses a boundary
#          implicitly; every crossing is a named flow.
#   credential-release — the broker hands `subject` a scoped, single-purpose
#          credential to `resource` for the duration of a flow. The subject
#          never HOLDS it.
#
# Read the flow table and you know the access. That is the whole point: the
# policy is the artifact, not a side effect of the launcher.
#
# ─────────────────────────────────────────────────────────────────────────
# WHY AN ADAPTER, AND WHY IT IS THIN
#
# d2b is a swappable substrate. Its control plane has already churned twice
# (v1 → v2 → v3), and v3 is itself a moving frontier branch. If the flow
# definitions were written directly in v3's syntax, every upstream reshuffle
# would rewrite our policy — and a rewrite is where policy regressions hide.
#
# So the policy is expressed in OUR vocabulary and only `toD2bV3` knows the
# target shape. When d2b shifts, one function moves; the flows do not.
#
# ─────────────────────────────────────────────────────────────────────────
# WHAT THIS DOES *NOT* DO — read this before trusting it
#
# It emits DECLARATIONS. It does not enforce anything, and it does not link
# d2b:
#
#   * no d2b flake input and no d2b build here. Note precisely why: upstream's
#     *supported* gate is Bazel + `make check`, but the crates do build and
#     test under bare cargo (toolchain 1.97.0) — so this is a "not wired yet"
#     boundary, not a "cannot be built" one. Do not treat it as permanent.
#   * no daemon, no broker, no runtime;
#   * nothing here can refuse a connection, because nothing here is on the
#     path of a connection.
#
# The enforcement lives in the substrate's `d2b-provider-credential` + broker;
# this layer *declares* the policy such a broker enforces. A declaration that
# enforces nothing is exactly the kind of control that reports as configured
# while doing nothing — which is why the aspect that consumes this keeps the
# rendered policy as an inspectable artifact and says plainly that it is not
# yet wired to an enforcer.
#
# ─────────────────────────────────────────────────────────────────────────
# PROVENANCE
#
# The v3 target shape is mapped against d2b ADR-046 (the resource-object /
# zone-control rearchitecture) on the `v3` branch, tip 2026-10-04, verified
# 2026-11-18. Concepts referenced and where they land:
#
#   zone-qualified identity              → zone.identity      ("<name>.d2b")
#   D040 resource verbs                  → grant.verbs        (closed set)
#     get / list / watch / create / update-spec / delete / use-credential
#   D040 session verbs                   → grant.verbs        (closed set)
#     connect / invoke / open-stream / relay / attach / cancel / observe /
#     audit-export
#   fail-closed on wildcard / self-assert→ grant.failClosed   (no "*" verb)
#   ResourceExport + AuthorityDescriptor → credentialExports  (exactly-one)
#   per-hop ZoneLink relay authorisation → grant.relay        (cross-host)
#
# The verb sets are kept as DATA rather than as prose so that the assertions
# below can actually check them. A grant naming a verb outside the closed set
# fails the *eval*, not the runtime.
# ─────────────────────────────────────────────────────────────────────────
{ lib }:

let
  inherit (lib) mkOption types;

  # ── the closed verb sets (D040) ──────────────────────────────────────
  # Two families, one list each. Kept as data so a test can assert every
  # emitted verb is in the closed set, and so widening the policy requires
  # editing this file — the one place a reviewer is looking.
  resourceVerbs = [
    "get"
    "list"
    "watch"
    "create"
    "update-spec"
    "delete"
    "use-credential"
  ];

  sessionVerbs = [
    "connect"
    "invoke"
    "open-stream"
    "relay"
    "attach"
    "cancel"
    "observe"
    "audit-export"
  ];

  allVerbs = resourceVerbs ++ sessionVerbs;

  # ── service → verb mapping ───────────────────────────────────────────
  # The verbs a flow needs, per service. Explicit rather than derived, so
  # the flow table reads as a list of decisions instead of a list of
  # surprises. A read-only git flow is a different service precisely because
  # it is a different decision.
  serviceVerbs = {
    git = [
      "use-credential"
      "connect"
      "invoke"
    ];
    "git-ro" = [
      "use-credential"
      "connect"
    ];
    clipboard = [
      "connect"
      "relay"
    ];
    network = [
      "connect"
      "open-stream"
    ];
  };

  serviceEnum = builtins.attrNames serviceVerbs;

  # ── the checks, as functions ─────────────────────────────────────────
  # Deliberately factored out of `toD2bV3` so they can be *called* on
  # hand-built input. An assertion that can only ever see well-formed input
  # is a decoration, and the only way to tell a live guard from a dead one is
  # to feed it something bad and watch it say no.
  checkVerbsClosed =
    grants:
    builtins.all (
      g: builtins.all (v: builtins.elem v allVerbs) g.verbs or [ ]
    ) grants;

  checkNoWildcards =
    grants:
    builtins.all (
      g:
      !(builtins.elem "*" (g.verbs or [ ]))
      && g.subject or "" != "*"
      && g.resource or "" != "*"
    ) grants;

  checkCredentialsExist =
    credentials: flows:
    builtins.all (
      f: f.credential or null == null || credentials ? ${f.credential}
    ) flows;

  # ── mkZone ───────────────────────────────────────────────────────────
  mkZone =
    {
      name,
      label ? name,
      description ? "",
      realizes ? "vm", # "vm" | "service" | "host"
    }:
    {
      inherit name label description realizes;
      # v3 zone-qualified identity. The `.d2b` suffix is the v3 zone-identity
      # convention; a different substrate ignores it, which is the point.
      identity = "${name}.d2b";
    };

  # ── mkFlow ───────────────────────────────────────────────────────────
  mkFlow =
    {
      name,
      from,
      to,
      service,
      credential ? null,
      description ? "",
    }:
    {
      inherit name from to service credential description;
    };

  # ── mkCredentialRelease ──────────────────────────────────────────────
  mkCredentialRelease =
    {
      name,
      resource,
      subject,
      scope ? [ ],
      description ? "",
    }:
    {
      inherit name resource subject scope description;
    };

  # ── toD2bV3 ──────────────────────────────────────────────────────────
  # Render {zones, flows, credentials} into the v3 declaration shape.
  # Pure; no d2b dependency.
  toD2bV3 =
    {
      zones ? { },
      flows ? { },
      credentials ? { },
    }:
    let
      zoneList = lib.attrValues zones;

      # Each flow becomes a D040 grant: subject = the `from` zone's identity,
      # resource = the `to` zone's resource qualified by service, verbs = the
      # closed set that service needs. No wildcard, ever.
      grantForFlow =
        f:
        let
          fromZone =
            zones.${f.from} or (throw "d2b flow '${f.name}': unknown 'from' zone '${f.from}'");
          toZone =
            zones.${f.to} or (throw "d2b flow '${f.name}': unknown 'to' zone '${f.to}'");
          verbs =
            serviceVerbs.${f.service}
              or (throw "d2b flow '${f.name}': no verb mapping for service '${f.service}'");
        in
        {
          inherit (f) name;
          subject = fromZone.identity;
          resource = "${toZone.identity}/${f.service}";
          inherit verbs;
          zone = toZone.name;
          # The grant carries exactly the verbs named. A wildcard or a
          # self-asserted widening is refused by the v3 authz layer.
          failClosed = true;
          # Cross-host flows carry a per-hop relay authorisation (ZoneLink).
          # Same-host flows have relay = null — no hop, no relay to trust.
          relay = if fromZone.name != toZone.name then { hop = "zonelink"; } else null;
          credential = f.credential;
        };

      # Each credential-release becomes a ResourceExport governed by an
      # AuthorityDescriptor with exactly-one-authority: a duplicate open is
      # refused before it happens, not detected afterwards.
      exportForCred =
        c:
        {
          inherit (c) name resource;
          releasedTo = c.subject;
          scope = c.scope;
          export = {
            kind = "ResourceExport";
            authority = {
              kind = "AuthorityDescriptor";
              exactlyOne = true;
              # The authority is not serializable and prints nothing
              # sensitive — it is a handle, not a secret to be leaked by a
              # `builtins.trace` or a crash dump.
              opaque = true;
            };
          };
        };

      grants = map grantForFlow (lib.attrValues flows);
    in
    {
      zones = lib.listToAttrs (
        map (z: {
          name = z.name;
          value = {
            identity = z.identity;
            label = z.label;
            realizes = z.realizes;
          };
        }) zoneList
      );

      inherit grants;

      credentialExports = map exportForCred (lib.attrValues credentials);

      # ── eval-time assertions ─────────────────────────────────────────
      # Booleans, not throws, so a test can assert on them directly. Each
      # delegates to the callable check above — the same code path a test
      # exercises with deliberately broken input, so the guard is proven
      # live rather than assumed.
      _assertAllVerbsClosed = checkVerbsClosed grants;

      _assertNoWildcards = checkNoWildcards grants;

      # Every flow's credential must actually exist. A flow naming a
      # credential nobody declared reads perfectly and gates nothing.
      _assertCredentialsExist = checkCredentialsExist credentials (lib.attrValues flows);
    };

  # ── option types, so a den aspect can declare policy as config ─────────
  zoneType = types.submodule (
    { name, ... }:
    {
      options = {
        label = mkOption {
          type = types.str;
          default = name;
          description = "Human label for the trust boundary.";
        };
        description = mkOption {
          type = types.str;
          default = "";
          description = "What this boundary is protecting.";
        };
        realizes = mkOption {
          type = types.enum [
            "vm"
            "service"
            "host"
          ];
          default = "vm";
          description = "How the zone is realized.";
        };
      };
    }
  );

  flowType = types.submodule ({ ... }: {
    options = {
      from = mkOption {
        type = types.str;
        description = "Source zone name.";
      };
      to = mkOption {
        type = types.str;
        description = "Destination zone name.";
      };
      service = mkOption {
        type = types.enum serviceEnum;
        description = "What crosses the boundary.";
      };
      credential = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Name of the credential-release that gates this flow.";
      };
      description = mkOption {
        type = types.str;
        default = "";
      };
    };
  });

  credentialType = types.submodule ({ ... }: {
    options = {
      resource = mkOption {
        type = types.str;
        description = "The resource the credential grants access to.";
      };
      subject = mkOption {
        type = types.str;
        description = "The zone identity the credential is released to.";
      };
      scope = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Closed capability list.";
      };
      description = mkOption {
        type = types.str;
        default = "";
      };
    };
  });
in
{
  inherit
    mkZone
    mkFlow
    mkCredentialRelease
    toD2bV3
    serviceVerbs
  resourceVerbs
    sessionVerbs
    allVerbs
    checkVerbsClosed
    checkNoWildcards
    checkCredentialsExist
    zoneType
    flowType
    credentialType
    ;
}
