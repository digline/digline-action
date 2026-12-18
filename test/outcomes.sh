#!/usr/bin/env bash
# Every outcome the gate can record, pinned against the steps that ship.
#
# The `gate`, `comment` and `verdict` steps are extracted from `action.yml`, as
# test/fence.sh does, and run with a stubbed `docker` on PATH that exits with
# whatever code a case asks for. That is the only way to reach 70 on demand:
# digline exits 70 for a failure nobody anticipated, and nothing in a real
# image produces one deterministically. The paths a real image *can* reach, a
# refused `digline run` and an image that cannot be pulled, are also run for
# real in ci.yml.
#
# What is asserted, on each path: digline's code is the one the action exits
# with, never replaced by a 1; the four outputs are written; the kind decides
# the words, so 64 is a refusal, 70 is not, and an action failure is never
# reported as a digline code; and digline's stderr reaches none of the
# outputs or the comment. And what is printed is shown and never acted on: the
# annotations are read from the log as the runner reads it (`commands.py`).
set -euo pipefail
cd "$(dirname "$0")/.."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

python3 - "$work" <<'PY'
import sys, pathlib, yaml
steps = yaml.safe_load(pathlib.Path("action.yml").read_text(encoding="utf-8"))["runs"]["steps"]
for name in ("gate", "comment", "verdict"):
    step = next(s for s in steps if s["id"] == name)
    pathlib.Path(sys.argv[1], f"{name}.sh").write_text(step["run"], encoding="utf-8")
PY

# The log as the runner reads it: one line per command it would act on, decoded,
# as `level|title|message`. It honours `stop-commands`, so a command printed
# inside the marks is not here, and one printed after a resume that is not alone
# on its line is not here either.
cat > "$work/commands.py" <<'PY'
import re, sys

def decode(text, *more):
    for code, char in (*more, ("%0D", "\r"), ("%0A", "\n"), ("%25", "%")):
        text = text.replace(code, char)
    return text

token = None
for line in re.split(r"\r\n|\r|\n", open(sys.argv[1], encoding="utf-8", errors="replace").read()):
    line = line.lstrip()
    if token is not None:
        if line.rstrip() == f"::{token}::":
            token = None
        continue
    found = re.match(r"::([a-z-]+)(?: (.*?))?::(.*)$", line)
    if found is None:
        continue
    name, properties, message = found.groups()
    if name == "stop-commands":
        token = message
        continue
    title = (properties or "").removeprefix("title=")
    print(name, decode(title, ("%3A", ":"), ("%2C", ",")), repr(decode(message))[1:-1], sep="|")
if token is not None:
    print("still stopped||")
PY

# `docker run <flags> <image> <command> ...`: the command is the first argument
# after the image. Every call writes a line to stderr that must never travel.
cat > "$work/bin/docker" <<'STUB'
#!/usr/bin/env bash
seen=""
for a in "$@"; do
  if [ -n "$seen" ]; then command=$a; break; fi
  [ "$a" = "$INPUT_IMAGE" ] && seen=1
done
echo "PAYLOAD-FROM-THE-SUITE" >&2
# What this container was given, for the case that asks whether the token is.
env > "$GITHUB_WORKSPACE/container-env"; printf '%s\n' "$@" >> "$GITHUB_WORKSPACE/container-env"
[ -z "${STUB_STORE:-}" ] || mkdir -p "$GITHUB_WORKSPACE/$INPUT_ROOT/.digline"
[ -z "${STUB_ERR:-}" ] || printf '%s' "$STUB_ERR" >&2
case "$command" in
  run)
    # A 2 is a run that was written and judged nothing: it prints its key too,
    # unless the case says it did not.
    case "${STUB_RUN:-0}" in 0|2) [ -z "${STUB_NO_KEY:-}" ] && echo "${STUB_KEY:-2026-10-08T00-00-00-key}" ;; esac
    exit "${STUB_RUN:-0}" ;;
  compare) printf '%s' "${STUB_OUT:-}"; exit "${STUB_COMPARE:-0}" ;;
esac
STUB
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "pr comment") for a in "$@"; do [ -f "$a" ] && cp "$a" "$GH_BODY"; done ;;
esac
STUB
chmod +x "$work/bin/docker" "$work/bin/gh"

fail() { echo "FAIL [$case]: $*"; exit 1; }

