# The code-review sandbox

Optional. A node needs it only to judge stake claims (code classes 133 and 134, or class 5555 with
code review on); text-mode requests never use it. [Design](../../../docs/development/stake-attestation-design.md) §9.1, §16.

## What it installs

```bash
<install>/code-review-sandbox.sh enable          # or answer yes when install.sh or upgrade-arbiter.sh offers it
```

| What | Where |
|---|---|
| gVisor, the release `@verdikta/common` pins, SHA-512 checked | `/opt/gvisor/<release>/runsc` |
| A disk image, 40 GB by default (`--disk-gb`, at least 12), allocated up front | `/var/lib/verdikta-code-runner.img`, mounted at `/var/lib/verdikta-code-runner` |
| Its own Docker daemon and containerd: units `verdikta-code-runner-disk`, `-containerd`, `-docker`, on at boot | `/etc/verdikta-code-runner/`, socket `/run/verdikta-code-runner/docker.sock` |
| The code runner, on `127.0.0.1:8090` with a token; started and stopped with the arbiter | `<install>/code-runner/` (`.env`, `logs/`) and `<install>/code-runner-state/` (token, pass, lock) |
| The pinned Foundry base and Semgrep images, on its daemon | the disk |
| `CODE_REVIEW_*`, `CODE_RUNNER_*` and `NETWORK_CHAIN_ID` | `<install>/external-adapter/.env` |

It needs root or passwordless sudo, the free disk (the image plus 10 GB left over), and about +2 vCPU and
+4 GB of RAM while judging, on a host that meets the [host requirements](#host-requirements). It installs
no package: if something is missing, it says what.

## Host requirements

- **x86-64.** The class's images are `linux/amd64`.
- **Dedicated vCPUs, 4 or more**, not shared or burstable.
- **16 GB of RAM; 12 GB is the least that works.** The runner admits a run only while the host's available
  memory covers it and a 1,280 MiB reserve (Chainlink 512, Postgres 256, the AI Node 512). One sandbox is the
  class's 4,096 MiB and a claim with a fix patch holds two, so 9,472 MiB must be available with the arbiter
  running (5,376 MiB for a claim without one). On an 8 GB host every claim with a fix patch abstains.
- **An SSD**, with 60 GB free before the install (the 40 GB disk image, the 10 GB it leaves free, the arbiter).
- **Ubuntu 20.04 or newer (22.04 or 24.04 for a new server). Ubuntu is the only system this is proven on.**
  On Debian the installer is known to stop at its Docker step: it adds Docker's Ubuntu package repository,
  which has no Debian release, and the package index update fails (reproduced on Debian 13, 2026-12-28). The
  host check says `FAIL` for a Debian host without Docker, `UNPROVEN` for Debian with Docker already there
  or an older Ubuntu (nobody has run a code-review node on either), and `FAIL` without apt.
- **`bzip2`, which a minimal server image does not have.** The sandbox's set-up unpacks gVisor with it and
  installs no package itself (apt can restart Docker). On a fresh host the installer adds it with Docker's
  own prerequisites. On a host where Docker already runs, install it first, at a quiet moment:
  `sudo apt-get install -y bzip2`. Of the other tools the set-up uses (`ip`, `curl`, `tar`, `sha512sum`,
  `fallocate`, `mkfs.ext4`, `mount`, `umount`, `mountpoint`, `findmnt`, `df`), Ubuntu's own minimal images
  of 22.04 and 24.04 have every one; the host check names any that is missing, with its package.

**Check the host before you install anything:**

```bash
curl -fsSLO https://raw.githubusercontent.com/verdikta/verdikta-arbiter/beacon/installer/util/host-check.sh
sudo bash host-check.sh          # --json for a tool; an installed node has it as <install>/host-check.sh
```

It reads the facts above and runs two speed checks, five times each: the quick check below, and the time one
process takes to wake another on a second vCPU, which is what a gVisor sandbox does on nearly every system
call of the code inside it. It installs nothing and removes the temporary directory it works in; with no
gVisor on the host yet it downloads the pinned release there (and unpacks it with python3 where there is no
`bzip2`). It ends in one verdict (exit 0, 2, 1):

| Verdict | Quick check | Hand-over on two vCPUs | Meaning |
|---|---|---|---|
| `PASS` | 0.5 s or less, and steady | 60 us or less | At or under the hosts that are not short of speed (hand-over 11 to 54 us on five of them; on the one that judges real claims, 0.5 s and 43 us, a claim's run takes 64 to 92 s) |
| `UNPROVEN` | between | between | Nobody has measured a host here. Or a check could not run |
| `FAIL` | 1.0 s or more | 125 us or more | At or beyond the host that timed out on real claims (1.0 to 2.3 s, 125 to 450 us; 187 to 220 s a run), or a requirement above is not met |

The conformance self-test that `enable` runs is the gate for the runner: a host that fails it cannot judge
claims, whatever its figures. **A host that passes it can still be too slow.** The self-test measures against
the class's 360 s cap, and a listing may ask for the 180 s floor (`CLASS_TIME_FLOORS.runSeconds`): the host
in the table's last row passed `enable` and then timed out on every claim of a floor listing (2026-12-22).
So the self-test also says how long the canary's claim run took, and calls it `SLOW` above half the floor
(90 s): a real repository's run takes longer than the canary's. `node <install>/code-review-check.js timings
--install-dir <install>` reads the last one again. `SLOW` fails nothing; it is the figure to look at before
the node registers on a code class.

**Why a host fails.** Before any claim, the runner prepares the sandbox inside gVisor. Part of that is
two walks over many small files: the runner's own tool directories (`integrity.requireImmutableTools`,
the step `prepare:tools`), then the work tree and the image's other watched paths (the reference
`watch`, steps `integrity:reference:*`). Every file costs gVisor system calls, and on a slow or shared CPU those add up. The listing
check times the whole preparation and refuses the listing as `LISTING_TOO_HEAVY` when 3 × the
preparation + 2 s is above the class's 360 s run (`minimumRunSeconds` in `code-runner/src/listing.js`;
the 360 s is `CLASS_HARD_LIMITS.runSeconds` in `@verdikta/common`). So a preparation over about 119 s
fails on its own, and one close to that leaves too little time for the build and the suite, which the
check refuses the same way. The self-test's canary goes through this check, so a slow host fails
`enable` with:

