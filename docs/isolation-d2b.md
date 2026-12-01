# `deniac.isolation.d2b` — the isolation policy of record

## What this is

A declaration of **which trust boundaries exist and what is allowed to cross
them**, rendered into the [d2b](https://github.com/vicondoa/d2b) v3 (ADR-046)
control-plane shape and written to `/etc/d2b/policy.json`.

It is the counterpart to [`lib/compartment.nix`](../lib/compartment.nix), and
the two answer different questions:

| | question |
| --- | --- |
| `lib/compartment.nix` | what shape does **one app** get when it is contained? |
| `deniac.isolation.d2b` | which **boundaries** exist, and what may cross them? |

A fleet of compartments with no stated flow table is not an isolation model.
Without this, the relationship between two compartments gets written into
whichever launcher happens to wire them together, and nobody can read the
policy without reading the code. Here, the flow table *is* the policy.

## Read this before trusting it

**It declares; it does not enforce.** The aspect starts no service, opens no
socket, and refuses nothing. There is no broker on a host consuming
`/etc/d2b/policy.json`.

That is a wiring gap, not a build limitation — d2b's crates do build and test
under bare cargo at the repo's pinned toolchain — but it is a gap, and a
control that reports as configured while enforcing nothing is the failure mode
worth engineering against. So the fact is recorded in four places rather than
none:

- `enable` defaults to `false`;
- the aspect description says "Declared, not enforced";
- the generated JSON carries `"enforcedBy": null`, so a reader cannot infer
  safety from the file's existence;
- this page says it first.

When a real substrate arrives, the file is already in the shape it consumes and
only the consumer changes.

## The three primitives

| primitive | what it is |
| --- | --- |
| `zones` | a trust boundary. **Not a VM** — a VM is one way to realize a zone. `realizes` says how (`vm`, `service`, `host`). |
| `flows` | a **named, policy-gated channel**: `from` zone → `to` zone, carrying a `service`, gated by a `credential`. Nothing crosses a boundary implicitly. |
| `credentials` | the brokered-credential pattern: `subject` is *released* a scoped, single-purpose credential to `resource` per flow, and never holds it. |

The model is Qubes-shaped rather than firewall-shaped: read the flow table and
you know the access, instead of reconstructing it from a launcher.

## Usage

```nix
den.aspects.onyxia.includes = [ deniac.isolation.d2b ];

den.aspects.onyxia.nixos.deniac.isolation.d2b = {
  enable = true;

  zones = {
    forge = { label = "git forge (LAN-exposed)"; };
    agent = { label = "LLM agent compartment"; realizes = "vm"; };
  };

  credentials.forge-git = {
    resource = "forge.d2b/git";
    subject  = "agent.d2b";
    scope    = [ "git:push" "git:pull" ];   # closed capability list
  };

  flows.agent-git = {
    from       = "agent";
    to         = "forge";
    service    = "git";
    credential = "forge-git";
  };
};
```

```console
$ cat /etc/d2b/policy.json
```

Inert unless `enable = true`.

## Options

| option | type | default | meaning |
| --- | --- | --- | --- |
| `enable` | bool | `false` | Write the rendered policy to `/etc/d2b/policy.json`. |
| `zones` | `attrsOf zoneType` | `{ }` | The trust boundaries, keyed by name. |
| `flows` | `attrsOf flowType` | `{ }` | The only channels allowed to cross a boundary. |
| `credentials` | `attrsOf credentialType` | `{ }` | Brokered credential-releases. |

`zoneType` fields: `label` (defaults to the key), `description`, `realizes`
(`vm` \| `service` \| `host`, default `vm`).

`flowType` fields: `from`, `to`, `service` (closed enum: `git`, `git-ro`,
`clipboard`, `network`), `credential` (nullable), `description`.

`credentialType` fields: `resource`, `subject`, `scope` (list of strings),
`description`.

## What gets emitted

Each zone becomes a zone-qualified identity (`agent.d2b`). Each flow becomes a
D040 grant with a **closed** verb set, `failClosed = true`, and a `zonelink`
relay only when the flow actually crosses hosts. Each credential becomes a
`ResourceExport` under an `AuthorityDescriptor` with `exactlyOne = true` (a
duplicate open is refused before it happens) and `opaque = true` (a handle, not
a secret a crash dump can leak).

```json
{"enforcedBy":null,
 "zones":{"agent":{"identity":"agent.d2b",…},"forge":{"identity":"forge.d2b",…}},
 "grants":[{"name":"agent-git","subject":"agent.d2b","resource":"forge.d2b/git",
            "verbs":["use-credential","connect","invoke"],"failClosed":true,
            "relay":{"hop":"zonelink"},"credential":"forge-git"}],
 "credentialExports":[{"name":"forge-git","releasedTo":"agent.d2b",
   "scope":["git:push","git:pull"],
   "export":{"kind":"ResourceExport","authority":{"kind":"AuthorityDescriptor",
              "exactlyOne":true,"opaque":true}}}]}
```

## Eval-time checks

Three guards, each of which fails the **build** rather than the runtime:

1. every emitted verb is in the closed D040 set;
2. no grant names a wildcard subject, resource or verb;
3. every flow's `credential` actually exists in `credentials`.

The third is the one that catches the quiet mistake: a flow naming a credential
nobody declared reads perfectly and gates nothing.

The checks are exposed as callable functions in
[`lib/d2b.nix`](../lib/d2b.nix) (`checkVerbsClosed`, `checkNoWildcards`,
`checkCredentialsExist`) specifically so the test suite can feed them
**deliberately broken input**. `test-the-guards-can-actually-go-red` asserts
both directions for all three. An assertion nobody has watched fail is a
decoration.

## Why an adapter, and why it is thin

d2b's control plane has already churned twice (v1 → v2 → v3), and v3 is itself a
moving frontier branch. Writing flows directly in v3's syntax would mean every
upstream reshuffle rewrites our policy — and a rewrite is where policy
regressions hide.

So the vocabulary here is ours, and `toD2bV3` in `lib/d2b.nix` is the only thing
that knows v3's shape. When d2b shifts, one function moves; the flow
definitions do not.

## Tests

```sh
nix run nixpkgs#nix-unit -- --flake .#.tests.isolation-d2b --impure
```

Eight tests, in `modules/tests/isolation-d2b.nix`: namespace export, inert by
default, vocabulary → v3 shape, the relay rule, the guards going red, unknown
zone throws, the enabled policy landing in `/etc`, and the closed service enum.

## Relationship to `sandbox.fastfetch` and `ai.hermes`

Those aspects use `lib/compartment.nix` to contain **an app**. This aspect
governs the **relationships between** the resulting zones. They compose: a
hermes jail is a realization of an `agent` zone, a Forgejo VM is a realization
of a `forge` zone, and the `agent-git` flow is the only thing that connects
them.