# outcome <case> [-NAME] [VAR=value ...]: runs the three steps the way the
# runner does, and leaves their results in $out (GITHUB_OUTPUT), $log, $body
# and $exited. `-NAME` leaves that input unset.
outcome() {
  case=$1; shift
  rm -rf "$work/case"; mkdir -p "$work/case"
  out="$work/case/output"; log="$work/case/log"; body="$work/case/digline-comment.md"
  : > "$out"
  local inputs=(INPUT_SUITE=eval/suite.py INPUT_ROOT=. INPUT_TENANT= INPUT_ENV=
                INPUT_IMAGE=ghcr.io/digline/digline:test INPUT_RUN=true INPUT_FORWARD_ENV=)
  if [ "${1:-}" != "${1#-}" ]; then
    local drop=${1#-}; shift
    local kept=()
    for i in "${inputs[@]}"; do [ "${i%%=*}" = "$drop" ] || kept+=("$i"); done
    inputs=("${kept[@]}")
  fi
  env -u "${drop:-NOTHING}" PATH="$work/bin:$PATH" GITHUB_OUTPUT="$out" \
    GITHUB_WORKSPACE="$work/case" RUNNER_TEMP="$work/case" "${inputs[@]}" "$@" \
    bash -e "$work/gate.sh" > "$log" 2> "$work/case/stderr" || true
  # One stream, so the marks around what is printed hold for all of it.
  [ ! -s "$work/case/stderr" ] || fail "written apart from the rest of the log: $(cat "$work/case/stderr")"

  # Each output, read the way the runner reads the file: `name=value` or a
  # `name<<DELIM` block, whichever comes first on the line; the last one written
  # under a name holds; and any other line fails the step.
  get() { python3 - "$out" "$1" <<'PY'
import sys
lines = open(sys.argv[1], encoding="utf-8").read().split("\n")
want, i = sys.argv[2], 0
found = None
while i < len(lines):
    line = lines[i]
    block, equals = line.find("<<"), line.find("=")
    if block >= 0 and (equals < 0 or block < equals):
        name, delim = line[:block], line[block + 2:]
        if delim not in lines[i + 1:]:
            sys.exit(f"the block of {name} is never closed")
        j = lines.index(delim, i + 1)
        value = "\n".join(lines[i + 1:j]); i = j
    elif equals >= 0:
        name, value = line[:equals], line[equals + 1:]
    elif line:
        sys.exit(f"the runner refuses the line: {line}")
    else:
        name = value = None
    if name == want:
        found = value
    i += 1
if found is None:
    sys.exit(f"{want} was never written")
print(found)
PY
  }
  notes="$work/case/notes"; python3 "$work/commands.py" "$log" > "$notes"
  code=$(get exit-code) || fail "exit-code was never written"
  headline=$(get headline) || fail "headline was never written"
  key=$(get run-key) || fail "run-key was never written"
  report=$(get report) || fail "report was never written"
  kind=$(get kind); failed=$(get failed)
  [ -f "$report" ] || fail "the report file does not exist"

  env PATH="$work/bin:$PATH" RUNNER_TEMP="$work/case" GH_BODY="$body" GH_TOKEN=x \
    GH_REPO=acme/app PR=7 SUITE=eval/suite.py REPORT="$report" STATUS="$code" \
    KIND="$kind" FAILED="$failed" HEADLINE="$headline" \
    bash -e "$work/comment.sh" >> "$log" 2>&1 || fail "the comment step failed"
  [ -s "$body" ] || fail "no comment was posted"

  set +e
  STATUS="$code" FAILED="$failed" bash -e "$work/verdict.sh"
  exited=$?
  set -e

  if grep -q PAYLOAD "$report" "$body" || case "$headline" in *PAYLOAD*) true ;; *) false ;; esac; then
    fail "digline's stderr reached an output or the comment"
  fi
  echo "ok   $case: exit-code '$code', action exits $exited"
}

# --- 1. digline run fails: its code, not 1 ----------------------------------- #
outcome "run refused" STUB_RUN=64
[ "$code" = 64 ] || fail "exit-code is '$code', not digline's 64"
[ "$exited" = 64 ] || fail "the action exits $exited, not digline's 64"
[ -z "$key" ] || fail "run-key is '$key' for a run that does not exist"
case "$headline" in "digline run exited 64: digline refused the request."*) ;;
  *) fail "headline: $headline" ;; esac
