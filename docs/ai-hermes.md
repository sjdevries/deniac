# deniac.ai.hermes — Hermes Agent in role-compartment jails

[Hermes Agent](https://github.com/NousResearch/hermes-agent) (Nous
Research, **MIT**) is a self-improving agent: persistent memory, skills it
writes from experience, a mutable `~/.hermes` state directory. This
aspect runs it in **role compartments** — least-privilege profiles
(researcher / coder / reviewer / creator) — each enforced by either
[bubblewrap](https://github.com/containers/bubblewrap) (a daemonless,
rootless mount-namespace jail) or [munix](https://git.clan.lol/clan/munix)
(a KVM microVM).

## The security model: remove the capability, not the attack

Prompt injection is a **confused-deputy** attack. The agent is tricked by
text it reads (a web page, a repo file, an MCP response) into doing
something you didn't ask for. You cannot reliably *detect* the malicious
text — it looks like any other text. But you can **remove or bound the
capability**, so a compartment simply cannot touch what it was never given.

The model is three strategies, matched to each role:

| Role | Threat | Strategy | Compartment |
| --- | --- | --- | --- |
| **researcher** | reads untrusted web, may be injected | **remove** — no secrets, no push | web tools only; writes to a `research-out` dir; cannot read `~/.ssh`/`~/.aws` |
| **coder** | edits a repo, may be injected | **keep-away** — scoped to the repo | repo rw; git creds via env; no other home access |
| **reviewer** | reads untrusted code, must not leak | **contain** — no egress | repo ro; `network = "none"` |
| **creator** | runs ComfyUI custom nodes (arbitrary code) | **contain** — microVM | GPU microVM; store ro / output rw / no secrets |

**Handoff is a data diode.** A researcher's output lands in a directory a
*human* reviews before it reaches a privileged compartment. Never
researcher → coder directly; the human is the gate.

## Two enforcement backends (compose, don't compete)

Match the backend to the threat. They are not alternatives to choose between
globally — each profile picks its backend.

| | **bwrap** (Tier A) | **munix** (Tier B) |
|---|---|---|
| Boundary | mount namespace (shared kernel) | KVM microVM (separate guest kernel) |
| Stops | confused-deputy (filesystem capability) | + jail-escape vs a compromised tool/MCP server |
| Network | all-or-nothing (`--unshare-net` cuts localhost too) | per-VM: `--no-network` is a clean boundary |
| Cost | near-zero | KVM + a guest closure |

**`enforcement = "munix"` is the default — the target.** The Nix³OS model puts
every agent compartment in a Tier-1 microVM: a uniform strong boundary
(separate guest kernel) with a per-VM routable network. **`enforcement =
"bwrap"` is the fallback** — for hosts without KVM / nested virt, or a
compartment you deliberately want lighter.

The honest nuance: bwrap + the default-deny allowlist *already* defeats
the confused-deputy / prompt-injection threat — the agent can't touch
what it wasn't given, injected or not. munix doesn't make the *injection*
defense stronger; it adds **jail-escape containment** against a
compromised tool/MCP server, plus the per-VM network. "Always munix" is
the target (uniform boundary + per-VM egress), not a strict requirement
for the injection threat alone. "Don't over-stack" means don't run
bwrap+munix+nono when one boundary suffices — not "don't use munix."

## Model routing (the always-munix crux)

Every compartment needs the model, but a microVM guest can't reach the
host's `127.0.0.1`. The aspect does **not** hardcode the routing — each
profile declares `settings.model.base_url`, and the launcher never
touches the model. That single declared knob is the seam that lets the
topology change without a re-architecture: **today the model is local**
(same box, reached over the VM tap); **the intent is to break it apart**
onto a separate LLM machine reached over netbird/VPN. Same `base_url`
option, different value:

| Topology | `model.base_url` | Notes |
| --- | --- | --- |
| **Local today** — host model, VM-bridge tap | `http://<host-tap-ip>:8731/v1` | one model serves all VMs; tap firewall gates who reaches it |
| **Break-apart later** — separate LLM box over netbird/VPN | `http://<netbird-host>:8731/v1` | the model host is just another allowlisted egress destination — same class as "internet" or "git remote" |
| Model bundled in-VM | `http://127.0.0.1:8731/v1` | cleanest isolation; a model per VM (heavy) |

The netbird/VPN target is the cleanest fit for the egress model: the
model host is a declared destination on the per-VM tap firewall, exactly
like the researcher's internet or the coder's git remote. The
fine-grained per-VM egress (model-host yes / internet maybe / git only)
is enforced by the **host-level tap firewall** over munix's virtio-net —
not by the launcher. The launcher's `network` flag is coarse:
`"none"` → `--no-network` is a *total* boundary (cuts the model too, so
use it only with an in-VM model); `"full"` + a tap rule gives
"model yes / internet no" for the reviewer.

> **Caveats (honest scope).** These compartments defeat the
> confused-deputy / prompt-injection threat. They do **not** defeat a
> kernel exploit or a compromised supply chain (a malicious package in the
> closure runs with whatever the closure has). Granting an MCP server is
> granting its capability — a tool with network + a secret can exfiltrate
> regardless of the jail around the *agent*. Bound the tool, not just the
> agent.

## The default-deny crux

The single most important property: **the real home is never bound.** The
old single-jail model bound `$HOME` read-write and added knobs — which
meant a "researcher" could still read `~/.ssh`, `~/.aws`, and browser
profiles. The compartment model flips this to a **default-deny bind
allowlist**:

- The agent's `HOME` is its own profile `home/` dir (inside the bound
  profile directory), **not** the real home.
