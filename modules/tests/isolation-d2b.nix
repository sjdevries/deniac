# Tests for `deniac.isolation.d2b` and `lib/d2b.nix`.
#
# The load-bearing suite is `test-the-guards-can-actually-go-red`. The whole
# claim of this aspect is that a malformed policy fails the build instead of
# silently opening a hole — and a guard that has never been observed to fire
# is indistinguishable from a guard that cannot fire. So the good cases are
# paired with deliberately broken input fed to the SAME check functions the
# module uses, and both directions are asserted.
#
# Everything else pins the shape a future substrate consumes: zone-qualified
# identity, the closed verb set, fail-closed, and the relay rule. Those are
# the parts that are expensive to discover later, because a wrong answer here
# is a policy that reads correctly and means something else.
#
# Counts are asserted rather than "some threw": emptying a case list would
# otherwise turn the suite vacuously green.

{ denTest, ... }:
{
  flake.tests.isolation-d2b = {

    # ── shape: namespace export ────────────────────────────────────────
    test-namespace-export = denTest (
      { inputs, den, deniac, igloo, ... }:
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };

        expr = {
          hasDescription = deniac.isolation.d2b.description != null;
          hasNixosModule = builtins.isFunction deniac.isolation.d2b.nixos;
        };
        expected = {
          hasDescription = true;
          hasNixosModule = true;
        };
      }
    );

    # ── inert by default ───────────────────────────────────────────────
    # Including the aspect must write nothing. A policy aspect that emits a
    # file unconditionally is a policy aspect that every host inherits.
    test-inert-by-default = denTest (
      { inputs, den, deniac, igloo, ... }:
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };
        den.aspects.igloo.includes = [ deniac.isolation.d2b ];

        expr = {
          enable = igloo.deniac.isolation.d2b.enable;
          zones = igloo.deniac.isolation.d2b.zones;
          flows = igloo.deniac.isolation.d2b.flows;
          credentials = igloo.deniac.isolation.d2b.credentials;
          policyFile = igloo.environment.etc."d2b/policy.json".text or null;
        };
        expected = {
          enable = false;
          zones = { };
          flows = { };
          credentials = { };
          policyFile = null;
        };
      }
    );

    # ── the vocabulary renders into the v3 shape ───────────────────────
    test-vocabulary-renders-to-v3 = denTest (
      { inputs, den, deniac, ... }:
      let
        d = import ../../lib/d2b.nix { lib = inputs.nixpkgs.lib; };
        zones = {
          forge = d.mkZone { name = "forge"; label = "git forge"; };
          agent = d.mkZone { name = "agent"; };
        };
        credentials = {
          forge-git = d.mkCredentialRelease {
            name = "forge-git";
            resource = "forge.d2b/git";
            subject = "agent.d2b";
            scope = [
              "git:push"
              "git:pull"
            ];
          };
        };
        flows = {
          agent-git = d.mkFlow {
            name = "agent-git";
            from = "agent";
            to = "forge";
            service = "git";
            credential = "forge-git";
          };
        };
        v3 = d.toD2bV3 { inherit zones flows credentials; };
        g = builtins.head v3.grants;
        e = builtins.head v3.credentialExports;
      in
      {
        expr = {
          # zone-qualified identity
          agentIdentity = v3.zones.agent.identity;
          forgeIdentity = v3.zones.forge.identity;
          # the grant: who, on what, doing which closed verbs
          grantSubject = g.subject;
          grantResource = g.resource;
          grantVerbs = g.verbs;
          grantFailClosed = g.failClosed;
          # the credential export: exactly-one authority, opaque handle
          exportReleasedTo = e.releasedTo;
          exportExactlyOne = e.export.authority.exactlyOne;
          exportOpaque = e.export.authority.opaque;
          # the assertions hold on well-formed input
          assertionsHold = v3._assertAllVerbsClosed && v3._assertNoWildcards && v3._assertCredentialsExist;
        };
        expected = {
          agentIdentity = "agent.d2b";
          forgeIdentity = "forge.d2b";
          grantSubject = "agent.d2b";
          grantResource = "forge.d2b/git";
          grantVerbs = [
            "use-credential"
            "connect"
            "invoke"
          ];
          grantFailClosed = true;
          exportReleasedTo = "agent.d2b";
          exportExactlyOne = true;
          exportOpaque = true;
          assertionsHold = true;
        };
      }
    );

    # ── the relay rule: no hop, no relay to trust ──────────────────────
    # Cross-host flows carry a per-hop ZoneLink authorisation; same-host
    # flows carry none. Getting this backwards either invents a hop that
    # does not exist or drops the authorisation for one that does.
    test-relay-follows-the-hop = denTest (
      { inputs, den, deniac, ... }:
      let
        d = import ../../lib/d2b.nix { lib = inputs.nixpkgs.lib; };
        zones = {
          a = d.mkZone { name = "a"; };
          b = d.mkZone { name = "b"; };
        };
        v3 = d.toD2bV3 {
          inherit zones;
          flows = {
            sameHost = d.mkFlow {
              name = "sameHost";
              from = "a";
              to = "a";
              service = "clipboard";
            };
            crossHost = d.mkFlow {
              name = "crossHost";
              from = "a";
              to = "b";
              service = "network";
            };
          };
        };
        byName = n: builtins.head (builtins.filter (g: g.name == n) v3.grants);
      in
      {
        expr = {
          sameHostRelay = (byName "sameHost").relay;
          crossHostRelay = (byName "crossHost").relay;
          # a flow with no credential gates nothing by credential — the
          # grant still exists and is still fail-closed
          sameHostCredential = (byName "sameHost").credential;
        };
        expected = {
          sameHostRelay = null;
          crossHostRelay = { hop = "zonelink"; };
          sameHostCredential = null;
        };
      }
    );

    # ── THE GUARDS CAN ACTUALLY GO RED ─────────────────────────────────
    #
    # This is the test that makes the other assertions worth anything. Each
    # guard is fed one broken input and one clean input, and both results
    # are asserted. If a guard is ever rewired into a no-op, this goes red
    # instead of the suite quietly becoming vacuous.
    test-the-guards-can-actually-go-red = denTest (
      { inputs, den, deniac, ... }:
      let
        d = import ../../lib/d2b.nix { lib = inputs.nixpkgs.lib; };
        clean = [
          {
            subject = "a.d2b";
            resource = "b.d2b/git";
            verbs = [ "connect" ];
          }
        ];
      in
      {
        expr = {
          # guard 1: verbs must come from the closed D040 set
          cleanVerbsPass = d.checkVerbsClosed clean;
          bogusVerbFails = !d.checkVerbsClosed [
            {
              subject = "a.d2b";
              resource = "b.d2b/git";
              verbs = [ "teleport" ];
            }
          ];
          wildcardVerbFails = !d.checkVerbsClosed [
            {
              subject = "a.d2b";
              resource = "b.d2b/git";
              verbs = [ "*" ];
            }
          ];

          # guard 2: no wildcard on either end
          cleanWildcardsPass = d.checkNoWildcards clean;
          wildcardSubjectFails = !d.checkNoWildcards [
            {
              subject = "*";
              resource = "b.d2b/git";
              verbs = [ "connect" ];
            }
          ];
          wildcardResourceFails = !d.checkNoWildcards [
            {
              subject = "a.d2b";
              resource = "*";
              verbs = [ "connect" ];
            }
          ];

          # guard 3: a flow naming a credential nobody declared
          credsPresent = d.checkCredentialsExist { x = { }; } [
            {
              name = "f";
              credential = "x";
            }
          ];
          danglingCredentialFails = !d.checkCredentialsExist { } [
            {
              name = "f";
              credential = "ghost";
            }
          ];
          noCredentialIsFine = d.checkCredentialsExist { } [
            {
              name = "f";
              credential = null;
            }
          ];

          # the closed set is real data, not an empty list that passes
          # everything by vacuity
          verbSetNonEmpty = (builtins.length d.allVerbs) > 10;
        };
        expected = {
          cleanVerbsPass = true;
          bogusVerbFails = true;
          wildcardVerbFails = true;
          cleanWildcardsPass = true;
          wildcardSubjectFails = true;
          wildcardResourceFails = true;
          credsPresent = true;
          danglingCredentialFails = true;
          noCredentialIsFine = true;
          verbSetNonEmpty = true;
        };
      }
    );

    # ── a flow naming an unknown zone fails at eval ────────────────────
    test-unknown-zone-throws = denTest (
      { inputs, den, deniac, ... }:
      let
        d = import ../../lib/d2b.nix { lib = inputs.nixpkgs.lib; };
        zones = { a = d.mkZone { name = "a"; }; };
        # `toD2bV3` returns a lazy attrset, so tryEval on it stops at WHNF
        # and never reaches the grant that throws — the guard would look inert
        # while passing. Forcing the list spine is NOT enough either:
        # `builtins.length` forces the spine but leaves every element lazy,
        # and forcing a grant attrset to WHNF leaves its `resource` field
        # lazy too, which is where the unknown-zone lookup lives. deepSeq is
        # the blunt instrument that actually reaches it. (Same family as the
        # header note in tests/tiers.nix.)
        bad = builtins.tryEval (
          builtins.deepSeq (
            d.toD2bV3 {
              inherit zones;
              flows = {
                oops = d.mkFlow {
                  name = "oops";
                  from = "a";
                  to = "nowhere";
                  service = "git";
                };
              };
            }
          ) true
        );
      in
      {
        expr = { unknownZoneRejected = !bad.success; };
        expected = { unknownZoneRejected = true; };
      }
    );

    # ── enabled: the policy lands in /etc, readable, and says it is
    #    unwired ────────────────────────────────────────────────────────
    test-enabled-writes-the-policy = denTest (
      { inputs, den, deniac, igloo, ... }:
      let
        has = needle: hay:
          builtins.stringLength (builtins.replaceStrings [ needle ] [ "" ] hay)
            < builtins.stringLength hay;
      in
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };
        den.aspects.igloo.includes = [ deniac.isolation.d2b ];
        den.aspects.igloo.nixos.deniac.isolation.d2b = {
          enable = true;
          zones = {
            forge = { label = "git forge (LAN-exposed)"; };
            agent = { label = "LLM agent compartment"; };
          };
          credentials.forge-git = {
            resource = "forge.d2b/git";
            subject = "agent.d2b";
            scope = [
              "git:push"
              "git:pull"
            ];
          };
          flows.agent-git = {
            from = "agent";
            to = "forge";
            service = "git";
            credential = "forge-git";
          };
        };

        expr = {
          mode = igloo.environment.etc."d2b/policy.json".mode or null;
          namesTheGrant = has "agent-git" (
            igloo.environment.etc."d2b/policy.json".text or ""
          );
          namesTheIdentity = has "agent.d2b" (
            igloo.environment.etc."d2b/policy.json".text or ""
          );
          namesTheScope = has "git:push" (
            igloo.environment.etc."d2b/policy.json".text or ""
          );
          # The honesty field: a reader cannot mistake this for enforcement.
          declaresItselfUnenforced = has "\"enforcedBy\":null" (
            igloo.environment.etc."d2b/policy.json".text or ""
          );
          # A file that is not a JSON object is a policy nobody can parse.
          startsAsJsonObject = builtins.substring 0 1 (
            igloo.environment.etc."d2b/policy.json".text or ""
          ) == "{";
        };
        expected = {
          mode = "0444";
          namesTheGrant = true;
          namesTheIdentity = true;
          namesTheScope = true;
          declaresItselfUnenforced = true;
          startsAsJsonObject = true;
        };
      }
    );

    # ── the service enum is closed ─────────────────────────────────────
    # A flow can only name a service the verb table knows about, so an
    # un-mapped service is a type error rather than a runtime throw.
    test-service-enum-is-closed = denTest (
      { inputs, den, deniac, igloo, ... }:
      let
        d = import ../../lib/d2b.nix { lib = inputs.nixpkgs.lib; };
        # Force a LEAF: a submodule's per-field type errors surface when the
        # field is forced, not when the submodule attrset reaches WHNF.
        bad = builtins.tryEval (
          (inputs.nixpkgs.lib.evalModules {
            modules = [
              {
                options.f = inputs.nixpkgs.lib.mkOption { type = d.flowType; };
                config.f = {
                  from = "a";
                  to = "b";
                  service = "telepathy";
                };
              }
            ];
          }).config.f.service
        );
      in
      {
        imports = [ (inputs.den.namespace "deniac" [ inputs.self ]) ];
        den.hosts.x86_64-linux.igloo = { };

        expr = {
          unknownServiceRejected = !bad.success;
          # Every service in the table maps only to verbs in the closed set,
          # so the table and the type cannot drift apart silently.
          everyMappedVerbIsClosed = builtins.all (
            s: builtins.all (v: builtins.elem v d.allVerbs) d.serviceVerbs.${s}
          ) (builtins.attrNames d.serviceVerbs);
          # And the table is not empty — an empty one would pass the above
          # by vacuity while making every flow a type error.
          serviceTableNonEmpty = (builtins.length (builtins.attrNames d.serviceVerbs)) >= 4;
        };
        expected = {
          unknownServiceRejected = true;
          everyMappedVerbIsClosed = true;
          serviceTableNonEmpty = true;
        };
      }
    );
  };
}