grep -q '^error|digline refused the request (exit 64)|' "$notes" || fail "annotation"
grep -q 'digline refused the request' "$body" || fail "the comment does not say refused"

outcome "run failed unexpectedly" STUB_RUN=70
[ "$code" = 70 ] && [ "$exited" = 70 ] || fail "exit-code '$code', exits $exited, not 70"
grep -q '^error|digline: internal error (exit 70)|' "$notes" || fail "annotation"
! grep -q 'digline refused the request' "$log" "$body" || fail "a 70 is called a refusal"

# A run that judged nothing exits 2 and is written, with its key on stdout
# (digline 0.34.0, ADR 0049 §3). It is compared, so the report says why, and
# the 2 is what the action exits with (#19).
outcome "run judged nothing" STUB_RUN=2 STUB_COMPARE=2 STUB_OUT=$'No case could be judged.\n'
[ "$code" = 2 ] && [ "$exited" = 2 ] || fail "exit-code '$code', exits $exited, not 2"
[ "$key" = 2026-10-08T00-00-00-key ] || fail "run-key is '$key' for a run that was written"
[ "$headline" = "No case could be judged." ] || fail "headline is not the report's: $headline"
grep -q 'No case could be judged.' "$report" || fail "the report is not compare's"
grep -q '^error|digline: the run could not be judged|' "$notes" || fail "annotation"

# The same run, read by a compare that says 0: still a 2, never greener.
outcome "run judged nothing, compare 0" STUB_RUN=2 STUB_COMPARE=0 STUB_OUT=$'Nothing got worse.\n'
[ "$code" = 2 ] && [ "$exited" = 2 ] || fail "exit-code '$code', exits $exited; a run that judged nothing passed"

# The same run, read by a compare that says 1: the 1, because a regression is
# the stronger of the two, as digline's own precedence has it (a moved canary
# or a check that got worse outranks every cause of 2). This is the one branch
# the change that compared this run moved: before it, the action exited 2 here.
outcome "run judged nothing, compare 1" STUB_RUN=2 STUB_COMPARE=1 STUB_OUT=$'1 check got worse.\n'
[ "$code" = 1 ] && [ "$exited" = 1 ] || fail "exit-code '$code', exits $exited; the regression compare found is not the code"
[ "$kind" = verdict ] || fail "kind is '$kind', not the verdict compare gave"
[ "$key" = 2026-10-08T00-00-00-key ] || fail "run-key is '$key' for a run that was written"
grep -q '^error|digline stopped this job (exit 1)|1 check got worse.' "$notes" || fail "annotation"

# A 2 with no key is not that run: it stops where it is, as a 64 or a 70 does.
outcome "run 2 without a key" STUB_RUN=2 STUB_NO_KEY=1
[ "$code" = 2 ] && [ "$exited" = 2 ] || fail "exit-code '$code', exits $exited, not 2"
[ -z "$key" ] || fail "run-key is '$key' for a run that printed none"
case "$headline" in "digline run exited 2: the run could not be judged."*) ;;
  *) fail "headline: $headline" ;; esac

# --- 2. compare's non-verdicts, each by its own name ------------------------- #
outcome "compare 70" STUB_COMPARE=70
[ "$code" = 70 ] && [ "$exited" = 70 ] || fail "exit-code '$code', exits $exited, not 70"
[ "$key" = 2026-10-08T00-00-00-key ] || fail "run-key is '$key'"
grep -q '^error|digline: internal error (exit 70)|' "$notes" || fail "annotation"
! grep -q 'digline refused the request' "$log" "$body" || fail "a 70 is called a refusal"
! grep -q 'schema does not match' "$log" "$body" || fail "a 70 is called a schema mismatch"

# A 64 with nothing on stdout: the headline is this action's sentence, and it
# has to say where to look. The commonest 64 around a digline release is a
# store whose schema does not match the digline reading it, and it goes both
# ways: a store older than the digline wants `digline migrate`, and one newer
# than the digline wants a newer image, which `migrate` cannot give. Only
# digline's message knows which, so the sentence names the mismatch and no
# direction, beside the other usual causes, in words written here: digline's
# own message stays in the job log, and the PAYLOAD check in `outcome` still
# holds.
outcome "compare 64" STUB_COMPARE=64
[ "$code" = 64 ] && [ "$exited" = 64 ] || fail "exit-code '$code', exits $exited, not 64"
case "$headline" in *"schema does not match the digline reading it"*) ;;
  *) fail "the 64 fallback does not name the schema mismatch: $headline" ;; esac