- `XDG_RUNTIME_DIR` points at the tmpfs `/tmp`, so the agent gets a
  fresh runtime dir instead of the real session sockets (wayland/pulse).
- Every path the agent may touch is declared in `bindReadonly` /
  `bindReadwrite`. Everything else — the rest of the real home, sibling
  profiles — is simply absent inside the jail.

This is asserted in the test suite (`test-bwrap-default-deny`), not just
documented.

## Reproducibility model: configuration vs. experience

The line the jail draws is **what the stack IS** (declared in Nix,
hash-pinned) versus **what the agent LEARNED** (mutable, backed up):

| Tier | Contents | Fate |
| --- | --- | --- |
| **Declared** | hermes package, jail wrappers, per-profile `config.yaml` (tools/settings) + `SOUL.md`, bind allowlists | `nix build` — reproducible from the flake |
| **Mutable** | `~/.hermes/profiles/<name>/` — sessions, skills, memories, the agent's own learned config keys | **Back it up** like precious-bulk weights; never rebuilt |

Declared config is merged over the agent's learned `config.yaml` with a
**preserve-learned-keys** merge (declared keys win; learned keys are
kept). So you can declare a compartment's tools and persona without
clobbering what the agent has learned in it.

## Why bubblewrap, not the upstream podman container

The upstream NixOS module's container mode runs the container **as root**
(its own docs: "Podman's rootful containers require sudo"). Rootless
podman is not a configuration of that module — it contradicts it — and
on this fleet the sudoless path failed completely (and the sudo
compromise too). Bubblewrap delivers the jail with none of that:

| | upstream container mode | bwrap |
|---|---|---|
| Daemon | podman/dockerd | none |
| Privilege | root (sudo for CLI) | your user |
| Image | Ubuntu base | none (Nix store) |
| Host protection | container boundary | mount namespace, system ro, default-deny home |

## Options

Top level:

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `enable` | bool | `false` | Install the compartmentalized jails |
| `package` | package | `llm-agents-hermes` `hermes-agent` | The hermes build. Its own input, independent of `llm-agents-dsh`, so hermes and dsh bump separately. |
| `profiles` | attrs of profile | `{}` | The role compartments (below) |

