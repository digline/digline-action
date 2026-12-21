# digline-action

[digline](https://digline.dev/) catches LLM quality regressions in your
repository: it runs your cases against your model and compares the result with
a baseline you reviewed and committed. This is its GitHub Action. It holds this
branch's output against that baseline and puts the comparison on the pull
request.

What this README describes holds from `v1.25.0`, and `@v1` points there.

```yaml
name: digline
on: [pull_request]

permissions:
  contents: read
  pull-requests: write     # only if you want the comment

jobs:
  gate:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v5
      - uses: digline/digline-action@v1
        with:
          suite: eval/suite.py
        env:
          ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
```

Upgrading from before v1.25.0: the default image is now digline 1.11.0,
which reads only schema 27. At v1.24.4 @v1 ran digline 1.10.1, and a store
that image wrote is at schema 26, which 1.11.0 and later do not read. The action then refuses with
exit 64 rather than pay for a run it cannot compare, and digline's message
in the job log names the schema it found and what to do. The same applies
to any older default image. Run `digline migrate` to bring the store up to
date, or pin the earlier image with the `image` input.

The example uses `@v1`, which moves with fixes. The Marketplace's copy button
pins the exact tag, `@v1.25.0`. Pinning an exact tag or a commit SHA is a
legitimate supply-chain choice, and it is a choice: a workflow that makes it
does not receive the fixes.

As written this **calls your provider and spends money**, because `run: true` is
the default. To compare a run an earlier step already produced, set
`run: false` — see [Splitting the spend from the gate](#splitting-the-spend-from-the-gate).

It runs digline's image with `docker run`, so it needs **a Linux runner with
Docker**; `ubuntu-latest` has both. GitHub's macOS runners have no Docker at
all. Its Windows runners have Docker, but set up for Windows containers, and
digline's image is a Linux one.

That runs the suite, compares the result against
`.digline/<tenant>/baselines/<suite>.json` — the baseline you committed — and
fails the job if anything got worse, if a canary moved, or if the judge
contradicted a person about a reviewed answer.

*Baseline*, *suite*, *tenant* and *env* are digline's words: the
[guide](https://digline.dev/product/guide/#1-a-baseline-is-a-photograph)
explains the baseline — the *reference* the comment compares against — and the
suite; the [API reference](https://digline.dev/product/api/#suite) explains
tenant and env. A *suspended* case is one taken out of judgement with a stated
reason: [trigger three](https://digline.dev/product/guide/#trigger-three-a-case-stopped-being-judged).

When digline stops the job, it comments. On a regression:

> ### digline — `eval/suite.py`
>
> **digline stopped this job.** The reason is below.
>
> ```
> 1 check got worse compared with the reference. Every case could be judged.
> 1 case is suspended. The suite is unchanged from the reference.
>
>   temperature 0.3 → 0.7
>
> how-do-i-return · llm_rubric · dropped from 0.910000 to 0.640000, below its
> threshold of 0.700000, and beyond the 0.880000–0.950000 this check measured
> across 5 samples
> ```

The `0.880000–0.950000` in the last line is the check's **noise floor**: how far
it moved on its own, across the baseline's own samples. It is how digline tells
a regression from a judge that answered differently twice —
[how it is measured](https://digline.dev/product/guide/#the-second-control-what-the-check-measured-about-itself).

The block is `digline compare`'s own output, verbatim. It is not reassembled
here into a table: the sentence a reviewer reads on the pull request is the
sentence the HTML report shows and the sentence the CLI prints, because two
renderings of one comparison drift apart the day either of them moves.

## The exit codes are the contract

| | |
|---|---|
| `0` | nothing got worse — the job passes |
| `1` | digline stopped the job — the job fails, and it comments. The reason is in the comment and in `headline`: a check got worse, a canary moved, or the judge contradicted a person about a reviewed answer. Where `digline run` is what ended with `1`, nothing was compared: the comment says that, and the reason is in the job log |
| `2` | the run could not be judged — the job fails, and it comments. Nothing downstream of it is meaningful, including any conclusion from the green checks beside it |
| `64` | digline refused the request you made: a suite that could not be loaded, a tenant that does not match. Not a verdict on the suite |
| `70` | digline failed in a way nobody anticipated, and printed the traceback to the job log. Not a refusal, and not a verdict on the suite |
| `255` | not digline's: the action could not run digline, and the code of what failed is one of the five above, or there is none. `exit-code` is empty. Not a verdict on the suite |

`0` and `1` are the verdict; `2`, `64` and `70` are digline's codes that are not
one. The action does not translate any of them into a pass or a fail of its
own: it exits with digline's code, whether `digline run` or `digline compare`
gave it, so a later step can tell `1` from `2` and act on the difference.
Where both give a verdict or a `2`, it exits with the stronger of the two: a
regression beats a run that judged nothing, and a run that judged nothing
beats a clean comparison. So the action never reports green where either of
the two was not. It never puts a `1` where neither gave one.

A code digline does not have is not digline's, and the action does not report
it as one. If the image cannot be pulled, docker exits `125` before digline
starts: the action fails with that code, the annotation says *digline-action
failed; not a digline exit code*, and the `exit-code` output is empty.

The action exits with the failing code only when that code cannot be mistaken
for digline's. When what failed returned `0`, `1`, `2`, `64` or `70`, or
returned nothing the action could record, the action exits `255` instead. A
shell that stopped on its own `1`, for example, would otherwise read as
digline's verdict. An exit code must never be readable as a verdict when
nothing was judged. `exit-code` stays empty in this case as well.

What digline and your suite print goes to the job log as text: the action
suspends workflow commands around it, so a line that starts with `::` is shown
and not acted on. That holds for the ones a suite prints on purpose as well, an
`::add-mask::` or an `::error::` of its own. Register a mask in a step before
this one.

The outputs are readable **even when the gate fails**, which is the case that
matters — the action records the verdict and then carries it, in that order, and
its own CI asserts this against a red fixture:

```yaml
      - uses: digline/digline-action@v1
        id: gate
        continue-on-error: true          # so the job can decide for itself
        with:
          suite: eval/suite.py

      - if: always()
        env:
          # Through `env:`, never interpolated into the script body. From
          # digline 0.32.1 the headline is digline's own fixed vocabulary and
          # counts, so nothing in it is injectable: from that release standard
          # output carries digline alone, and what your suite prints goes to
          # stderr. The guarantee is the core's, which this action cannot give
          # by itself, so an image built from an older digline does not have
          # it. And this is the line people copy for other values, where
          # `${{ }}` inside a `run:` is how a workflow gets a shell injection.
          HEADLINE: ${{ steps.gate.outputs.headline }}
          CODE: ${{ steps.gate.outputs.exit-code }}
        run: |
          echo "$HEADLINE"
          case "$CODE" in
            0) echo "proceed" ;;
            1) echo "digline stopped this job: the headline says why"; exit 1 ;;
            2) echo "could not be judged — nothing downstream is meaningful"; exit 1 ;;
            *) echo "no verdict (exit-code '$CODE'): see the headline"; exit 1 ;;
          esac
```

Without `continue-on-error` the job simply stops at the action, which is the
right default and needs none of this.

## Inputs

| | | |
|---|---|---|
| `suite` | **required** | `path/to/suite.py[:attribute]` or `path/to/suite.toml`, from the repository root |
| `root` | `.` | the directory holding `.digline/` — the CLI's `--root` |
| `tenant` | | verify the suite's tenant. Verifies, never overrides: a CI job states what it believes it is running and is told when it is wrong |
| `env` | | verify the suite's environment, the same way |
| `image` | `ghcr.io/digline/digline:1.11.0` | see below |
| `run` | `true` | produce a run before comparing. **This calls your provider and spends money.** `false` compares the run a previous step already produced |
| `comment` | `true` | post the comparison on the pull request. Needs `pull-requests: write` |
| `comment-on-success` | `false` | comment when nothing got worse, too |
| `forward-env` | the three first-party plugins' variables | which environment variables to pass into the container, **by name** |
| `github-token` | `${{ github.token }}` | the token the comment is posted with |

Outputs: `exit-code`, `headline` (the one-sentence verdict), `run-key`, and
`report` (the path to the compare output, verbatim, if you want to attach it as
an artifact). All four are set whether the gate passes or fails, on every path,
a failed `digline run` included. Where there is nothing to put in one, it is
set and empty, and the empty value means something:

- `exit-code` is empty only when digline gave no code, because the action
  itself failed;
- `run-key` is empty only where `digline run` printed no key. A run that judged
  nothing was written and printed its key, and that key is reported;
- the `report` file exists and is empty when nothing was compared;
- `headline` is the comparison's first line that is not blank when digline
  compared, and
  otherwise a sentence from the action naming the code. What keeps your
  suite's output out of it is two promises, made by two different pieces, and
  neither is enough alone. The action promises never to republish digline's
  stderr, which can quote your suite; that stays in the job log. digline, from
  0.32.1, guarantees that its standard output carries digline alone, so what
  your suite prints goes to stderr and not into the first line. An image built
  from an older digline keeps the first promise and not the second.

`suite`, `root`, `tenant` and `env` are the CLI's own flag names and mean exactly
what they mean there.

### Why `comment-on-success` is off

A comment on every green pull request is what teaches a reviewer to scroll past
digline's comments, and by the time one matters they have learned to. The green
check mark already carries that news. An exit `1` and an unjudged run always
comment, whatever this is set to.

### The comment's limits

The action edits its earlier comment instead of adding one per push, and finds
it by a marker built from `suite` alone. That has three consequences, open as
[#5](https://github.com/digline/digline-action/issues/5) with no fix planned:

- `root`, `tenant` and `env` do not enter the marker. Two invocations on one
  pull request with the same `suite` overwrite each other's comment, across
  jobs and workflows, and the pull request shows whichever wrote last.
- The marker normalises the path, so distinct suites collide:
  `eval/suite.py:smoke` and `eval/suite.py-smoke` get one comment.
- The comment it edits is the last one on the pull request that starts with the
  marker, **whoever wrote it**. When that is somebody else's, the default token
  is refused the edit, the step warns *the comment was not posted*, and the
  job's result is still digline's code.

And one that follows from a default. With `comment-on-success: false`, the
default, a comment is never brought back to green: a suite that gets worse
comments *digline stopped this job*, and when a later push fixes it the check turns
green while that comment stays, saying what is no longer true.
`comment-on-success: true` keeps it current, at the cost of a comment on every
green pull request — the cost [above](#why-comment-on-success-is-off) is why it
is off.

## The escape hatch: your own image

The default image is `ghcr.io/digline/digline`, which contains the CLI and the
three provider plugins and — deliberately — **nothing else**. No dynamic
installs at runtime, ever: an image that sometimes pip-installs what a suite
turns out to need is an image whose contents nobody can state, and a gate whose
contents nobody can state is not a gate.

That is fine for a `suite.toml`, and for a `suite.py` that imports nothing but
digline. It is **not** fine for the common case, because `digline compare` loads
your suite and your suite imports your application:

```python
import app                    # <- this has to exist inside the image
from digline.run import Suite
```

So derive the image once:

```dockerfile
FROM ghcr.io/digline/digline:1.11.0
COPY requirements.txt /tmp/
RUN pip install --no-cache-dir -r /tmp/requirements.txt
```

and point the action at it:

```yaml
      - uses: digline/digline-action@v1
        with:
          suite: eval/suite.py
          image: ghcr.io/acme/digline-with-our-app:1.11.0
```

The default tag names a **digline** release, not this action's version: `@v1` is
this action's line and digline is on its own, so `@v1` alone does not tell you
which digline you get — the `image` default does, and CI checks it against the
newest digline on PyPI so it cannot quietly fall behind. Pin your derivation to
that same digline version and they stay in step.

Use an image built from digline 0.32.1 or later. An older one still runs, but
what the suite prints can appear in the headline and the comment.

## Keys

Set them as `env:` on the step. The action forwards each name in `forward-env`
that is actually set — **by name**, as `docker run --env NAME`, so no value ever
appears in a command line where a log could show it.

```yaml
        env:
          OPENAI_API_KEY: ${{ secrets.OPENAI_API_KEY }}
          AWS_REGION: eu-west-1
```

For a provider that is not one of the three, add its variable:

```yaml
        with:
          forward-env: "OPENAI_API_KEY MISTRAL_API_KEY"
```

`forward-env` replaces the default list, so it names every variable the run
still needs, the default ones included.

Nothing is baked into an image and nothing is written to disk.

### On Bedrock

The default image carries `digline-bedrock`, and the default `forward-env`
already names the AWS variables. So the keys, as repository secrets, and the
region go on the step:

```yaml
      - uses: digline/digline-action@v1
        with:
          suite: eval/suite.toml
        env:
          AWS_ACCESS_KEY_ID: ${{ secrets.AWS_ACCESS_KEY_ID }}
          AWS_SECRET_ACCESS_KEY: ${{ secrets.AWS_SECRET_ACCESS_KEY }}
          AWS_REGION: eu-central-1
```

Temporary credentials add `AWS_SESSION_TOKEN`, which the default list also
names. **A profile does not reach the run**: the container mounts the
workspace alone, with `HOME=/tmp`, so there is no `~/.aws` inside it, and
`AWS_PROFILE` would name a file that is not there. The credentials have to be
the variables themselves. The region is what the price list is chosen by, as
it is on your machine.

What the action passed for that step, measured on 2026-11-12 with the gate
step taken from `action.yml` and a stand-in for `docker`, not on a runner: the
log said `forwarding AWS_ACCESS_KEY_ID`, `forwarding AWS_SECRET_ACCESS_KEY` and
`forwarding AWS_REGION`, `docker run` got `--env AWS_ACCESS_KEY_ID --env
AWS_SECRET_ACCESS_KEY --env AWS_REGION` and no value, and neither key appeared
anywhere in the log. A name that is not set is not forwarded, and one that is
not in `forward-env`, `AWS_PROFILE` in the default, is not either.

## Splitting the spend from the gate

`run: false` compares a run somebody else produced, which is the shape to reach
for when you want the two costs separate in the log — or when a matrix of jobs
should gate on one run rather than each buying its own:

`--user` is not optional here either: without it the run writes `.digline/`
as root and every later step that touches it fails.

```yaml
      - run: |
          docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/work" \
            ghcr.io/digline/digline:1.11.0 run --suite eval/suite.py
      - uses: digline/digline-action@v1
        with:
          suite: eval/suite.py
          run: false
```

## What it will not do

**It does not promote.** There is no input that makes this run the new baseline.
A baseline is an *approved reference*, and the approval is a person's: it is
what a reviewer signed, what ships in the pull request, and what a customer is
shown. `promote` writes into `.digline/<tenant>/baselines/`, which is committed,
so anything landing there arrives in somebody's diff and must arrive because
they put it there. A job that promoted before it compared would be comparing a
run with itself and passing by construction.

**It sends nothing anywhere.** The container talks to the provider your suite
configured and to nothing else. Everything it writes lands in `.digline/` inside
your checkout, owned by the user who owns that checkout — the action passes
`--user "$(id -u):$(id -g)"` for exactly that, and warns you in the log if the
files come back owned by somebody else.

## The trust model, and the one way to get it badly wrong

**This action runs code from the checkout.** `digline compare` loads your
suite, and a `suite.py` is Python: it imports your application and runs at
collection. That is the design — a suite is code and says so — and it decides
how this action may be triggered.

**Use `pull_request`.** A pull request from a fork then runs with a read-only
`GITHUB_TOKEN` and **no access to your secrets**, which is what makes it safe to
execute a contributor's suite at all. On such a run the comment step still
tries: it looks for its earlier comment and then edits or posts one, the
read-only token refuses the write, and the step logs a warning, *the comment
was not posted*, and exits 0. The job's result is still digline's code. No
comment on a fork's pull request is correct rather than a limitation.

> **Never `pull_request_target` with a checkout of the pull request's head.**
> That combination gives a fork's code your secrets — your provider API keys —
> and this action would be the thing that runs it. It is the classic
> "pwn request", and an evaluation gate is an unusually attractive place for
> it because the secrets in reach are exactly the ones worth stealing.
>
> ```yaml
> # DO NOT DO THIS
> on: pull_request_target
> jobs:
>   gate:
>     steps:
>       - uses: actions/checkout@v5
>         with:
>           ref: ${{ github.event.pull_request.head.sha }}   # fork's code…
>       - uses: digline/digline-action@v1                    # …with your keys
> ```

**A fork can edit the workflow.** Under `pull_request`, the workflow that runs
is the one on the fork's branch, so a contributor can point `image:` at any
registry they like. What that image gets is the public checkout, a read-only
token and no secrets — the ordinary fork-PR bargain, unchanged by this action.
If that is not a bargain you want, gate the job on a label or require approval
for first-time contributors; GitHub's "Require approval for all external
contributors" setting is the blunt version.

**The inputs are yours, not a contributor's.** `suite`, `root`, `tenant`, `env`
and `image` reach the container as argv, each as exactly one element — an
adversarial pass fed them spaces, quotes, `$()`, backticks, `;` and appended
`--privileged`, and every one arrived as a single inert string. But they come
from your workflow file, and a workflow file that a fork can edit is a workflow
file a fork controls; the paragraph above is the part that matters.

## Requirements

A Linux runner with Docker — `ubuntu-latest` has both. The comment step uses
`gh`, which is pre-installed on GitHub-hosted runners.

## The rest

- [digline.dev](https://digline.dev/) — what it is and why
- [The official image](https://digline.dev/product/docker/) — what it contains,
  its tags, and how to derive it
- [`pytest-digline`](https://digline.dev/product/pytest/) — the same gate as rows
  in pytest's own report, for a repository that already runs one
- [github.com/digline/digline](https://github.com/digline/digline) — the engine

Apache-2.0, like digline itself.