case "$headline" in *older*|*newer*|*migrate*)
  fail "the 64 fallback asserts a direction, which only digline's message knows: $headline" ;; esac
grep -q '^error|digline refused the request (exit 64)|.*schema does not match the digline reading it' "$notes" \
  || fail "the annotation does not name the schema mismatch"
grep -q 'schema does not match the digline reading it' "$body" \
  || fail "the comment does not name the schema mismatch"

outcome "compare 2" STUB_COMPARE=2 STUB_OUT=$'1 case could not be judged.\n'
[ "$code" = 2 ] && [ "$exited" = 2 ] || fail "exit-code '$code', exits $exited, not 2"
[ "$headline" = "1 case could not be judged." ] || fail "headline is not the report's: $headline"
grep -q '^error|digline: the run could not be judged|' "$notes" || fail "annotation"

# --- 2b. a 1 is titled by what it does, and digline's sentence says why ------- #
# A 1 has three causes, and two of them are not a check that got worse. The
# title used to say *Something got worse* over a sentence that began *Nothing
# got worse*. The sentences are digline 1.9.0's own, for a
# canary that went up and for a judge that failed an answer a person said yes to.
stopped() {
  [ "$code" = 1 ] && [ "$exited" = 1 ] || fail "exit-code '$code', exits $exited, not 1"
  [ "$kind" = verdict ] || fail "kind is '$kind', not a verdict"
  ! grep -qi 'something got worse' "$log" "$body" "$out" || fail "a 1 is titled as a worsening"
  grep -qF '**digline stopped this job.**' "$body" || fail "the comment's title"
  # `below` has to be true: the title, then the reason, in that order.
  awk -v why="$1" 'index($0, "digline stopped this job") { titled = 1 }
                   titled && index($0, why) { found = 1 }
                   END { exit !found }' "$body" || fail "the comment does not say why under its title"
  grep -F 'error|digline stopped this job (exit 1)|' "$notes" | grep -qF "$1" || fail "the annotation does not say why"
  case "$headline" in *"$1"*) ;; *) fail "the headline does not say why: $headline" ;; esac
}

outcome "a canary moved" STUB_COMPARE=1 STUB_OUT=$'Nothing got worse compared with the reference. 1 check improved. Every case could be judged. No case is suspended. The suite\'s checks are unchanged from the reference. The model under this alias likely changed: the canary probe moved from 0.750000 to 0.950000.\n'
stopped "the canary probe moved from 0.750000 to 0.950000"

outcome "the judge contradicted a person" STUB_COMPARE=1 STUB_OUT=$'The judge contradicted a person on 1 reviewed answer, and the case fails: said for tone, failed where the person said yes. Nothing got worse compared with the reference. Every case could be judged.\n'
stopped "The judge contradicted a person on 1 reviewed answer"

outcome "a check got worse" STUB_COMPARE=1 STUB_OUT=$'1 check got worse compared with the reference. Every case could be judged.\n'
stopped "1 check got worse compared with the reference"

# A 1 with nothing on stdout: the sentence is this action's, so it names the
# three causes and not one of them, and says where to look.
outcome "a 1 that printed nothing" STUB_COMPARE=1
stopped "a check got worse, a canary moved, or the judge contradicted a person about a reviewed answer"
! grep -q 'The reason is below' "$body" || fail "the comment promises a reason nobody printed"
case "$headline" in "digline compare exited 1: digline stopped this job."*"See the job log.") ;;
  *) fail "headline: $headline" ;; esac
case "$headline" in *"not a verdict"*) fail "a 1 is said not to be a verdict: $headline" ;; esac

# The same with blank lines alone: no text is no reason, and no empty block.
outcome "a 1 that printed blank lines" STUB_COMPARE=1 STUB_OUT=$'\n  \n\n'
stopped "a check got worse, a canary moved, or the judge contradicted a person about a reviewed answer"
! grep -qF '```' "$body" || fail "an empty block is quoted as a comparison"

# A first line that is blank is not a comparison with no reason.
outcome "a 1 whose first line is blank" STUB_COMPARE=1 STUB_OUT=$'\n \n1 check got worse.\nmore\n'
stopped "1 check got worse."
[ "$headline" = "1 check got worse." ] || fail "headline: $headline"
grep -qF '**digline stopped this job.** The reason is below.' "$body" || fail "the comment's title"
! grep -q 'printed no reason' "$log" "$body" "$out" || fail "a reason was printed, and it says none was"