```
preparing the sandbox took N s; 3x that alone is above the class's 360 s run
```

or with a `step_timeout` in a step of the preparation, such as `prepare:tools`. `enable` then prints a
line pointing to this section.

**A quick check (optional).** It times 3,000 small file writes in a gVisor sandbox. gVisor is installed
first thing in `enable` and stays after a failed one (`ls /opt/gvisor` shows the release). Run it a few
times:

```bash
sudo /opt/gvisor/<release>/runsc --platform=systrap --network=none do /bin/bash -c \
  'd=$(mktemp -d); time (for i in $(seq 3000); do echo x > "$d/$i"; done); rm -rf "$d"'
```

On the hosts that passed, `real` was about 1 s or less, and the repeats stayed close to each other.
Several seconds, or repeats that swing widely, point to a slow or shared CPU. The self-test still decides.

**What has been measured.** Only a few hosts so far, so take these as a hint, not a benchmark:

| Host | Preparation | Quick check | Self-test |
|---|---|---|---|
| A dedicated 4-vCPU CI VM | not recorded | about 0.2 s (CI logs it each run) | passes |
| A shared-CPU 4-vCPU VPS | 186 s | 1.9 to 11 s | fails |
| An 8-vCPU VPS, on the same kernel (5.4) as the one that failed | not recorded | about 0.5 s | passes |
| A 6-vCPU, 12 GB VPS (the host that timed out on claims) | not recorded (a claim's whole run: 187 to 220 s) | 0.6 to 2.3 s, median 1.2 to 1.5 s | passes, and its claims on a 180 s listing time out |

## Provider keys

The sandbox runs the claim; the AI Node's jurors judge it, with the node's provider keys. Every juror of
a panel is required, so a juror the node cannot reach makes it abstain on every claim. The code-standard
panels (`CODE_STANDARD_PANEL` and `CODE_STANDARD_DISPUTE_PANEL` in `@verdikta/common`) from 1.9.0-attest.4
are the owner's Q63 panels (2026-11-09; [design](../../../docs/development/stake-attestation-design.md) §10.4):

| Panel | Jurors | Route |
|---|---|---|
| Evaluation (listing archive) | `google/gemini-4-argon`, `gpt-6-luna` | Gemini: OpenRouter only. Luna: `OPENAI_API_KEY`, else OpenRouter |
| Dispute (dispute archive) | `claude-opus-5-5`, `google/gemini-4-argon` | Opus: `ANTHROPIC_API_KEY`, else OpenRouter. Gemini: OpenRouter only |

**A code-class operator needs `OPENROUTER_API_KEY`, on an OpenRouter account that serves
`google/gemini-4-argon`.** The AI Node has no Google class: OpenRouter is Gemini's only route. Without
the key every claim abstains, and the AI Node logs `[OpenRouter] OPENROUTER_API_KEY not configured`. Luna and
Opus go to their own APIs when the key is set and to OpenRouter otherwise (as `openai/gpt-6-luna` and
`anthropic/claude-opus-5.5`), with the same effort, output limit and sampling settings on either route.
On attest.3 the panels are Sonnet 5.5 + DeepSeek V4 Pro and Sonnet 5.5 + GPT-6 Sol, and DeepSeek needs the
OpenRouter key as well.

`arbiter-doctor.sh` checks this with no model call (`ai.code_jurors`, on a node with the sandbox, a code
class or code review on). For each juror of the panels the installed common names, it looks for a native key
or the OpenRouter route the AI Node's gateway would use. It reads the AI Node's env files as Next does
(`.env.local`, and `.env` and the mode's own files when present) and the panels, and nothing else. It can see that a key is set, not what the account allows: an OpenRouter account whose provider
or data-policy settings leave Google's models out, or which has no credit, still fails at the first claim.

Put provider keys in `<install>/installer/.api_keys`. Every upgrade writes them from there into
`ai-node/.env.local`. A key that is set only in `.env.local` is kept, and the upgrade warns
`<KEY> is set in ai-node/.env.local but not in installer/.api_keys. Kept.` until the key is added to
`.api_keys`. Releases before this change cleared such a key.

## What it leaves alone

The arbiter's Docker: it never restarts or reloads `docker.service` or `containerd.service`, never
reads or writes `/etc/docker`, and never touches `cl-postgres` or `chainlink`. Its daemon adds no iptables
rules, so `arbiter-firewall.sh` and Docker's own rules are unaffected. It adds one host interface, `vcr0`,
a bridge with a link-local address and nothing attached. It cannot see the arbiter's containers or images,
and the arbiter's Docker cannot see its. Pulls and scratch can fill only its disk.

`disable` and `enable` restart the External Adapter, only if its settings changed. That is the one
arbiter process they touch.

## The conformance self-test

`enable` warms the images and runs a fixed canary listing and claim through the real runner under
gVisor, then compares the report's hash with the one `@verdikta/common` publishes. It takes a few
minutes, port 5987 on loopback, and needs `ghcr.io` and `binaries.soliditylang.org`. A pass is kept
in `code-runner-state/conformance.json` and holds for that runner, gVisor and common release.

The runner holds itself to it: with no pass for its version, gVisor, common release and its own source, its
`/health` is 503 and claims abstain. A new pass counts with no restart. Nothing else on the node notices: text
requests never call the runner. `register-oracle.sh` refuses a code class, or 5555 with code review on, without a pass. It also refuses one job on both 133 and 134, which would make
it eligible for both price tiers: `VA_REGISTER_JOB_IDS` names the jobs of a registration, so each
class gets its own.

## Afterwards

| Command | |
|---|---|
| `code-review-sandbox.sh status` | 0 ready, 1 not installed, 2 installed and not ready, 4 this host cannot |
| `code-review-sandbox.sh self-test` | Run the canary again |
| `code-review-sandbox.sh warm` | Pull the pinned images again |
| `code-review-sandbox.sh disable` | Off; the disk image stays |
| `code-review-sandbox.sh disable --purge` | Off, and the disk image is freed. gVisor stays: another sandbox may share it |

The runner's Docker daemon leaves mounts in its exec root, `/run/verdikta-code-runner/exec`, when it stops.
A first enable that fails, and `disable`, unmount everything there once that daemon and its containerd have
stopped, and nothing outside it (never `/run/docker`, the arbiter's). Anything that stays is named, and
`disable` then exits 1. On a host where an earlier release left them, `disable` removes them.

`arbiter-doctor.sh` reports `svc.code_runner`, `sandbox.runsc`, `sandbox.disk`, `sandbox.conformance`,
`sandbox.trust`, `sandbox.registry` and `ai.code_jurors` ([Provider keys](#provider-keys)). `upgrade-arbiter.sh` holds the runner's maintenance lock while
it runs and refreshes the sandbox when a new release has no pass yet. If a refresh fails, claims abstain, the
arbiter keeps serving text requests, and the upgrade exits 3 saying what to run. Its post-upgrade health check
runs before the lock goes, so there `svc.code_runner` is INFO when the upgrade's own lock (its pid, which it
exports as `CODE_REVIEW_LOCK_PARENT`, in the file the runner reads) is the runner's only reason to refuse a
claim. Any other lock, a runner whose `.env` points at another lock file, or any other reason is still a FAIL.

A disk image is never resized. For another size: `disable --purge`, then `enable --disk-gb N`.

**The disk image and `sandbox.disk`.** The image is allocated in full when it is made and again at every
start of its unit, so that the sandbox's writes cannot be what fills the filesystem the image lies on. A trim
of that mount can give the space back: on a kernel before 5.19 (Ubuntu 22.04 runs 5.15) a loop device punches
a hole for every discard, and nothing the unit sets stops it. The installer runs no trim; a hypervisor's guest
agent, on the provider's schedule, or an `fstrim -a` by hand trims every mounted filesystem. So the doctor does
not judge the allocation figure. It passes while the filesystem beside the image has room for what is missing
with 10 GB to spare, and says how much is unallocated. It warns when that room is not there: free space on
that filesystem, or reserve the image's again with the `fallocate` line the warning gives, knowing that the
next trim can undo it. `df -h /var/lib` and `du -h --apparent-size` against `du -h` of the image show both
figures.

If the lock was left behind (a killed upgrade), `/health` is 503 and the doctor names the file; remove it by hand.