Each profile (`profiles.<name>`):

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `enforcement` | `"bwrap"` \| `"munix"` | `"munix"` | How the compartment is contained (munix = target; bwrap = fallback for non-KVM hosts) |
| `bindReadonly` | [str] | `[]` | Host dirs bound read-only |
| `bindReadwrite` | [str] | `[]` | Host dirs bound read-write (the compartment's workspace) |
| `mcpServers` | attrs | `{}` | The compartment's tools, rendered to `config.yaml` `mcp_servers` |
| `settings` | attrs | `{}` | Extra behavioral keys merged into `config.yaml` |
| `soul` | nullOr str | `null` | Persona rendered to `SOUL.md` (null = leave the agent's own) |
| `network` | `"full"` \| `"none"` | `"full"` | munix egress posture (`none` → `--no-network`) |
| `gpu` | bool | `false` | munix: pass GPU through |
| `exposure` | [`"audio"` \| `"video"` \| `"wayland"` \| `"portals"`] | `[]` | **Which host surfaces the guest may reach.** Empty = DENIED, not unspecified — the launcher emits an explicit `--no-wayland --no-pipewire`. Orthogonal to `gpu`: graphics never implies audio. |
| `exposureAck` | same enum | `[]` | Required to grant an exfiltrating surface (`wayland`, `portals`) on a compartment holding `global`-tier state. Without it the eval throws. |

### `exposure` — the reachability axis

`gpu` says whether the guest gets a GPU. `exposure` says which **host
surfaces** the guest may reach. They are orthogonal, and `exposure` is
authoritative: `gpu = true` does not grant wayland or audio, and
`exposure = [ "wayland" ]` does not imply a GPU.

The direction matters more than it looks. **munix exposes by default** —
wayland and PipeWire are bound into the guest unless explicitly negated.
So the empty set here is not silence: it emits the deny flags, and a
reviewer reading the generated launcher can see the denial.

Two couplings to know before reaching for it:

- **You cannot grant `audio` while denying `video`.** Upstream carries
  camera access over the *same* PipeWire socket, so granting either
  suppresses the shared `--no-pipewire` flag. Pinned by a test rather
  than left as a comment.
- **`portals` has no real deny flag yet.** Upstream's fix lives in
  `clan/sidebus`, not the launcher CLI. Naming it changes nothing;
  omitting it cannot remove it either. Recorded in `lib/exposure.nix` so
  the gap is explicit rather than silently missing.

What each surface actually leaks is in `lib/exposure.nix:surfaceInfo`, and
`lib.exposure.describe` renders it for a given config.

```nix
# A reviewer that must not see the desktop or the microphone.
deniac.ai.hermes.profiles.reviewer = {
  enforcement = "munix";
  network = "none";
  exposure = [ ];              # --no-wayland --no-pipewire, explicitly
};

# A creator profile that legitimately needs a display and audio.
deniac.ai.hermes.profiles.creator = {
  enforcement = "munix";
  gpu = true;
  exposure = [ "wayland" "audio" ];   # grants both; video comes along
};

# Global-tier state + a channel out = must be named.
deniac.ai.hermes.profiles.reviewer = {
  tier = "global";
  exposure = [ "wayland" ];
  exposureAck = [ "wayland" ];  # without this, eval throws
};
```
| `munixPackage` | nullOr package | `null` | munix runner (consumer-provided; deniac doesn't pin libkrun/KVM) |
| `munixClosure` | nullOr str | `null` | the NixOS toplevel the microVM boots |
| `storeSlice.mode` | `"closure"` \| `"erofs"` | `"closure"` | how the restricted store is assembled — see `storeSlice` below |
| `storeSlice.storePaths` | str (`…/store-paths`) | — | the closureInfo `store-paths` **FILE** (the type refuses the directory) |
| `storeSlice.image` | nullOr str | `null` | `erofs` mode only: the prebuilt erofs image (`--store-dev`); required there, asserted |
| `storeSlice` | nullOr `{ mode, storePaths, image?; }` | `null` | opt-in closure-only `/nix/store` — the guest sees only its own closure's paths. **`"closure"` (default)** bind-mounts those paths off the host store as virtiofs submounts: **zero extra disk**, N guests cost nothing extra. **`"erofs"`** boots one prebuilt block-device image instead: a single mount at boot, but a full copy of the closure **per guest** (2.65 GiB compressed each) — use only where boot latency genuinely matters. Both need the forked munix (`feat/store-mode`, upstream PR clan/munix #40) |
| `extraPackages` | [package] | `[]` | Extra PATH packages |
| `env` | attrs | `{}` | Extra env vars in the compartment |

Each profile generates a launcher: `hermes-jailed-<name>` (bwrap) or
`hermes-munix-<name>` (munix), and renders its declared `config.yaml` +
`SOUL.md` into `~/.hermes/profiles/<name>/` at activation.

## Usage

```nix
den.aspects.tux.includes = [ deniac.ai.hermes ];
den.aspects.tux.homeManager.deniac.ai.hermes = {
  enable = true;

  # The model base_url is the seam: local today, a separate netbird LLM
  # box later — same knob, different value.
  profiles = {
    # Reads the web, gets injected, has nothing to steal. munix by default.
    researcher = {
      # Both the runner and the closure come from ONE input — the
      # templates/hermes-munix-guest flake (see "Where the closure comes
      # from" below). They must be the same munix the guest was built with.
      munixPackage = inputs.hermes-munix-guest.packages.x86_64-linux.munix;
      munixClosure = toString inputs.hermes-munix-guest.packages.x86_64-linux.researcher-toplevel;
      # Optional: closure-only /nix/store (the guest sees only its own
      # closure, not the host store). The default `mode = "closure"`
      # bind-mounts the closure's paths off the host store — no image, no
      # extra disk. Note the `/store-paths` suffix: that's the FILE inside
      # the closureInfo output, not the output directory itself — the
      # option type refuses the directory form (it fails at boot, not eval).
      storeSlice = {
        storePaths = "${inputs.hermes-munix-guest.packages.x86_64-linux.researcher-store-paths}/store-paths";
      };
      bindReadwrite = [ "/home/tux/research-out" ];   # its only write target
      mcpServers.donsetch.command = "donsetch";
      settings.model.base_url = "http://100.64.0.1:8731/v1";  # local today
      soul = "You are a research assistant. No secrets, no push.";
    };

    # Edits one repo. Git creds via env; nothing else from home.
    coder = {
      munixPackage = inputs.munix.packages.x86_64-linux.munix;
      munixClosure = "/nix/store/...-coder-toplevel";
      bindReadwrite = [ "/home/tux/work/myrepo" ];
      env.GIT_SSH_COMMAND = "ssh -i /home/tux/.ssh/deploy_key";
      settings.model.base_url = "http://100.64.0.1:8731/v1";
    };

    # Reads untrusted code, must not leak. No internet; reaches the model
    # over the tap (network="full" + a host tap rule: model yes, internet
    # no). Use network="none" only if the model is bundled in-VM.
    reviewer = {
      munixPackage = inputs.munix.packages.x86_64-linux.munix;
      munixClosure = "/nix/store/...-reviewer-toplevel";
      network = "full";
      bindReadonly = [ "/home/tux/work/myrepo" ];
      settings.model.base_url = "http://100.64.0.1:8731/v1";
    };

    # A deliberately-lighter compartment opts into the bwrap fallback
    # (e.g. a host without KVM, or a trusted local-only task).
    trusted-local = {
      enforcement = "bwrap";
      bindReadwrite = [ "/home/tux/work/trusted" ];
    };
  };
};
```

Then `hermes-munix-researcher …`, `hermes-munix-coder …`,
`hermes-munix-reviewer …`, `hermes-jailed-trusted-local …`. The
researcher's `research-out` is reviewed by a human before anything in it
reaches the coder — the data diode.

### Where the closure comes from (validated 2026-10-08)

`munixClosure` is the **NixOS toplevel** the microVM boots — the VM's
entire visible `/nix/store`. It is built by the
`templates/hermes-munix-guest` flake, which exposes three outputs:

| output | what it is |
| --- | --- |
| `researcher` | the wrapped `.munix` launcher (bakes `MICROVM_DEFAULT_COMMAND`) — run directly |
| `researcher-toplevel` | the **raw toplevel** — what `munixClosure` points at |
| `researcher-store-paths` | the `pkgs.closureInfo` output — its `store-paths` file is what `storeSlice.storePaths` points at (both modes) |
| `researcher-store-erofs` | the erofs block-device image — only needed for `storeSlice.mode = "erofs"`. Harmless to leave unreferenced: Nix never builds what nothing points at |
| `munix` | the runner binary the guest was built against (re-exposed so one input suffices) |

The guest must be built with the **munix-pinned nixpkgs**
(`nixpkgs.follows = "munix/nixpkgs"`), which is *not* the deniac main
flake's nixpkgs — so the template stays a **separate flake**, and a
consumer references its outputs rather than rebuilding the guest in the
main eval. Pin that one input however you like:

- **own repo** — publish `hermes-munix-guest` standalone; cleanest URL pin.
- **subdir of deniac** — `git+https://…/deniac?ref=…&dir=templates/hermes-munix-guest`
  (verify the `dir=` fetcher works for your Nix).
- **local path** — `../deniac/templates/hermes-munix-guest` for dev
  (pairs with `--override-input deniac ../deniac`); not a committable pin.

**End-to-end validation** (this machine, KVM): the researcher closure
boots, `hermes` resolves at `/run/current-system/sw/bin/hermes`
(v0.21.3), and a host↔guest virtiofs bind round-trips a file. The
generated `hermes-munix-<name>` launcher assembles `--no-network` /
`--no-gpu` / `--ro-bind` / `--bind` exactly per the profile, guards an
empty `munixClosure`, and `exec`s `munix … "$CLOSURE" hermes -p <name>`.

**Runtime tuning.** bwrap jails need one round of missing-mount tuning per
agent version. Start strict (default-deny); if hermes reports a missing
path, add it to that profile's `bindReadonly`/`bindReadwrite` and bake it
into the default.

## Semi-autonomous handoff: the coder's jail + approval gate

A compartment can be **semi-autonomous** — driven forward by a peer signal
("research done, continue coding") — while keeping its blast radius small.
The rule that makes both true at once:

> **A peer message can only trigger what the receiver is *capable of* and
> *approved to do*.** Bound those two, and the sender's trust stops mattering.

Two independent gates on the coder:

**1. The jail (capability) — what it can touch.** No push credentials bound.
The coder works in a local worktree; it physically cannot push to `main`
because the key is not in its world.

```nix
coder = {
  enforcement = "munix";
  bindReadwrite = [ "/home/tux/coder-worktree" "/home/tux/coder-scratch" ];
  bindReadonly  = [ "/home/tux/research-out" ];   # researcher's findings, read-only
  # NOT bound: ~/.ssh, ~/.aws, the creator compartment, host secrets.
  settings.model.base_url = "http://100.64.0.1:8731/v1";
};
```

**2. The approval gate (command) — what it can run unattended.**
`approvals.mode = "smart"` has an auxiliary LLM assess every shell command:
low-risk auto-runs, high-risk denies, uncertain prompts. The `command_allowlist`
makes the *reversible* work run without friction:

```nix
settings.approvals.mode = "smart";
settings.command_allowlist = [
  "git status" "git diff" "git log" "git add" "git commit"
  "git checkout" "git branch"
  "pytest" "cargo test" "npm test" "make test"
];
# NOT allowlisted → smart gate / deny:
#   git push, git push --force, git reset --hard, rm -rf, sudo, deploy.
# Destructive classes are never auto-approved regardless of the allowlist.
```

**The split that reconciles autonomy with blast radius:**

| Reversible → auto-run | Irreversible → human gate |
| --- | --- |
| edit, test, commit to a branch | push to main, deploy, spend |
| read `research-out` | touch credentials |

So the researcher can genuinely drive the coder —
`hermes peer run coder "research done: <summary>, continue"` — and the worst
a *compromised* researcher can produce is a **tested branch awaiting your
merge**. The ceiling is set by the coder's jail + allowlist, not by trusting
the researcher.

**The credential caveat.** `peer` requires the sender to hold the receiver's
`API_SERVER_KEY` (stored in the sender's `~/.hermes/.env`). A web-compromised
researcher holding the coder's key is a hostile sender with a live credentialed
channel — which is exactly why the coder's jail + approvals are the wall, not
the peer auth.

**Prefer pull over push.** To remove the credential exposure entirely, flip
the direction: the coder (more trusted) holds the researcher's key and *polls*
`research-out` / a scoped board for "done," then self-triggers. The untrusted
researcher then holds **no credential to the coder at all** — same
semi-autonomy, strictly smaller blast radius.

### Deterministic-gate variant (no LLM in the trust path)

`smart` puts an auxiliary LLM in the decision path — it auto-approves what
it judges low-risk. If you'd rather the gate be **deterministic** — the
allowlist is the *only* thing you rely on to auto-run, and everything else
prompts — make the allowlist the authoritative, reviewed contract:

```nix
# Deterministic: the allowlist IS the policy. Review each entry with
# `hermes approvals test <cmd>` (dry-run the verdict, never executes).
settings.approvals.mode = "smart";   # gate stays ON (off = yolo, never here)
settings.command_allowlist = [
  # read-only inspection
  "git status" "git diff" "git log" "git show" "ls" "cat" "grep" "find"
  # reversible repo work (branch-local only)
  "git add" "git commit" "git checkout" "git branch" "git stash"
  # test runners
  "pytest" "cargo test" "npm test" "make test"
];
# Everything NOT above → prompt (or deny if destructive-class). The list is
# exhaustive for the reversible set, so the LLM only ever sees the dangerous
# tail — you are not relying on its judgment to bless your normal workflow.
```

**Honest caveat on the modes.** Hermes ships `smart` and `off`/`yolo` as
global modes — there is no separate "strict" global flag. The deterministic
posture is therefore a *discipline of the allowlist*, not a setting:
enumerate every reversible command you want unattended, and let the gate
prompt/deny the rest. If you need a hard "nothing but the allowlist runs,
period," that is the **jail's** job (Layer 1) — pair the tight allowlist
with a closure/bind set that makes the dangerous commands physically
impossible, and the LLM's judgment becomes moot.

| | Smart gate | Deterministic gate |
| --- | --- | --- |
| Auto-run decision | aux LLM **+** allowlist | allowlist only |
| Unknown command | LLM judges (approve/deny/prompt) | prompts |
| What you trust | the aux model's judgment | your reviewed list |
| Friction | low | higher (more prompts) |
| Best when | you trust the aux model | you want a reviewable contract |

Both are the same `ai.hermes` profile shape — only the `command_allowlist`
breadth and how much you lean on `smart` differ. Pick per compartment.

## Phases (mirroring the installer's choices)

**Phase 1 — the core jail + compartments (this aspect).** Declare
profiles, run the launchers, configure models in the rendered
`config.yaml` (or point at local models:
`model.base_url = "http://127.0.0.1:8731/v1"` — gufo/halogen
OpenAI-compatible endpoints — or OpenRouter; keys via `env`/secrets,
never in Nix store values).

**Phase 2 — the gateway as a systemd user service.** Run a compartment's
gateway under Home Manager's `systemd.user.services` with lingering:
survives logout, restarts on failure, Telegram/Discord/Slack in.

**Phase 3 — memory providers.** [MemPalace](https://github.com/mempalace/mempalace)
(MIT, local, ChromaDB-backed) ships as an MCP server, so one palace
serves both harnesses: Hermes via its `mcpServers` config, dsh via
`dsh-mcp-client`. Note the security caveat: a shared memory provider is a
channel between compartments — treat cross-compartment memory as a
handoff that needs the same human gate as files.

**TTS — deliberately out of scope.** Audio stories (sci-fi narrations,
YouTube content) belong in **ComfyUI workflows** (ACE-Step and friends —
see `ai.ace-step`), not in a real-time agent TTS engine. If a real TTS
need ever emerges, the declared path is preserved here for reuse:
neutts 1.4.1 (PyPI) + neucodec as vendored `buildPythonPackage`
expressions riding nixpkgs' `torch`/`torchaudio`/`transformers`/
`librosa`/`soundfile`/`phonemizer` — hash-pinned, store-built. Do NOT
pip-install into the mutable layer for configuration; that layer is for
experience only.

## Provenance

- Agent: [NousResearch/hermes-agent](https://github.com/NousResearch/hermes-agent)
  (MIT), packaged via [numtide/llm-agents.nix](https://github.com/numtide/llm-agents.nix)
  `packages/hermes-agent` — from the deniac `llm-agents-hermes` pin, which is
  its own input and no longer shared with dsh. To bump hermes alone:
  `nix flake lock --update-input llm-agents-hermes`.
- bwrap jail pattern: informed by [andersonjoseph/jailed-agents](https://github.com/andersonjoseph/jailed-agents)
  (community-first survey) and prior jail experiments; the wrapper is
  hand-rolled because the current upstream API is too minimal for the
  compartment model.
- munix: [Clan munix](https://git.clan.lol/clan/munix) (muvm /
  libkrun), consumed as a consumer-provided package (`munixPackage`),
  not pinned in deniac.

## Tests

`nix run nixpkgs#nix-unit -- --flake .#.tests.ai-hermes --impure` —
4 tests: namespace export (homeManager-class-only shape); **bwrap
default-deny** (real home not bound, profile-home `HOME`, declared binds
present, `-p <name>` baked in); **munix posture** (`--no-network`,
closure + virtiofs binds); **declared config** renders `mcp_servers` +
settings. The pure jail/config logic lives in `lib/hermes-jail.nix`
(outside `modules/` so import-tree won't load it as an aspect) and is
unit-tested directly.