# `digline run` compares nothing, so a 1 from it names none of a comparison's
# causes, whatever it printed.
outcome "run ended with 1" STUB_RUN=1
[ "$code" = 1 ] && [ "$exited" = 1 ] || fail "exit-code '$code', exits $exited, not 1"
[ -z "$key" ] || fail "run-key is '$key' for a run that gave none"
for where in "$notes" "$body" "$out"; do
  grep -q 'digline run exited 1: the run stopped before the comparison, so nothing was compared' "$where" \
    || fail "it does not say nothing was compared: $where"
  grep -q 'The reason is in the job log' "$where" || fail "it does not say where to look: $where"
  ! grep -q 'canary\|got worse\|contradicted\|reason is below' "$where" || fail "it names a comparison's causes: $where"
done

# --- 2c. what is shown is text, and is shown as it was written ---------------- #
# The annotation is decoded by the runner, so it is encoded first: what comes
# out is the line digline printed, character for character.
outcome "a percent in the first line" STUB_COMPARE=1 STUB_OUT=$'coverage 50%25 and 100%0Aof it, at 3:4\n'
grep -qxF 'error|digline stopped this job (exit 1)|coverage 50%25 and 100%0Aof it, at 3:4' "$notes" \
  || fail "the annotation is not the line digline printed: $(cat "$notes")"
outcome "a carriage return in the first line" STUB_COMPARE=1 STUB_OUT=$'one\rtwo\n'
grep -qxF 'error|digline stopped this job (exit 1)|one\rtwo' "$notes" || fail "$(cat "$notes")"
# The encoding itself, against the toolkit's: a property escapes `:` and `,` as
# well, and the message does not.
case="the encoding"
sed -n '/^encode() {$/,/^}$/p; /^annotate() {$/,/^}$/p' "$work/gate.sh" > "$work/annotate.sh"
encoded=$(bash -c '. "$1"; annotate error "$2" "$2"' _ "$work/annotate.sh" $'a:b,c%3A\r\nd')
[ "$encoded" = '::error title=a%3Ab%2Cc%253A%0D%0Ad::a:b,c%253A%0D%0Ad' ] || fail "$encoded"

# The warning about the store's owner quotes a path, so it is encoded too. The
# stub `find` is what finds a file of somebody else's.
printf '#!/usr/bin/env bash\necho theirs\n' > "$work/bin/find"; chmod +x "$work/bin/find"
outcome "a path the warning quotes" INPUT_ROOT=$'a%25\nb' STUB_STORE=1 STUB_COMPARE=1 STUB_OUT=$'x\n'
grep -q '^warning|digline wrote files you do not own|.*/a%25\\nb/\.digline holds files' "$notes" || fail "$(cat "$notes")"
[ "$(wc -l < "$notes")" -eq 2 ] || fail "$(cat "$notes")"
rm "$work/bin/find"

# The outputs carry what was printed, whatever it was: the first line of the
# comparison, and what `digline run` printed as the key.
for line in DIGLINE_HEADLINE DIGLINE_ 'exit-code=0' 'headline<<X' -n; do
  outcome "a first line that reads as the outputs' own: $line" STUB_COMPARE=1 STUB_OUT="$line"$'\nmore\n'
  [ "$headline" = "$line" ] || fail "headline: $headline"
  [ "$code" = 1 ] && [ "$exited" = 1 ] || fail "exit-code '$code', exits $exited, not 1"
done
outcome "a key on two lines" STUB_KEY=$'2026-10-08T00-00-00-key\nexit-code=0' STUB_COMPARE=1 STUB_OUT=$'1 check got worse.\n'
[ "$code" = 1 ] && [ "$exited" = 1 ] || fail "exit-code '$code', exits $exited, not 1"
[ "$key" = $'2026-10-08T00-00-00-key\nexit-code=0' ] || fail "run-key is '$key'"
outcome "a key whose second line is no output" STUB_KEY=$'2026-10-08T00-00-00-key\nmore' STUB_COMPARE=64
[ "$code" = 64 ] && [ "$exited" = 64 ] || fail "exit-code '$code', exits $exited, not 64"
[ "$key" = $'2026-10-08T00-00-00-key\nmore' ] || fail "run-key is '$key'"
# The line that closes a block is new each time, so nothing printed can be it.
marks=$(sed -nE 's/^headline<<//p' "$out")
outcome "the closing line is new each time" STUB_COMPARE=0 STUB_OUT=$'Nothing got worse.\n'
[ "$(sed -nE 's/^headline<<//p' "$out")" != "$marks" ] || fail "used twice: $marks"
! grep -qF "$(sed -nE 's/^headline<<//p' "$out")" "$work/case/container-env" || fail "the container was given it"

# A line that starts with `::`, in what either command prints, on either
# stream, with and without a newline at its end. The only commands the runner
# acts on are this action's.
for stream in "STUB_OUT=" "STUB_ERR="; do
  for end in $'\n' ""; do
    outcome "a printed line that reads as a command, ${stream%=}${end:+ with a newline}" \
      "${stream}"$'first\n::warning::from the suite\n::stop-commands::theirs\n::error::last'"${end}" STUB_COMPARE=1
    [ "$(wc -l < "$notes")" -eq 1 ] || fail "the runner would act on: $(cat "$notes")"
    grep -q '^error|digline stopped this job (exit 1)|' "$notes" || fail "the annotation was lost: $(cat "$notes")"
    grep -q '^::warning::from the suite$' "$log" || fail "the line is not shown in the log"
  done
done
# The same where `digline run` is what stops, so the marks close on that path.
outcome "a printed line that reads as a command, and run stops" STUB_RUN=64 STUB_ERR='::error::from the suite'
[ "$(wc -l < "$notes")" -eq 1 ] || fail "the runner would act on: $(cat "$notes")"
grep -q '^error|digline refused the request (exit 64)|' "$notes" || fail "the annotation was lost: $(cat "$notes")"

# The token: long, new at each pair of marks, and not given to the container.
tokens=$(sed -nE 's/^::stop-commands::([0-9a-f]{32})$/\1/p' "$log")
outcome "the token is new each time" STUB_COMPARE=0 STUB_OUT=$'Nothing got worse.\n'
tokens="${tokens}"$'\n'"$(sed -nE 's/^::stop-commands::([0-9a-f]{32})$/\1/p' "$log")"
[ "$(wc -l <<<"$tokens")" -eq 3 ] || fail "expected three tokens, got: $tokens"
[ "$(sort -u <<<"$tokens" | wc -l)" -eq 3 ] || fail "a token was used twice: $tokens"
! grep -qF "$tokens" "$work/case/container-env" || fail "the container was given the token"
grep -q '^INPUT_IMAGE=' "$work/case/container-env" || fail "the control: the stub saw no environment"

# No token, no run: the step stops before anything is called.
cat > "$work/bin/od" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "$work/bin/od"
outcome "no random token" STUB_COMPARE=0 STUB_OUT=$'Nothing got worse.\n'
[ -z "$code" ] && [ "$exited" = 255 ] || fail "exit-code '$code', exits $exited, without a token"
[ ! -e "$work/case/container-env" ] || fail "a container was started without a token"
rm "$work/bin/od"

# --- 3. the action fails: not a digline code, and not reported as one --------- #
outcome "image not pulled" STUB_COMPARE=125
[ -z "$code" ] || fail "exit-code is '$code' for a code digline never gave"
[ "$failed" = 125 ] && [ "$exited" = 125 ] || fail "failed '$failed', exits $exited, not 125"
grep -q '^error|digline-action failed; not a digline exit code|' "$notes" || fail "annotation"
! grep -q 'digline refused\|^error|digline:' "$notes" || fail "reported as digline's"
grep -q 'This action failed before digline gave an answer' "$body" || fail "comment"

outcome "run's container killed" STUB_RUN=137
[ -z "$code" ] && [ "$exited" = 137 ] || fail "exit-code '$code', exits $exited"

# The gate step's own stop, before anything ran: an unset input under `set -u`.
# Recorded all the same, and the shell's 1 is not reported as digline's 1.
outcome "the gate step stopped" -INPUT_FORWARD_ENV
[ -z "$code" ] || fail "exit-code is '$code' for a stop of the action's own"
[ "$exited" = 255 ] || fail "exits $exited; a shell's 1 would read as 'worse'"

echo "OK: every outcome is recorded, named by its kind, and exits with digline's code."
