#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

GITHUB_DIR="$BATS_TEST_DIRNAME/../.github"

# git reads and writes no config of the user running the tests, nor of the system
setup() {
  export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig" GIT_CONFIG_NOSYSTEM=1
}

# Tests of the key steps of publish run agents in KEYS_DIR, which make_keys_dir makes
teardown() {
  [[ -n "${KEYS_DIR:-}" ]] || return 0
  stop_key_agents
  rm -rf -- "$KEYS_DIR"
}

# Prints the run blocks of every step in workflow $1
run_blocks() {
  yq '.jobs[].steps[] | select(has("run")) | .run' "$1"
}

# The runner pastes an expression into a run script before bash parses it,
# so a step reads GitHub context through env: instead.
@test "workflows: no run block expands an expression" {
  local workflow count=0
  for workflow in "$GITHUB_DIR"/workflows/*.yml; do
    echo "$workflow"
    run run_blocks "$workflow"
    [ "$status" -eq 0 ]
    [[ "$output" != *'${{'* ]]
    [ -z "$output" ] || count=$((count + 1))
  done
  [ "$count" -gt 2 ]
}

# The token a checkout leaves in .git/config would reach builder, which owns the workspace
@test "workflows: no checkout keeps its credentials" {
  local workflow count=0
  for workflow in "$GITHUB_DIR"/workflows/*.yml; do
    echo "$workflow"
    run yq '[.jobs[].steps[] | select(.uses // "" | test("^actions/checkout@")) | select(.with["persist-credentials"] != false)] | length' "$workflow"
    [ "$output" = 0 ]
    run yq '[.jobs[].steps[] | select(.uses // "" | test("^actions/checkout@"))] | length' "$workflow"
    count=$((count + output))
  done
  [ "$count" -gt 10 ]
}

# prepare and rules run the code of PKGBUILDs and of upstream releases, and verify checks what it wrote
# with the read-only workflow token and the name and email that every AUR commit shows
@test "workflows: prepare and rules hold no token and no secret, verify only the author of the AUR pushes" {
  local workflow job exprs count=0
  for workflow in "$GITHUB_DIR"/workflows/*.yml; do
    for job in prepare rules verify; do
      [ "$(yq ".jobs | has(\"$job\")" "$workflow")" = true ] || continue
      exprs=$(job_expressions "$workflow" "$job")
      echo "$workflow: $job: $exprs"
      exprs=${exprs,,}
      if [[ "$job" == verify ]]; then
        exprs=${exprs//secrets.aur_git_name/}
        exprs=${exprs//secrets.aur_git_email/}
      fi
      [[ "$exprs" != *secrets* ]]
      [[ "$job" == verify || "$exprs" != *token* ]]
      count=$((count + 1))
    done
  done
  [ "$count" -eq 4 ]
}

# Prints the expressions of job $2 of workflow $1: each if, and each ${{ ... }} of its strings and of the env
# of the workflow, with the steps it takes by alias, which .. of yq does not follow
job_expressions() {
  yq "explode(.) | .jobs[\"$2\"] | .. | select(tag == \"!!map\" and has(\"if\")) | .if" "$1"
  yq "explode(.) | (.env, .jobs[\"$2\"]) | .. | select(tag == \"!!str\")" "$1" | grep -zoP '\$\{\{[\s\S]*?\}\}' | tr '\0' '\n' || true
}

@test "workflows: prepare, rules and verify get no permission but read and none" {
  local workflow job value count=0
  for workflow in "$GITHUB_DIR"/workflows/*.yml; do
    for job in prepare rules verify; do
      [ "$(yq ".jobs | has(\"$job\")" "$workflow")" = true ] || continue
      echo "$workflow: $job"
      run yq "(.jobs[\"$job\"].permissions // .permissions) | tag" "$workflow"
      [ "$output" = '!!map' ]
      run yq "(.jobs[\"$job\"].permissions // .permissions) | .[]" "$workflow"
      [ "$status" -eq 0 ]
      for value in "${lines[@]}"; do
        [[ "$value" == read || "$value" == none ]]
      done
      count=$((count + 1))
    done
  done
  [ "$count" -eq 4 ]
}

# Jobs of the reusable workflows get the permissions they need and no more, and new jobs get a row here
@test "workflows: every job of the reusable workflows has exactly its permissions" {
  local entry workflow job expected
  local -A want=(
    ["check-updates.yml:image"]='{"contents":"read"}' ["check-updates.yml:check"]='{"contents":"read","issues":"read"}'
    ["check-updates.yml:prepare"]='{"contents":"read"}' ["check-updates.yml:rules"]='{"contents":"read"}'
    ["check-updates.yml:verify"]='{"contents":"read"}' ["check-updates.yml:publish"]='{"contents":"write"}'
    ["check-updates.yml:issues"]='{"actions":"read","contents":"read","issues":"write"}'
    ["validate.yml:image"]='{"contents":"read"}' ["validate.yml:packages"]='{"contents":"read"}'
    ["validate.yml:rules"]='{"contents":"read"}' ["validate.yml:result"]='{}'
    ["notify-failure.yml:notify"]='{"actions":"read","issues":"write"}'
  )
  for workflow in check-updates.yml validate.yml notify-failure.yml; do
    run yq '.jobs | keys | .[]' "$GITHUB_DIR/workflows/$workflow"
    [ "$status" -eq 0 ]
    for job in "${lines[@]}"; do
      entry="$workflow:$job"
      [ -n "${want[$entry]:-}" ]
    done
  done
  for entry in "${!want[@]}"; do
    workflow=${entry%%:*} job=${entry#*:} expected=${want[$entry]}
    echo "$entry"
    [ "$(yq -o=json -I=0 "(.jobs[\"$job\"].permissions // .permissions) | to_entries | sort_by(.key) | from_entries" \
      "$GITHUB_DIR/workflows/$workflow")" = "$expected" ]
  done
}

# GitHub rejects the whole workflow before any job starts when a caller grants a called job less
# than the job asks for
@test "workflows: callers grant every permission their called jobs ask for" {
  local workflow caller called job key asked granted callers=0 count
  local -A rank=([none]=0 [read]=1 [write]=2)
  for workflow in "$GITHUB_DIR"/workflows/*.yml; do
    run yq '.jobs | to_entries | .[] | select((.value.uses // "") | test("^\./\.github/workflows/")) | .key' "$workflow"
    [ "$status" -eq 0 ]
    for caller in "${lines[@]}"; do
      called="$GITHUB_DIR/workflows/$(yq ".jobs[\"$caller\"].uses | sub(\"^\./\.github/workflows/\", \"\")" "$workflow")"
      count=0
      while read -r job key asked; do
        granted=$(yq "(.jobs[\"$caller\"].permissions // .permissions) | .[\"$key\"] // \"none\"" "$workflow")
        echo "$workflow: $caller grants $key: $granted, ${called##*/}: $job asks $asked"
        [ "${rank[$granted]}" -ge "${rank[$asked]}" ]
        count=$((count + 1))
      done < <(yq '.permissions as $top | .jobs | to_entries | .[] | .key as $job
        | (.value.permissions // $top) | to_entries | .[] | $job + " " + .key + " " + .value' "$called")
      [ "$count" -gt 0 ]
      callers=$((callers + 1))
    done
  done
  [ "$callers" -gt 0 ]
}

# Prints true when GitHub takes $1, the if of the failing step of a gate job, with the results of the
# needs in the words job=result of $2. It knows a || of contains(needs.*.result, '<result>') and
# needs.<job>.result == or != '<result>', and fails on other forms
gate_step_runs() {
  local rest=$1 atom pair result
  local re_contains="^contains\(needs\.\*\.result, '([a-z]+)'\)$" re_compare="^needs\.([a-z-]+)\.result (==|!=) '([a-z]+)'$"
  local -A job_results=()
  for pair in $2; do
    job_results[${pair%%=*}]=${pair#*=}
  done
  while [[ -n "$rest" ]]; do
    atom=${rest%% || *}
    [[ "$rest" == *" || "* ]] && rest=${rest#* || } || rest=""
    if [[ "$atom" =~ $re_contains ]]; then
      [[ " ${job_results[*]} " != *" ${BASH_REMATCH[1]} "* ]] || { echo true && return; }
    elif [[ "$atom" =~ $re_compare ]]; then
      result=${job_results[${BASH_REMATCH[1]}]:?"no need ${BASH_REMATCH[1]}"}
      [[ "$result" == "${BASH_REMATCH[3]}" ]] && [[ "${BASH_REMATCH[2]}" == "==" ]] && { echo true && return; }
      [[ "$result" != "${BASH_REMATCH[3]}" ]] && [[ "${BASH_REMATCH[2]}" == "!=" ]] && { echo true && return; }
    else
      echo "unknown condition: $atom" >&2
      return 1
    fi
  done
  echo false
}

# Rulesets require ci-ok, test and result, and count a skipped check as passed, so these jobs run after
# every result of their needs and fail when one of them failed or was canceled
@test "workflows: the gate jobs run after their needs and fail on a failed or canceled one" {
  local gate workflow job needs=() need other bad step_if pairs
  for gate in ci.yml:ci-ok ci.yml:test validate.yml:result; do
    workflow="$GITHUB_DIR/workflows/${gate%%:*}" job=${gate#*:}
    echo "$gate"
    [ "$(yq ".jobs[\"$job\"].if" "$workflow")" = "always()" ]
    step_if=$(yq ".jobs[\"$job\"].steps[] | select(has(\"run\") and (.run | test(\"exit 1\"))) | .if" "$workflow")
    mapfile -t needs < <(yq ".jobs[\"$job\"].needs | [.] | flatten | .[]" "$workflow")
    [ "${#needs[@]}" -gt 0 ]
    pairs=$(printf '%s=success ' "${needs[@]}")
    [ "$(gate_step_runs "$step_if" "$pairs")" = false ]
    for need in "${needs[@]}"; do
      for bad in failure cancelled; do
        pairs=""
        for other in "${needs[@]}"; do
          [[ "$other" == "$need" ]] && pairs+="$other=$bad " || pairs+="$other=success "
        done
        [ "$(gate_step_runs "$step_if" "$pairs")" = true ]
      done
    done
  done
}

# Jobs that need more ask for it in their own permissions
@test "workflows: top-level permissions read at most" {
  local workflow
  for workflow in "$GITHUB_DIR"/workflows/*.yml; do
    echo "$workflow"
    [ "$(yq '.permissions | type' "$workflow")" = '!!map' ]
    [ "$(yq '[.permissions | to_entries[] | select(.value != "read")] | length' "$workflow")" = 0 ]
  done
}

@test "actions: no run block expands an expression" {
  local action count=0
  for action in "$GITHUB_DIR"/actions/*/action.yml; do
    echo "$action"
    run yq '.runs.steps[] | select(has("run")) | .run' "$action"
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    [[ "$output" != *'${{'* ]]
    count=$((count + 1))
  done
  [ "$count" -gt 0 ]
}

# The image job is the same in every workflow, so the step of ci.yml stands
# for all of them
@test "ci-image: the image job takes only a dated tag of archlinux:base-devel pinned by digest" {
  local step="$BATS_TEST_TMPDIR/read-image.sh" work="$BATS_TEST_TMPDIR/work" digest from tag=base-devel-20261108.0.623074
  digest=$(printf 'a%.0s' {1..64})
  yq '.jobs.image.steps[] | select(.name == "Read image") | .run' "$GITHUB_DIR/workflows/ci.yml" >"$step"
  mkdir -p "$work/ci-image"
  for from in "archlinux:$tag" "archlinux:base-devel@sha256:$digest" "archlinux:$tag@sha256:${digest:1}" \
    "archlinux:$tag@sha256:${digest}a" "archlinux:$tag@sha256:${digest^^}" "archlinux:base-devel-20261108@sha256:$digest" \
    "archlinux:base-devel-2026110.0.623074@sha256:$digest" "archlinux:base-20261108.0.623074@sha256:$digest" \
    "evil/archlinux:$tag@sha256:$digest"; do
    echo "FROM $from" >"$work/ci-image/archlinux.Dockerfile"
    : >"$work/out"
    run env -C "$work" GITHUB_OUTPUT="$work/out" bash -e "$step"
    echo "$from: $output"
    [ "$status" -eq 1 ]
    [ "$output" = "::error::'ci-image/archlinux.Dockerfile' must pin a dated tag of 'archlinux:base-devel' by digest" ]
    [ ! -s "$work/out" ]
  done
  printf '%s\n' "# FROM archlinux:latest" "FROM archlinux:$tag@sha256:$digest" >"$work/ci-image/archlinux.Dockerfile"
  run env -C "$work" GITHUB_OUTPUT="$work/out" bash -e "$step"
  [ "$status" -eq 0 ]
  [ "$(cat "$work/out")" = "ref=archlinux:$tag@sha256:$digest" ]
}

# base-devel and pacman bring bash, curl, gnupg and sudo into every image, pacman -Su upgrades them,
# and --needed would warn about each one a list names
@test "workflows: no pacman list names bash, curl, gnupg or sudo" {
  local lines
  lines=$(grep -rh --include='*.yml' 'pacman -Su --noconfirm --needed ' "$GITHUB_DIR/workflows" "$GITHUB_DIR/actions")
  [ "$(wc -l <<<"$lines")" -ge 7 ]
  run grep -wE 'bash|curl|gnupg|sudo' <<<"$lines"
  [ "$status" -eq 1 ]
}

@test "workflows: every container comes from the image job" {
  local workflow line count=0
  for workflow in "$GITHUB_DIR"/workflows/*.yml; do
    run yq '.jobs[] | select(has("container")) | .container + " " + ([.needs] | flatten | contains(["image"]) | tostring)' "$workflow"
    [ "$status" -eq 0 ]
    for line in "${lines[@]}"; do
      echo "$workflow: $line"
      [ "$line" = '${{ needs.image.outputs.ref }} true' ]
      count=$((count + 1))
    done
  done
  [ "$count" -gt 0 ]
}

# Prints the image job of workflow $1 without the public key that it hands to verify in check-updates.yml
image_job() {
  yq '.jobs.image | del(.outputs["signer-id"]) |
    del(.steps[] | select(.name == "Export the public key" or .name == "Upload the public key"))' "$1"
}

# ci.yml checks out its own commit and a called workflow the pinned one, so the comparison leaves
# out the checks of the pin, its release and its attestation and the repository and ref of the checkout
@test "workflows: the image job is the same in every workflow" {
  local workflow expected count=0
  run yq '.jobs.image' "$GITHUB_DIR/workflows/ci.yml"
  [ "$status" -eq 0 ]
  [ "$output" != "null" ]
  expected="$output"
  for workflow in "$GITHUB_DIR"/workflows/*.yml; do
    run yq '.jobs | has("image")' "$workflow"
    [ "$status" -eq 0 ]
    [ "$output" = "true" ] || continue
    echo "$workflow"
    image_job "$workflow" >"$BATS_TEST_TMPDIR/image.yml"
    run yq 'del(.steps[] | select(.name == "Check the pin" or .name == "Check the release" or .name == "Check the attestation")) |
      del(.steps[] | select(.uses | test("^actions/checkout@")) | .with | (.repository, .ref))' "$BATS_TEST_TMPDIR/image.yml"
    [ "$status" -eq 0 ]
    [ "$output" = "$expected" ]
    count=$((count + 1))
  done
  # ci.yml and at least one called workflow
  [ "$count" -gt 1 ]
}

# Pinned images age, and old keyrings reject packages signed with a
# newer packager key
@test "workflows: pacman upgrades the keyring before the system" {
  local workflow
  for workflow in "$GITHUB_DIR"/workflows/*.yml; do
    run run_blocks "$workflow"
    [ "$status" -eq 0 ]
    [[ "$output" != *"pacman -Syu"* ]]
    [[ "$output" != *"pacman -S"* ]] && continue
    echo "$workflow"
    run awk '
      /pacman -Su / {
        if (prev !~ /^ *pacman -Sy --noconfirm --needed archlinux-keyring$/) bad = 1
        n++
      }
      { prev = $0 }
      END { exit bad || !n }' <<<"$output"
    [ "$status" -eq 0 ]
  done
}

@test "workflows: go and gem installs name exact versions" {
  local workflow
  for workflow in "$GITHUB_DIR"/workflows/*.yml; do
    echo "$workflow"
    run run_blocks "$workflow"
    [ "$status" -eq 0 ]
    run awk '
      /go install / && $NF !~ /@v[0-9]+\.[0-9]+\.[0-9]+$/ { bad = 1 }
      /gem install / {
        for (i = 3; i <= NF; i++)
          if ($i !~ /^-/ && $i !~ /:[0-9]+\.[0-9]+\.[0-9]+$/) bad = 1
      }
      END { exit bad }' <<<"$output"
    [ "$status" -eq 0 ]
  done
}

# Tags and branches move, so a workflow pins each action by its commit and names the version
@test "workflows: pin every action by a full commit SHA with its version" {
  local file line bad=0
  local own='^ +(- )?uses: \./'
  local pinned='^ +(- )?uses: [A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$'
  for file in "$GITHUB_DIR"/workflows/*.yml "$GITHUB_DIR"/actions/*/action.yml; do
    while IFS= read -r line; do
      [[ "$line" =~ $own || "$line" =~ $pinned ]] && continue
      echo "${file##*/}: $line"
      bad=$((bad + 1))
    done < <(grep -E '^ +(- )?uses:' "$file")
  done
  [ "$bad" -eq 0 ]
}

@test "workflows: actionlint ignores only the two job.workflow properties and the queue of concurrency" {
  local config="$GITHUB_DIR/actionlint.yaml" release=.github/workflows/release-please.yml expected key path_keys
  run yq '. | keys | join(" ")' "$config"
  [ "$status" -eq 0 ]
  [ "$output" = "paths" ]
  expected=$(cd "$GITHUB_DIR/.." && {
    grep -lF '${{ job.workflow_' .github/workflows/*.yml
    echo "$release"
  } | sort)
  [ -n "$expected" ]
  run yq '.paths | keys | .[]' "$config"
  [ "$status" -eq 0 ]
  [ "$(sort <<<"$output")" = "$expected" ]
  path_keys=("${lines[@]}")
  for key in "${path_keys[@]}"; do
    [[ "$key" != "$release" ]] || continue
    echo "$key"
    run yq -o=json -I=0 ".paths[\"$key\"]" "$config"
    [ "$status" -eq 0 ]
    [ "$output" = '{"ignore":["property \"workflow_(repository|sha)\" is not defined in object type"]}' ]
  done
  run yq -o=json -I=0 ".paths[\"$release\"]" "$config"
  [ "$status" -eq 0 ]
  [ "$output" = '{"ignore":["unexpected key \"queue\" for \"concurrency\" section"]}' ]
}

# zizmor skips the findings that a comment in their span names, so ignores stay where its audits
# misread the workflows: images of the image job, ./ paths and the actor check of merge-image
@test "workflows: zizmor ignores only job images, ./ paths and the actor of merge-image" {
  local ci="$GITHUB_DIR/workflows/ci.yml" config file line bad=0
  local image='^(ci|check-updates|validate)\.yml:    container: [$][{][{] needs\.image\.outputs\.ref [}][}] # zizmor: ignore\[unpinned-images\] '
  local call='^ci\.yml:    uses: \./\.github/workflows/(validate|check-updates)\.yml # zizmor: ignore\[self-repository\] '
  local action='^(check-updates|validate)\.yml:        uses: \./aurtomator/\.github/actions/(run-as-builder|add-builder|stop-builder) # zizmor: ignore\[self-repository\] '
  local actor='^ci\.yml:    if: >- # zizmor: ignore\[bot-conditions\] '
  for config in "$GITHUB_DIR"/zizmor.y*ml "$GITHUB_DIR"/../zizmor.y*ml; do
    [ ! -e "$config" ]
  done
  for file in "$GITHUB_DIR"/workflows/*.yml "$GITHUB_DIR"/actions/*/action.yml "$GITHUB_DIR/dependabot.yml"; do
    while IFS= read -r line; do
      line="${file##*/}:$line"
      [[ "$line" =~ $image || "$line" =~ $call || "$line" =~ $action || "$line" =~ $actor ]] && continue
      echo "$line"
      bad=$((bad + 1))
    done < <(grep -E 'zizmor: *ignore' "$file")
  done
  [ "$bad" -eq 0 ]
  [ "$(grep -cE 'zizmor: *ignore\[bot-conditions\]' "$ci")" -eq 1 ]
  run yq '.jobs["merge-image"].if | line_comment' "$ci"
  [ "$status" -eq 0 ]
  [[ "$output" == 'zizmor: ignore[bot-conditions] '* ]]
}

# Runs the step of the lint job that reads the images with ci-image/lint.Dockerfile of the lines $@
run_lint_images() {
  local ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$ws/ci-image"
  printf '%s\n' "$@" >"$ws/ci-image/lint.Dockerfile"
  yq '.jobs.lint.steps[] | select(.name == "Read the lint images") | .run' "$GITHUB_DIR/workflows/ci.yml" >"$BATS_TEST_TMPDIR/step.sh"
  : >"$BATS_TEST_TMPDIR/output"
  run env -C "$ws" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" bash -e "$BATS_TEST_TMPDIR/step.sh"
}

@test "ci: the lint job reads the image of each tool, and fails on one without a digest" {
  local digest
  digest=$(printf '0%.0s' {1..64})
  run_lint_images '# images' "FROM koalaman/shellcheck:v0.11.0@sha256:$digest AS shellcheck" \
    "FROM mvdan/shfmt:v3.14.1@sha256:$digest AS shfmt" "FROM rhysd/actionlint:1.7.12@sha256:$digest AS actionlint"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = "$(printf '%s\n' "shellcheck=koalaman/shellcheck:v0.11.0@sha256:$digest" \
    "shfmt=mvdan/shfmt:v3.14.1@sha256:$digest" "actionlint=rhysd/actionlint:1.7.12@sha256:$digest")" ]
  run_lint_images "FROM koalaman/shellcheck:v0.11.0@sha256:$digest AS shellcheck" "FROM mvdan/shfmt:v3.14.1 AS shfmt" \
    "FROM rhysd/actionlint:1.7.12@sha256:$digest AS actionlint"
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'ci-image/lint.Dockerfile' must pin the image of 'shfmt' by tag and digest, as 'FROM <image>:<tag>@sha256:<digest> AS shfmt'" ]
}

@test "ci: the lint job checks each run block of the actions with the shell of its step" {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$ws/.github/actions/one" "$bin"
  printf '%s\n' 'runs:' '  using: composite' '  steps:' '    - shell: sh' '      run: echo posix' \
    '    - uses: ./other' '    - shell: bash' '      run: echo bash' '    - shell: sh' '      run: echo again' \
    >"$ws/.github/actions/one/action.yml"
  # docker appends the script on stdin to the file of the shell that -s names
  cat >"$bin/docker" <<'EOF'
#!/usr/bin/env bash
while (($#)); do
  [[ "$1" != -s ]] || shell=$2
  shift
done
cat >>"$CHECKED.$shell"
EOF
  chmod +x "$bin/docker"
  yq '.jobs.lint.steps[] | select(.name == "shellcheck the actions") | .run' "$GITHUB_DIR/workflows/ci.yml" >"$BATS_TEST_TMPDIR/step.sh"
  run env -C "$ws" PATH="$bin:$PATH" CHECKED="$BATS_TEST_TMPDIR/checked" IMAGE=shellcheck bash -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/checked.sh")" = $'echo posix\necho again' ]
  [ "$(cat "$BATS_TEST_TMPDIR/checked.bash")" = "echo bash" ]
}

# Runs the lint step that refuses outputs whose exit code bash drops in workspace $1, with a docker
# that hands over shfmt $2 from /bin/shfmt of the container it creates
run_dropped_codes() {
  local bin="$BATS_TEST_TMPDIR/bin" runner
  mkdir -p "$bin"
  runner=$(mktemp -d "$BATS_TEST_TMPDIR/runner.XXXX")
  cat >"$bin/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  create) echo c0ffee ;;
  cp) [[ "$2" == c0ffee:/bin/shfmt ]] && cp -- "$SHFMT_BIN" "$3" ;;
  rm) [[ "$2" == c0ffee ]] ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$bin/docker"
  yq '.jobs.lint.steps[] | select(.name == "Refuse outputs whose exit code bash drops") | .run' \
    "$GITHUB_DIR/workflows/ci.yml" >"$BATS_TEST_TMPDIR/step.sh"
  run env -C "$1" PATH="$bin:$PATH" SHFMT_BIN="$2" RUNNER_TEMP="$runner" IMAGE=shfmt \
    bash -e "$BATS_TEST_TMPDIR/step.sh"
}

@test "ci: the lint job names each \$() and process substitution that drops an exit code, of scripts and run blocks" {
  local ws="$BATS_TEST_TMPDIR/ws" shfmt_bin
  local -a passed=('x=$(date)' 'x=("$(date)")' 'log_err "$(date)"' 'usage_line "$(date)"' 'echo "$(date)"'
    'echo "$(date)" 2>/dev/null' 'printf "%s" "$(date)" >&2' 'cd "$(dirname "$0")"')
  local -a refused=('cat "$(date)"' 'echo "$(date)" >file' 'printf x >>"$(date)"' 'for x in $(date); do :; done'
    'X=$(date) true' 'cd "$(date)"' 'cd "$(dirname "$0" | cat)"' 'printf "%s" "$(date)" 2>&1 >>file' 'cat "$(' '  echo "$(date)"'
    ')" "$(date)" <"$(date)"' 'log_err "$(cat "$(date)")"' 'cd "$(dirname "$0"; date)"' '>"$(date)"')
  local -a named=('1: $(...) in an argument' '2: $(...) in an argument' '3: $(...) in a redirect'
    '4: $(...) in the list of a for loop' '5: $(...) in an assignment before a command' '6: $(...) in an argument'
    '7: $(...) in an argument' '8: $(...) in an argument' '9: $(...) in an argument' '11: $(...) in a redirect'
    '11: $(...) in an argument' '12: $(...) in an argument' '13: $(...) in an argument' '14: $(...) in a redirect')
  shfmt_bin=$(command -v shfmt)
  mkdir -p "$ws/scripts/lib" "$ws/strategies" "$ws/.github/workflows" "$ws/.github/actions/one"
  printf '%s\n' "${passed[@]}" '[[ -n "$x" ]]' 'read -r a <<<"$x"' >"$ws/aurtomator.sh"
  printf '%s\n' 'read -r a <<<"$(date)"' '(( $(date) > 1 ))' 'echo $(( $(date) ))' >"$ws/scripts/a.sh"
  printf '%s\n' "${refused[@]}" >"$ws/scripts/w.sh"
  printf '%s\n' 'f() {' '  [[ "$(date)" == x ]]' '}' >"$ws/scripts/lib/b.sh"
  printf '%s\n' 'case "$(date)" in' '  x) ;;' 'esac' >"$ws/strategies/c.sh"
  {
    printf '%s\n' 'jobs:' '  one:' '    steps:' '      - name: Clean' '        run: |'
    printf '          %s\n' "${passed[@]}"
    printf '%s\n' '      - run: |' '          echo ok' '          diff <(echo a) <(echo b)' '      - name: Words' '        run: |'
    printf '          %s\n' "${refused[@]}"
  } >"$ws/.github/workflows/w.yml"
  printf '%s\n' 'runs:' '  using: composite' '  steps:' '    - name: Write' '      shell: sh' \
    '      run: tee >(cat) </dev/null' >"$ws/.github/actions/one/action.yml"
  run_dropped_codes "$ws" "$shfmt_bin"
  [ "$status" -eq 1 ]
  [ "$(grep '^::error::' <<<"$output")" = "$(printf '%s\n' '::error::scripts/a.sh:1: $(...) in <<<' \
    '::error::scripts/a.sh:2: $(...) in (( ))' '::error::scripts/a.sh:3: $(...) in $(( ))' \
    "${named[@]/#/::error::scripts/w.sh:}" '::error::scripts/lib/b.sh:2: $(...) in [[ ]]' '::error::strategies/c.sh:1: $(...) in case' \
    '::error::.github/workflows/w.yml [run block 2]:2: process substitution' \
    "${named[@]/#/::error::.github/workflows/w.yml [Words]:}" \
    '::error::.github/actions/one/action.yml [Write]:1: process substitution')" ]
  for file in scripts/a.sh scripts/w.sh scripts/lib/b.sh strategies/c.sh; do
    echo 'x=$(date)' >"$ws/$file"
  done
  printf '%s\n' 'jobs:' '  one:' '    steps:' '      - run: echo "$(date)"' >"$ws/.github/workflows/w.yml"
  printf '%s\n' 'runs:' '  using: composite' '  steps:' '    - shell: sh' '      run: echo "$(date)"' \
    >"$ws/.github/actions/one/action.yml"
  run_dropped_codes "$ws" "$shfmt_bin"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  printf '%s\n' 'if then' >"$ws/scripts/d.sh"
  run_dropped_codes "$ws" "$shfmt_bin"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::shfmt cannot parse scripts/d.sh"* ]]
}

# The lint steps check only the files they name: shellcheck -x reads a
# sourced file but reports nothing in it, and shfmt does not read it
@test "ci: shellcheck and shfmt check every script in scripts and strategies" {
  local root="$GITHUB_DIR/.." step expected
  expected=$(cd "$root" && find scripts strategies -name '*.sh' | sort)
  [ -n "$expected" ]
  for step in shellcheck shfmt; do
    run yq ".jobs.lint.steps[] | select(.name == \"$step\") | .run" "$GITHUB_DIR/workflows/ci.yml"
    [ "$status" -eq 0 ]
    [[ "$output" == *'docker run --rm -v "$PWD:/src:ro" -w /src "$IMAGE" '* ]]
    [ "$(yq ".jobs.lint.steps[] | select(.name == \"$step\") | .env.IMAGE" "$GITHUB_DIR/workflows/ci.yml")" = "\${{ steps.images.outputs.$step }}" ]
    run bash -c 'cd "$1" && for word in $2; do if [[ "$word" == scripts/*.sh || "$word" == strategies/*.sh ]]; then printf "%s\n" "$word"; fi; done | sort' _ "$root" "$output"
    [ "$status" -eq 0 ]
    [ "$output" = "$expected" ]
  done
}

# The coverage shims of tests/helpers/cov-shims are bash scripts without an extension
@test "ci: shfmt checks every test file" {
  local root="$GITHUB_DIR/.." expected
  expected=$(cd "$root" && {
    find tests -name '*.bats' -o -name '*.sh'
    find tests/helpers/cov-shims -type f
  } | sort)
  [ -n "$expected" ]
  run yq '.jobs.lint.steps[] | select(.name == "shfmt") | .run' "$GITHUB_DIR/workflows/ci.yml"
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1" && for word in $2; do if [[ "$word" == tests/* ]]; then printf "%s\n" "$word"; fi; done | sort' _ "$root" "$output"
  [ "$status" -eq 0 ]
  [ "$output" = "$expected" ]
}

@test "ci: shellcheck checks every test helper" {
  local root="$GITHUB_DIR/.." expected
  expected=$(cd "$root" && {
    find tests/helpers -name '*.sh'
    find tests/helpers/cov-shims -type f
  } | sort)
  [ -n "$expected" ]
  run yq '.jobs.lint.steps[] | select(.name == "shellcheck") | .run' "$GITHUB_DIR/workflows/ci.yml"
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1" && for word in $2; do if [[ "$word" == tests/* ]]; then printf "%s\n" "$word"; fi; done | sort' _ "$root" "$output"
  [ "$status" -eq 0 ]
  [ "$output" = "$expected" ]
}

@test "ci: shellcheck checks each file in a process of its own, four at a time, and fails on any file" {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin" file files=()
  mkdir -p "$ws/scripts/lib" "$ws/strategies" "$ws/tests/helpers/cov-shims" "$bin"
  for file in scripts/a.sh scripts/b.sh scripts/c.sh scripts/d.sh scripts/e.sh scripts/lib/f.sh strategies/bad.sh \
    tests/helpers/g.sh tests/helpers/cov-shims/h; do
    echo "echo $file" >"$ws/$file"
    files+=("run --rm -v $ws:/src:ro -w /src shellcheck -x -S warning $file")
  done
  # docker logs its arguments and a + and a - around each run, and fails on bad.sh
  cat >"$bin/docker" <<'EOF'
#!/usr/bin/env bash
echo + >>"$LOG.runs"
sleep 0.3
echo - >>"$LOG.runs"
printf '%s\n' "$*" >>"$LOG"
[[ "${*: -1}" != */bad.sh ]]
EOF
  chmod +x "$bin/docker"
  yq '.jobs.lint.steps[] | select(.name == "shellcheck") | .run' "$GITHUB_DIR/workflows/ci.yml" >"$BATS_TEST_TMPDIR/step.sh"
  run env -C "$ws" PATH="$bin:$PATH" LOG="$BATS_TEST_TMPDIR/checked" IMAGE=shellcheck bash -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -ne 0 ]
  [ "$(sort "$BATS_TEST_TMPDIR/checked")" = "$(printf '%s\n' "${files[@]}" | sort)" ]
  [ "$(awk '{ n += ($0 == "+") ? 1 : -1; if (n > m) m = n } END { print m }' "$BATS_TEST_TMPDIR/checked.runs")" = 4 ]
}

# Without .shellcheckrc, shellcheck reads a source directive relative to the current directory,
# and -S warning hides the SC1091 of a file it cannot follow
@test "ci: every shellcheck source directive names a file next to its script" {
  local root="$GITHUB_DIR/.." file target count=0
  grep -qx 'source-path=SCRIPTDIR' "$root/.shellcheckrc"
  while IFS=: read -r file target; do
    [[ "$target" != /dev/null ]] || continue
    echo "$file: $target"
    [ -f "$root/$(dirname "$file")/$target" ]
    count=$((count + 1))
  done < <(cd "$root" && grep -o '# shellcheck source=[^ ]*' scripts/*.sh scripts/lib/*.sh strategies/*.sh | sed 's/# shellcheck source=//')
  [ "$count" -gt 0 ]
}

# A test that no part selects never runs in CI, subdirectories included, and one that two parts
# select runs twice. bats selects a title by [[ =~ ]] with the regex of each filter
@test "ci: the test parts run every test of tests/ once" {
  local ci="$GITHUB_DIR/workflows/ci.yml" file part_files filter negative title i count
  local files=() filters=() negatives=() test_titles=() listed=()
  while IFS=$'\x1f' read -r part_files filter negative; do
    files+=(" $part_files ") filters+=("$filter") negatives+=("$negative")
  done < <(yq -o=json -I=0 '.jobs["test-part"].strategy.matrix.include' "$ci" |
    jq -r '.[] | [.files, .filter // "", .["negative-filter"] // ""] | join("\u001f")')
  [ "${#files[@]}" -ge 2 ]
  read -ra listed <<<"${files[*]}"
  for file in "${listed[@]}"; do
    [ -f "$BATS_TEST_DIRNAME/../$file" ] || {
      echo "no such file: $file"
      return 1
    }
  done
  while read -r file; do
    # The titles as bats reads them, with the escapes of a double-quoted string undone
    mapfile -t test_titles < <(sed -n -E 's/^@test "(.*)" \{$/\1/p' "$file" | sed -E 's/\\([\\"$`])/\1/g')
    [ "${#test_titles[@]}" -eq "$(grep -c -E '^[[:space:]]*@test([[:space:]]|$)' "$file")" ]
    file=tests/${file#"$BATS_TEST_DIRNAME"/}
    for title in "${test_titles[@]}"; do
      count=0
      for i in "${!files[@]}"; do
        [[ "${files[i]}" == *" $file "* ]] || continue
        [[ -z "${filters[i]}" || "$title" =~ ${filters[i]} ]] || continue
        [[ -z "${negatives[i]}" || ! "$title" =~ ${negatives[i]} ]] || continue
        count=$((count + 1))
      done
      [ "$count" -eq 1 ] || {
        echo "$file: $count parts run '$title'"
        return 1
      }
    done
  done < <(find "$BATS_TEST_DIRNAME" -name '*.bats' | sort)
}

# Codecov sets its statuses after the first upload of a commit unless it waits for the others
@test "codecov: waits for the upload of every test part" {
  local parts
  parts=$(yq '.jobs["test-part"].strategy.matrix.include | length' "$GITHUB_DIR/workflows/ci.yml")
  run yq '[.codecov.notify.after_n_builds, .comment.after_n_builds] | join(" ")' "$BATS_TEST_DIRNAME/../codecov.yml"
  [ "$output" = "$parts $parts" ]
}

# A skip reaches every later job of the chain unless its if holds a status function, and
# pipeline before ci-ok skips on Dependabot pull requests
@test "merge-image: runs after the skipped pipeline once each job it needs passed" {
  local ci="$GITHUB_DIR/workflows/ci.yml" condition job needs
  condition=$(yq '.jobs["merge-image"].if' "$ci")
  [[ "$condition" == '!cancelled() && '* ]]
  needs=$(yq '.jobs["merge-image"].needs[]' "$ci")
  [ -n "$needs" ]
  for job in $needs; do
    echo "$job"
    [[ "$condition" == *"needs.$job.result == 'success'"* ]]
  done
}

# GitHub masks the value of a secret in every line of the log, and true or merge stand in many
@test "merge-image: leaves the pull request open unless the switch holds auto-merge-ci-image" {
  local value
  for value in '' false yes true merge; do
    echo "[$value]"
    AUTO_MERGE="$value" GH_FILES="ci-image/archlinux.Dockerfile" run_merge_step
    [ "$status" -eq 0 ]
    [[ "$output" == *"::notice::"* ]]
    [ ! -s "$GH_LOG" ]
  done
}

# Runs the merge step of ci.yml with a gh that prints the files in
# $GH_FILES and logs every call to $GH_LOG
run_merge_step() {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin"
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
if [[ "$1" == "api" ]]; then
  [[ -z "${GH_FAIL:-}" ]] || exit 1
  printf '%s\n' "$GH_FILES"
fi
[[ "$1 $2" != "pr merge" ]] || exit "${GH_MERGE_RC:-0}"
EOF
  chmod +x "$bin/gh"
  yq '.jobs["merge-image"].steps[] | select(.name == "Merge image update") | .run' \
    "$GITHUB_DIR/workflows/ci.yml" >"$BATS_TEST_TMPDIR/step.sh"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  : >"$GH_LOG"
  run env PATH="$bin:$PATH" GH_LOG="$GH_LOG" REPO=owner/repo PR=12 HEAD_SHA=abc123 \
    AUTO_MERGE="${AUTO_MERGE-auto-merge-ci-image}" GH_MERGE_RC="${GH_MERGE_RC:-0}" bash -e "$BATS_TEST_TMPDIR/step.sh"
}

# Merges with the workflow token start no workflow, so the job starts CI and release-please on
# main by dispatch
@test "merge-image: merges the tested head when only files of ci-image/ changed, then starts ci.yml and release-please.yml on main" {
  local files
  for files in ci-image/archlinux.Dockerfile ci-image/lint.Dockerfile $'ci-image/Gemfile\nci-image/Gemfile.lock' ci-image/Gemfile.lock \
    $'ci-image/requirements.in\nci-image/requirements.txt' ci-image/requirements.txt; do
    echo "$files"
    GH_FILES="$files" run_merge_step
    [ "$status" -eq 0 ]
    run cat "$GH_LOG"
    [ "$output" = "$(printf '%s\n' 'api repos/owner/repo/pulls/12/files --paginate --jq .[].filename' \
      'pr merge 12 -R owner/repo --squash --match-head-commit abc123' 'workflow run ci.yml -R owner/repo --ref main' \
      'workflow run release-please.yml -R owner/repo --ref main')" ]
  done
}

@test "merge-image: leaves a pull request that changes other files" {
  local files
  for files in $'ci-image/archlinux.Dockerfile\n.github/workflows/ci.yml' ci-image/setup.sh ci-image/Gemfile.local ''; do
    echo "[$files]"
    GH_FILES="$files" run_merge_step
    [ "$status" -eq 0 ]
    [[ "$output" == *"::notice::"* ]]
    run grep -c -E '^(pr merge|workflow run)' "$GH_LOG"
    [ "$output" = "0" ]
  done
}

@test "merge-image: starts no workflow when the merge fails" {
  GH_MERGE_RC=1 GH_FILES="ci-image/archlinux.Dockerfile" run_merge_step
  [ "$status" -ne 0 ]
  run grep -c '^workflow run' "$GH_LOG"
  [ "$output" = "0" ]
}

# Runs the issue step of vulnerability-issue for the changes in $CHANGES, with a gh that lists the
# open issues of label dependency-review in $GH_TITLES and others in $GH_OTHERS, and logs every call
run_vulnerability_issue_step() {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin" "$BATS_TEST_TMPDIR/temp"
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
case "$1 $2" in
  "issue list")
    if [[ " $* " == *" --label dependency-review "* ]]; then
      printf '%s\n' "${GH_TITLES:-}"
    else
      printf '%s\n' "${GH_TITLES:-}" "${GH_OTHERS:-}"
    fi
    ;;
  "issue create")
    while (($#)); do
      [[ "$1" != --body-file ]] || cp "$2" "$GH_BODY"
      shift
    done
    ;;
esac
EOF
  chmod +x "$bin/gh"
  yq '.jobs["vulnerability-issue"].steps[] | select(.name == "Open an issue for the vulnerabilities") | .run' \
    "$GITHUB_DIR/workflows/ci.yml" >"$BATS_TEST_TMPDIR/step.sh"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log" GH_BODY="$BATS_TEST_TMPDIR/body.md"
  : >"$GH_LOG"
  rm -f "$GH_BODY"
  run env PATH="$bin:$PATH" GH_LOG="$GH_LOG" GH_BODY="$GH_BODY" GH_TITLES="${GH_TITLES:-}" GH_OTHERS="${GH_OTHERS:-}" \
    REPO=owner/repo PR=12 RUNNER_TEMP="$BATS_TEST_TMPDIR/temp" CHANGES="$CHANGES" bash -e "$BATS_TEST_TMPDIR/step.sh"
}

VULNERABLE_CHANGES='[{"change_type":"added","manifest":"ci-image/Gemfile.lock","ecosystem":"rubygems","name":"rexml","version":"3.4.5","package_url":"pkg:gem/rexml@3.4.5","license":null,"source_repository_url":null,"vulnerabilities":[{"severity":"high","advisory_ghsa_id":"GHSA-aaaa-bbbb-cccc","advisory_summary":"Denial of service | in the parser","advisory_url":"https://github.com/advisories/GHSA-aaaa-bbbb-cccc"}]}]'

@test "vulnerability-issue: opens an issue with a row for each vulnerability" {
  CHANGES="$VULNERABLE_CHANGES" run_vulnerability_issue_step
  [ "$status" -eq 0 ]
  grep -qxF -- 'label create -R owner/repo dependency-review --color d73a4a --description Dependabot update with published vulnerabilities' "$GH_LOG"
  grep -qxF -- 'issue create -R owner/repo --title ❌ Dependabot #12: published vulnerabilities --label dependency-review --body-file '"$BATS_TEST_TMPDIR"'/temp/vulnerabilities.md' "$GH_LOG"
  run cat "$GH_BODY"
  [ "${lines[0]}" = "Dependabot pull request #12 brings versions with published vulnerabilities, so it is not merged by itself." ]
  [ "${lines[1]}" = "| Package | Version | Severity | Advisory |" ]
  [ "${lines[3]}" = '| `rexml` | `3.4.5` | `high` | [GHSA-aaaa-bbbb-cccc](https://github.com/advisories/GHSA-aaaa-bbbb-cccc) `Denial of service   in the parser` |' ]
}

# Authors of advisories write their text, and Markdown in the issue would mention accounts and
# load images under the name of the workflow
@test "vulnerability-issue: writes the text of an advisory as code and links only a GHSA id" {
  local changes='[{"name":"rexml","version":"3.4.5","vulnerabilities":[{"severity":"high @x","advisory_ghsa_id":"GHSA-aaaa-bbbb-cccc](https://evil.example)","advisory_summary":"Ping @x ![i](https://evil.example/i.png) `y`","advisory_url":"https://evil.example/"},{"severity":"low","advisory_ghsa_id":"GHSA-23hp-4jxv-gm8m","advisory_summary":null,"advisory_url":"https://evil.example/"}]}]'
  CHANGES="$changes" run_vulnerability_issue_step
  [ "$status" -eq 0 ]
  run cat "$GH_BODY"
  [ "${lines[3]}" = '| `rexml` | `3.4.5` | `high @x` | `GHSA-aaaa-bbbb-cccc](https://evil.example)` `Ping @x ![i](https://evil.example/i.png)  y ` |' ]
  [ "${lines[4]}" = '| `rexml` | `3.4.5` | `low` | [GHSA-23hp-4jxv-gm8m](https://github.com/advisories/GHSA-23hp-4jxv-gm8m) `null` |' ]
}

@test "vulnerability-issue: opens no issue when the review failed without a vulnerable change" {
  local changes
  for changes in '' '[]' '[{"name":"rexml","version":"3.4.5","vulnerabilities":[]}]'; do
    echo "[$changes]"
    CHANGES="$changes" run_vulnerability_issue_step
    [ "$status" -eq 0 ]
    [ ! -s "$GH_LOG" ]
  done
}

# Dependabot rebases its pull requests, and each push reviews them again
@test "vulnerability-issue: opens no second issue for the same pull request" {
  GH_TITLES=$'❌ pkg: update failed\n❌ Dependabot #12: published vulnerabilities' CHANGES="$VULNERABLE_CHANGES" \
    run_vulnerability_issue_step
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

# Labels take triage rights, and anyone can open an issue with the title of the next pull request
@test "vulnerability-issue: counts no issue without its label" {
  GH_OTHERS='❌ Dependabot #12: published vulnerabilities' CHANGES="$VULNERABLE_CHANGES" run_vulnerability_issue_step
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "1" ]
}

@test "merge-image: fails when the file list cannot be read" {
  GH_FAIL=1 GH_FILES="ci-image/archlinux.Dockerfile" run_merge_step
  [ "$status" -ne 0 ]
  run grep -c '^pr merge' "$GH_LOG"
  [ "$output" = "0" ]
}

# Jobs missing from the needs could fail and still merge
@test "ci-ok: needs every job of ci.yml but merge-image" {
  local ci="$GITHUB_DIR/workflows/ci.yml"
  run yq '.jobs | keys | map(select(. != "ci-ok" and . != "merge-image")) | sort | join(" ")' "$ci"
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  local jobs="$output"
  run yq '.jobs["ci-ok"].needs | sort | join(" ")' "$ci"
  [ "$status" -eq 0 ]
  [ "$output" = "$jobs" ]
}

# === docs.yml ===

# Forks of aurtomator and branches other than main build the site and deploy nothing
@test "docs: deploys the site from main of aurtomator alone" {
  local docs="$GITHUB_DIR/workflows/docs.yml"
  [ "$(yq '.jobs | to_entries | .[] | select(.value.permissions.pages == "write") | .key' "$docs")" = deploy ]
  [ "$(yq '.jobs.deploy.if' "$docs")" = "github.repository == 'staticwire/aurtomator' && github.ref == 'refs/heads/main'" ]
}

# === release-please.yml ===

RELEASE="$GITHUB_DIR/workflows/release-please.yml"

# release-please updates VERSION in place and does not create it
@test "release-please: the manifest holds the version of VERSION" {
  local version
  version=$(<"$GITHUB_DIR/../VERSION")
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  run yq -r '.["."]' "$GITHUB_DIR/.release-please-manifest.json"
  [ "$output" = "$version" ]
}

# Runs step $1 of release-please.yml in a checkout whose manifest holds $MANIFEST, with a gh that
# prints the tag ref as $TAG_TYPE, commit by default, and $TAG_SHA, $PEELED for the commit of an
# annotated tag, $DRAFT, true by default, for whether the release is a draft, $ASSETS for the
# names of its files, $NOTES for its notes, $RUN_URL for the newest run of the workflow on a
# commit, $DRAFT_IDS for the drafts of the tag in the release list, $LATEST for the tag of the
# latest release and $GENERATED for the notes GitHub generates; it copies the notes file of an
# edit to notes.md
run_release_step() {
  local bin="$BATS_TEST_TMPDIR/bin" ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$bin" "$ws/.github"
  printf '{".": "%s"}\n' "${MANIFEST:-}" >"$ws/.github/.release-please-manifest.json"
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$1 $2" in
  "api repos/owner/repo/git/ref/tags/"*)
    [[ -n "${TAG_SHA:-}" ]] || exit 1
    printf '%s %s\n' "${TAG_TYPE:-commit}" "$TAG_SHA"
    ;;
  "api repos/owner/repo/git/tags/"*)
    [[ -n "${PEELED:-}" ]] || exit 1
    printf '%s\n' "$PEELED"
    ;;
  "release view")
    if [[ " $* " == *" --json assets "* ]]; then
      [[ -z "${ASSETS:-}" ]] || printf '%s\n' "$ASSETS"
    elif [[ " $* " == *" --json body "* ]]; then
      printf '%s\n' "${NOTES:-}"
    else
      printf '%s\n' "${DRAFT:-true}"
    fi
    ;;
  "release edit")
    while (($#)); do
      [[ "$1" != --notes-file ]] || cp "$2" "$NOTES_OUT"
      shift
    done
    ;;
  "run list") printf '%s\n' "${RUN_URL:-}" ;;
  "api repos/owner/repo/releases?per_page=100") [[ -z "${DRAFT_IDS:-}" ]] || printf '%s\n' "$DRAFT_IDS" ;;
  "api repos/owner/repo/releases/latest")
    [[ -n "${LATEST:-}" ]] || exit 1
    printf '%s\n' "$LATEST"
    ;;
  "api -X")
    [[ -n "${GENERATED:-}" ]] || exit 1
    printf '%s\n' "$GENERATED"
    ;;
esac
EOF
  chmod +x "$bin/gh"
  yq ".jobs[].steps[] | select(.name == \"$1\") | .run" "$RELEASE" >"$BATS_TEST_TMPDIR/step.sh"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  : >"$GH_LOG"
  : >"$BATS_TEST_TMPDIR/output"
  cd "$ws" || return 1
  run env PATH="$bin:$PATH" GH_LOG="$GH_LOG" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" REPO=owner/repo \
    SHA=abc123 TAG_SHA="${TAG_SHA:-}" TAG_TYPE="${TAG_TYPE:-}" PEELED="${PEELED:-}" DRAFT="${DRAFT:-}" \
    VERSION="${VERSION:-}" BUNDLE="${BUNDLE:-}" ASSETS="${ASSETS:-}" NOTES="${NOTES:-}" \
    RUN_URL="${RUN_URL:-}" DRAFT_IDS="${DRAFT_IDS:-}" LATEST="${LATEST:-}" GENERATED="${GENERATED:-}" \
    NOTES_OUT="$BATS_TEST_TMPDIR/notes.md" bash -eo pipefail "$BATS_TEST_TMPDIR/step.sh"
}

# Sigstore bundles of actions/attest carry the attestation as a DSSE envelope
SAMPLE_ENVELOPE='{"payload":"e30=","payloadType":"application/vnd.in-toto+json","signatures":[{"sig":"c2ln"}]}'

# Reruns of the release job find the release again while it is a draft
@test "release-please: the find step names the draft release of the commit of the run" {
  MANIFEST=0.13.1 TAG_SHA=abc123 run_release_step "Find the release to sign"
  [ "$status" -eq 0 ]
  [ "$(<"$BATS_TEST_TMPDIR/output")" = $'tag=v0.13.1\nversion=0.13.1' ]
  grep -qxF 'api repos/owner/repo/git/ref/tags/v0.13.1 --jq .object.type + " " + .object.sha' "$GH_LOG"
  grep -qxF 'release view v0.13.1 -R owner/repo --json isDraft --jq .isDraft' "$GH_LOG"
  grep -qxF 'api repos/owner/repo/releases?per_page=100 --paginate --jq .[] | select(.draft and .tag_name == "v0.13.1") | .id' "$GH_LOG"
}

# gh edits the first draft of a tag, and release-please creates the release again when a run
# stops between the release and the label
@test "release-please: the find step fails on two drafts of the tag" {
  MANIFEST=0.13.1 TAG_SHA=abc123 DRAFT_IDS=$'11\n12' run_release_step "Find the release to sign"
  [ "$status" -eq 1 ]
  [ "$output" = "::error::More than one draft release carries the tag v0.13.1; delete all drafts of v0.13.1 but one, then rerun the job" ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
  MANIFEST=0.13.1 TAG_SHA=abc123 DRAFT_IDS=11 run_release_step "Find the release to sign"
  [ "$status" -eq 0 ]
  [ "$(<"$BATS_TEST_TMPDIR/output")" = $'tag=v0.13.1\nversion=0.13.1' ]
}

# commits/<ref> also resolves a branch of that name, which accounts with push access can make
@test "release-please: the find step reads the commit of an annotated tag through its tag object" {
  MANIFEST=0.13.1 TAG_TYPE=tag TAG_SHA=fff999 PEELED=abc123 run_release_step "Find the release to sign"
  [ "$status" -eq 0 ]
  [ "$(<"$BATS_TEST_TMPDIR/output")" = $'tag=v0.13.1\nversion=0.13.1' ]
  grep -qxF 'api repos/owner/repo/git/tags/fff999 --jq .object.sha' "$GH_LOG"
  run grep -c '/commits/' "$GH_LOG"
  [ "$output" = "0" ]
  MANIFEST=0.13.1 TAG_TYPE=tag TAG_SHA=abc123 PEELED=def456 DRAFT=false run_release_step "Find the release to sign"
  [ "$status" -eq 0 ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
}

# Later pushes would sign the code of an older release with the provenance of a newer commit
@test "release-please: the find step leaves the release of another commit" {
  MANIFEST=0.13.0 TAG_SHA=def456 DRAFT=false run_release_step "Find the release to sign"
  [ "$status" -eq 0 ]
  [ "$output" = "v0.13.0 is no release of this commit" ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
  run grep -c '^release \(upload\|edit\)\|^run ' "$GH_LOG"
  [ "$output" = "0" ]
}

# The run of the release commit can fail before sign, and later runs leave its draft as it is
@test "release-please: the find step fails on a draft of another commit with the run to rerun" {
  MANIFEST=0.13.0 TAG_SHA=def456 RUN_URL=https://github.com/owner/repo/actions/runs/7 run_release_step "Find the release to sign"
  [ "$status" -eq 1 ]
  [ "$output" = "::error::v0.13.0 is a draft of the commit def456; rerun all jobs of https://github.com/owner/repo/actions/runs/7 to sign and publish it" ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
  grep -qxF 'run list -R owner/repo --workflow release-please.yml --commit def456 --json url --jq .[0].url // ""' "$GH_LOG"

  MANIFEST=0.13.0 TAG_SHA=def456 run_release_step "Find the release to sign"
  [ "$status" -eq 1 ]
  [ "$output" = "::error::v0.13.0 is a draft of the commit def456; rerun all jobs of the run of 'release-please.yml' on that commit to sign and publish it" ]
}

# The tag of the manifest version exists in every run, and a skipped sign leaves the release a draft
@test "release-please: the find step fails when a tag lookup fails" {
  MANIFEST=0.13.1 TAG_SHA='' run_release_step "Find the release to sign"
  [ "$status" -ne 0 ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
  run grep -c '^release ' "$GH_LOG"
  [ "$output" = "0" ]
  MANIFEST=0.13.1 TAG_TYPE=tag TAG_SHA=fff999 PEELED='' run_release_step "Find the release to sign"
  [ "$status" -ne 0 ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
  grep -qxF 'api repos/owner/repo/git/tags/fff999 --jq .object.sha' "$GH_LOG"
  run grep -c '^release ' "$GH_LOG"
  [ "$output" = "0" ]
}

# GitHub locks the files of a published immutable release
@test "release-please: the find step leaves a published release" {
  MANIFEST=0.13.1 TAG_SHA=abc123 DRAFT=false run_release_step "Find the release to sign"
  [ "$status" -eq 0 ]
  [ "$(<"$BATS_TEST_TMPDIR/output")" = "tag=v0.13.1" ]
}

@test "release-please: the find step stops on a manifest without a version" {
  MANIFEST='1.0$(touch pwned)' TAG_SHA=abc123 run_release_step "Find the release to sign"
  [ "$status" -ne 0 ]
  [[ "$output" == *"::error::"* ]]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
  [ ! -e pwned ]
  run grep -c . "$GH_LOG"
  [ "$output" = "0" ]
}

@test "release-please: the archive holds the commit of the run under aurtomator-<version>/" {
  local repo="$BATS_TEST_TMPDIR/repo"
  git init -q "$repo"
  echo code >"$repo/file"
  git -C "$repo" add file
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m init
  yq '.jobs[].steps[] | select(.name == "Build the archive") | .run' "$RELEASE" >"$BATS_TEST_TMPDIR/step.sh"
  cd "$repo"
  run env VERSION=0.13.1 bash -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  run tar -tzf aurtomator-0.13.1.tar.gz
  [ "$output" = "$(printf '%s\n' aurtomator-0.13.1/ aurtomator-0.13.1/file)" ]
}

@test "release-please: attaches the archive and its attestation files to the draft, then publishes it" {
  local bundle="$BATS_TEST_TMPDIR/attestation.json" ws="$BATS_TEST_TMPDIR/ws"
  printf '%s\n' "{\"mediaType\":\"application/vnd.dev.sigstore.bundle.v0.3+json\",\"dsseEnvelope\":$SAMPLE_ENVELOPE}" >"$bundle"
  VERSION=0.13.1 BUNDLE="$bundle" run_release_step "Attach the archive and publish the release"
  [ "$status" -eq 0 ]
  [ "$(<"$GH_LOG")" = "$(printf '%s\n' \
    'release view v0.13.1 -R owner/repo --json assets --jq .assets[].name' \
    'release upload v0.13.1 aurtomator-0.13.1.tar.gz aurtomator-0.13.1.tar.gz.sigstore.json aurtomator-0.13.1.tar.gz.intoto.jsonl -R owner/repo --clobber' \
    'release edit v0.13.1 -R owner/repo --draft=false')" ]
  cmp "$bundle" "$ws/aurtomator-0.13.1.tar.gz.sigstore.json"
  run cat "$ws/aurtomator-0.13.1.tar.gz.intoto.jsonl"
  [ "${#lines[@]}" -eq 1 ]
  [ "$output" = "$SAMPLE_ENVELOPE" ]
}

# Files of a draft are published and locked with the release, and the attestation of GitHub
# covers them; the files that a failed run of sign left get replaced
@test "release-please: publishes no draft that holds a file sign does not attach" {
  local bundle="$BATS_TEST_TMPDIR/attestation.json"
  printf '%s\n' "{\"dsseEnvelope\":$SAMPLE_ENVELOPE}" >"$bundle"
  VERSION=0.13.1 BUNDLE="$bundle" ASSETS=$'aurtomator-0.13.1.tar.gz\ninstall.sh' run_release_step "Attach the archive and publish the release"
  [ "$status" -ne 0 ]
  [ "$output" = "::error::The draft of v0.13.1 holds install.sh, which 'sign' does not attach" ]
  [ "$(<"$GH_LOG")" = 'release view v0.13.1 -R owner/repo --json assets --jq .assets[].name' ]

  ASSETS=$'aurtomator-0.13.1.tar.gz\naurtomator-0.13.1.tar.gz.sigstore.json\naurtomator-0.13.1.tar.gz.intoto.jsonl' \
    VERSION=0.13.1 BUNDLE="$bundle" run_release_step "Attach the archive and publish the release"
  [ "$status" -eq 0 ]
  grep -qxF 'release edit v0.13.1 -R owner/repo --draft=false' "$GH_LOG"
}

@test "release-please: uploads nothing for a bundle without a DSSE envelope" {
  local bundle="$BATS_TEST_TMPDIR/attestation.json"
  printf '%s\n' '{"mediaType":"application/vnd.dev.sigstore.bundle.v0.3+json","messageSignature":{}}' >"$bundle"
  VERSION=0.13.1 BUNDLE="$bundle" run_release_step "Attach the archive and publish the release"
  [ "$status" -ne 0 ]
  run grep -c . "$GH_LOG"
  [ "$output" = "0" ]
}

# Notes that GitHub generates name the author of each pull request and the first-time authors
SAMPLE_GENERATED='## What'"'"'s Changed
* fix: cache the index by @maintainer in https://github.com/owner/repo/pull/317
* build(deps): bump the codeql-action group with 2 updates by @dependabot[bot] in https://github.com/owner/repo/pull/318
* revert: fix: cache the index (#317) by @new-user in https://github.com/owner/repo/pull/319
* fix!: skip issue steps of older runs by @maintainer in https://github.com/owner/repo/pull/320
* fix: show the message of HTTP errors by @new-user in https://github.com/owner/repo/pull/322
* fix: parse the header by @someone-else in https://example.com/pull/323 at once by @maintainer in https://github.com/owner/repo/pull/323

## New Contributors
* @new-user made their first contribution in https://github.com/owner/repo/pull/322

**Full Changelog**: https://github.com/owner/repo/compare/v0.20.0...v0.20.1'

SAMPLE_NOTES='## [0.20.1](https://github.com/owner/repo/compare/v0.20.0...v0.20.1) (2026-12-07)


### ⚠ BREAKING CHANGES

* skip issue steps of older runs ([#320](https://github.com/owner/repo/issues/320))

### Bug Fixes

* **scripts:** show the message of HTTP errors ([#322](https://github.com/owner/repo/issues/322)) ([b67a1bf](https://github.com/owner/repo/commit/b67a1bf))
* skip issue steps of older runs ([#320](https://github.com/owner/repo/issues/320)) ([02613b2](https://github.com/owner/repo/commit/02613b2))
* read the tag of the release ([#321](https://github.com/owner/repo/issues/321)) ([ac8bd6a](https://github.com/owner/repo/commit/ac8bd6a))
* cache the index ([#317](https://github.com/owner/repo/issues/317)) ([1a2b3c4](https://github.com/owner/repo/commit/1a2b3c4))
* parse the header ([#323](https://github.com/owner/repo/issues/323)) ([9a8b7c6](https://github.com/owner/repo/commit/9a8b7c6)), closes [#300](https://github.com/owner/repo/issues/300)


### Reverts

* fix: cache the index ([#317](https://github.com/owner/repo/issues/317)) ([#319](https://github.com/owner/repo/issues/319)) ([5d6e7f8](https://github.com/owner/repo/commit/5d6e7f8))


### Dependencies

* **deps:** bump the codeql-action group with 2 updates ([#318](https://github.com/owner/repo/issues/318)) ([d97bc41](https://github.com/owner/repo/commit/d97bc41))'

SAMPLE_AUTHORED='## [0.20.1](https://github.com/owner/repo/compare/v0.20.0...v0.20.1) (2026-12-07)


### ⚠ BREAKING CHANGES

* skip issue steps of older runs by @maintainer in https://github.com/owner/repo/pull/320

### Bug Fixes

* **scripts:** show the message of HTTP errors by @new-user in https://github.com/owner/repo/pull/322 ([b67a1bf](https://github.com/owner/repo/commit/b67a1bf))
* skip issue steps of older runs by @maintainer in https://github.com/owner/repo/pull/320 ([02613b2](https://github.com/owner/repo/commit/02613b2))
* read the tag of the release ([#321](https://github.com/owner/repo/issues/321)) ([ac8bd6a](https://github.com/owner/repo/commit/ac8bd6a))
* cache the index by @maintainer in https://github.com/owner/repo/pull/317 ([1a2b3c4](https://github.com/owner/repo/commit/1a2b3c4))
* parse the header by @maintainer in https://github.com/owner/repo/pull/323 ([9a8b7c6](https://github.com/owner/repo/commit/9a8b7c6)), closes [#300](https://github.com/owner/repo/issues/300)


### Reverts

* fix: cache the index ([#317](https://github.com/owner/repo/issues/317)) by @new-user in https://github.com/owner/repo/pull/319 ([5d6e7f8](https://github.com/owner/repo/commit/5d6e7f8))


### Dependencies

* **deps:** bump the codeql-action group with 2 updates by @dependabot[bot] in https://github.com/owner/repo/pull/318 ([d97bc41](https://github.com/owner/repo/commit/d97bc41))

## New Contributors
* @new-user made their first contribution in https://github.com/owner/repo/pull/322'

# GitHub shows the users that the notes mention under Contributors
@test "release-please: names the author of each pull request and the first-time authors in the notes" {
  NOTES="$SAMPLE_NOTES" LATEST=v0.20.0 GENERATED="$SAMPLE_GENERATED" VERSION=0.20.1 \
    run_release_step "Name the authors in the notes"
  [ "$status" -eq 0 ]
  grep -qxF 'api repos/owner/repo/releases/latest --jq .tag_name' "$GH_LOG"
  grep -qxF 'api -X POST repos/owner/repo/releases/generate-notes -f tag_name=v0.20.1 -f previous_tag_name=v0.20.0 --jq .body' "$GH_LOG"
  grep -qE '^release edit v0\.20\.1 -R owner/repo --notes-file ' "$GH_LOG"
  [ "$(<"$BATS_TEST_TMPDIR/notes.md")" = "$SAMPLE_AUTHORED" ]
}

# Titles can hold text in the form of a reference, and release-please writes the reference of the pull request last
@test "release-please: names the author of the last reference of a line, when it links this repository" {
  local forged='* take ([#317](https://evil.example/x)) ([abc](https://evil.example/y)) ([#322](https://github.com/owner/repo/issues/322)) ([b67a1bf](https://github.com/owner/repo/commit/b67a1bf))'
  NOTES="$forged"$'\n* move ([#320](https://github.com/other/repo/issues/320))' LATEST=v0.20.0 GENERATED="$SAMPLE_GENERATED" \
    VERSION=0.20.1 run_release_step "Name the authors in the notes"
  [ "$status" -eq 0 ]
  [ "$(<"$BATS_TEST_TMPDIR/notes.md")" = "* take ([#317](https://evil.example/x)) ([abc](https://evil.example/y)) by @new-user in https://github.com/owner/repo/pull/322 ([b67a1bf](https://github.com/owner/repo/commit/b67a1bf))
* move ([#320](https://github.com/other/repo/issues/320))

## New Contributors
* @new-user made their first contribution in https://github.com/owner/repo/pull/322" ]
}

@test "release-please: adds no first-time authors when GitHub names none" {
  NOTES="$SAMPLE_NOTES" LATEST=v0.20.0 GENERATED="${SAMPLE_GENERATED/$'\n\n## New Contributors\n'*$'\n\n'/$'\n\n'}" \
    VERSION=0.20.1 run_release_step "Name the authors in the notes"
  [ "$status" -eq 0 ]
  [ "$(<"$BATS_TEST_TMPDIR/notes.md")" = "${SAMPLE_AUTHORED%$'\n\n## New Contributors\n'*}" ]
}

# Reruns of sign find the notes that the run before them edited
@test "release-please: leaves notes that name the authors" {
  NOTES="$SAMPLE_AUTHORED" LATEST=v0.20.0 GENERATED="$SAMPLE_GENERATED" VERSION=0.20.1 \
    run_release_step "Name the authors in the notes"
  [ "$status" -eq 0 ]
  run grep -c '^release edit' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "release-please: leaves the notes of a release without pull requests" {
  NOTES="$SAMPLE_NOTES" LATEST=v0.20.0 GENERATED='**Full Changelog**: https://github.com/owner/repo/compare/v0.20.0...v0.20.1' \
    VERSION=0.20.1 run_release_step "Name the authors in the notes"
  [ "$status" -eq 0 ]
  run grep -c '^release edit' "$GH_LOG"
  [ "$output" = "0" ]
}

# The release goes out with the notes of release-please when GitHub generates none
@test "release-please: warns and leaves the notes when GitHub generates no notes" {
  NOTES="$SAMPLE_NOTES" GENERATED="$SAMPLE_GENERATED" VERSION=0.20.1 run_release_step "Name the authors in the notes"
  [ "$status" -eq 0 ]
  [ "$output" = "::warning::GitHub generated no notes for v0.20.1, so its notes name no authors" ]
  run grep -c '^release edit' "$GH_LOG"
  [ "$output" = "0" ]

  NOTES="$SAMPLE_NOTES" LATEST=v0.20.0 VERSION=0.20.1 run_release_step "Name the authors in the notes"
  [ "$status" -eq 0 ]
  [ "$output" = "::warning::GitHub generated no notes for v0.20.1, so its notes name no authors" ]
  run grep -c '^release edit' "$GH_LOG"
  [ "$output" = "0" ]
}

# The release goes out with the authors in its notes
@test "release-please: names the authors of a draft before sign publishes it" {
  local names
  names=$(yq -r '.jobs.sign.steps[].name // ""' "$RELEASE")
  [[ "$names" == *$'Name the authors in the notes\nAttach the archive and publish the release'* ]]
  run yq -r '.jobs.sign.steps[] | select(.name == "Name the authors in the notes") | .if' "$RELEASE"
  [ "$output" = "steps.find.outputs.version != ''" ]
}

# Notes of release-please with their breaking changes in a GitHub alert block
SAMPLE_ALERTED=${SAMPLE_NOTES/$'### ⚠ BREAKING CHANGES\n\n* skip'/$'> [!WARNING]\n> **Breaking changes**\n>\n> * skip'}

@test "release-please: puts the breaking changes of the notes in a warning alert" {
  [ "$SAMPLE_ALERTED" != "$SAMPLE_NOTES" ]
  NOTES="$SAMPLE_NOTES" VERSION=0.20.1 run_release_step "Mark the breaking changes in the notes"
  [ "$status" -eq 0 ]
  grep -qE '^release edit v0\.20\.1 -R owner/repo --notes-file ' "$GH_LOG"
  [ "$(<"$BATS_TEST_TMPDIR/notes.md")" = "$SAMPLE_ALERTED" ]
}

@test "release-please: puts each line of the breaking changes in the alert up to the end of the notes" {
  NOTES=$'## 1.0.0\n\n### ⚠ BREAKING CHANGES\n\n* move the cache\n  to a new path\n\n* drop the flag' VERSION=1.0.0 \
    run_release_step "Mark the breaking changes in the notes"
  [ "$status" -eq 0 ]
  [ "$(<"$BATS_TEST_TMPDIR/notes.md")" = $'## 1.0.0\n\n> [!WARNING]\n> **Breaking changes**\n>\n> * move the cache\n>   to a new path\n>\n> * drop the flag' ]
}

# Reruns of sign find the notes that the run before them edited
@test "release-please: leaves notes without the heading of breaking changes" {
  NOTES="$SAMPLE_ALERTED" VERSION=0.20.1 run_release_step "Mark the breaking changes in the notes"
  [ "$status" -eq 0 ]
  run grep -c '^release edit' "$GH_LOG"
  [ "$output" = "0" ]
}

# The release goes out with its breaking changes in the alert
@test "release-please: marks the breaking changes of a draft before sign names the authors" {
  local names
  names=$(yq -r '.jobs.sign.steps[].name // ""' "$RELEASE")
  [[ "$names" == *$'Mark the breaking changes in the notes\nName the authors in the notes'* ]]
  run yq -r '.jobs.sign.steps[] | select(.name == "Mark the breaking changes in the notes") | .if' "$RELEASE"
  [ "$output" = "steps.find.outputs.version != ''" ]
}

# Makes a clone of the template in $SEED_DIR with an executable aurtomator.sh and a calling workflow
make_seed() {
  SEED_DIR="$BATS_TEST_TMPDIR/seed"
  mkdir -p "$SEED_DIR/.github/workflows"
  printf '%s\n' '#!/usr/bin/env bash' 'release=0.20.0 # x-release-please-version' >"$SEED_DIR/aurtomator.sh"
  chmod 755 "$SEED_DIR/aurtomator.sh"
  printf '%s\n' 'jobs:' '  check:' '    uses: owner/aurtomator/.github/workflows/check-updates.yml@aaa # v0.20.0' \
    >"$SEED_DIR/.github/workflows/check-updates.yml"
  git -C "$SEED_DIR" init -q
  git -C "$SEED_DIR" add -A
  git -C "$SEED_DIR" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m init
}

# Runs the step that opens the pull request of the template in $SEED_DIR for v0.21.0, with a gh
# that applies --jq to the pull requests of $PRS whose head label is the head of the query, finds
# the branch when $BRANCH is set, finds auto-merge on when $AUTO_ON is set and refuses auto-merge
# when $MERGE_FAIL is set
run_template_step() {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin" "$BATS_TEST_TMPDIR/temp"
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$*" in
  "api repos/owner/seed/pulls?"*)
    head=${2##*head=}
    while (($#)) && [[ "$1" != --jq ]]; do shift; done
    jq --arg head "$head" 'map(select(.head.label == $head))' <<<"${PRS:-[]}" | jq -r "$2"
    ;;
  "pr view "*) if [[ -n "${AUTO_ON:-}" ]]; then echo false; else echo true; fi ;;
  "pr create "*) echo https://github.com/owner/seed/pull/9 ;;
  "pr merge "*) [[ -z "${MERGE_FAIL:-}" ]] ;;
  "api repos/owner/seed/git/trees "*) echo tree123 ;;
  "api repos/owner/seed/git/commits "*) echo commit456 ;;
  "api repos/owner/seed/git/ref/heads/"*) [[ -n "${BRANCH:-}" ]] ;;
esac
EOF
  chmod +x "$bin/gh"
  yq '.jobs.template.steps[] | select(.name == "Open the pull request of the template") | .run' "$RELEASE" >"$BATS_TEST_TMPDIR/step.sh"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  : >"$GH_LOG"
  cd "$SEED_DIR" || return 1
  run env PATH="$bin:$PATH" GH_LOG="$GH_LOG" SEED=owner/seed TAG=v0.21.0 PRS="${PRS:-[]}" \
    BRANCH="${BRANCH:-}" AUTO_ON="${AUTO_ON:-}" MERGE_FAIL="${MERGE_FAIL:-}" RUNNER_TEMP="$BATS_TEST_TMPDIR/temp" bash -e "$BATS_TEST_TMPDIR/step.sh"
}

# Reruns of the release run, and releases synced by hand, reach a template that holds the release
@test "release-please: template opens no pull request for a template that holds the release" {
  make_seed
  run_template_step
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "release-please: template turns on auto-merge of the open pull request of the release" {
  make_seed
  echo 'release=0.21.0' >>"$SEED_DIR/aurtomator.sh"
  PRS='[{"html_url": "https://github.com/owner/seed/pull/8", "head": {"label": "owner:chore/bump-v0.21.0"}}]' run_template_step
  [ "$status" -eq 0 ]
  [ "$(<"$GH_LOG")" = "$(printf '%s\n' \
    'api repos/owner/seed/pulls?state=open&head=owner:chore/bump-v0.21.0 --jq .[0].html_url // ""' \
    'pr view -R owner/seed https://github.com/owner/seed/pull/8 --json autoMergeRequest --jq .autoMergeRequest == null' \
    'pr merge -R owner/seed --auto --squash https://github.com/owner/seed/pull/8')" ]
}

@test "release-please: template leaves the open pull request of the release with auto-merge on" {
  make_seed
  echo 'release=0.21.0' >>"$SEED_DIR/aurtomator.sh"
  AUTO_ON=1 PRS='[{"html_url": "https://github.com/owner/seed/pull/8", "head": {"label": "owner:chore/bump-v0.21.0"}}]' run_template_step
  [ "$status" -eq 0 ]
  run grep -c '^pr merge ' "$GH_LOG"
  [ "$output" = "0" ]
}

# Anyone can open a pull request from a fork whose branch has the name of the release branch
@test "release-please: template opens its own pull request beside an open pull request of a fork" {
  make_seed
  echo 'release=0.21.0' >>"$SEED_DIR/aurtomator.sh"
  PRS='[{"html_url": "https://github.com/owner/seed/pull/7", "head": {"label": "fork:chore/bump-v0.21.0"}}]' run_template_step
  [ "$status" -eq 0 ]
  run grep -c 'pull/7' "$GH_LOG"
  [ "$output" = "0" ]
  run tail -n 2 "$GH_LOG"
  [[ "${lines[0]}" == 'pr create -R owner/seed --base main --head chore/bump-v0.21.0 '* ]]
  [ "${lines[1]}" = 'pr merge -R owner/seed --auto --squash https://github.com/owner/seed/pull/9' ]
}

# GitHub merges the pull request once the required checks of the template pass
@test "release-please: template turns on auto-merge of the pull request it opens" {
  make_seed
  echo 'release=0.21.0' >>"$SEED_DIR/aurtomator.sh"
  run_template_step
  [ "$status" -eq 0 ]
  run tail -n 2 "$GH_LOG"
  [ "${lines[0]%% --body *}" = 'pr create -R owner/seed --base main --head chore/bump-v0.21.0 --title chore: bump v0.21.0' ]
  [ "${lines[1]}" = 'pr merge -R owner/seed --auto --squash https://github.com/owner/seed/pull/9' ]
}

@test "release-please: template fails when GitHub refuses auto-merge" {
  make_seed
  echo 'release=0.21.0' >>"$SEED_DIR/aurtomator.sh"
  MERGE_FAIL=1 run_template_step
  [ "$status" -ne 0 ]
  grep -q '^pr merge ' "$GH_LOG"
}

# One commit holds the pins and the copy, since a new repository commits the aurtomator.sh of its pins
@test "release-please: template commits the changed files on the branch of the release and opens the pull request" {
  local base tree="$BATS_TEST_TMPDIR/temp/tree.json"
  make_seed
  base=$(git -C "$SEED_DIR" rev-parse HEAD)
  echo 'release=0.21.0' >>"$SEED_DIR/aurtomator.sh"
  sed -i 's/@aaa # v0.20.0/@bbb # v0.21.0/' "$SEED_DIR/.github/workflows/check-updates.yml"
  run_template_step
  [ "$status" -eq 0 ]
  run jq -c --arg base "$base" '.base_tree == $base, [.tree[] | [.path, .mode, .type]]' "$tree"
  [ "${lines[0]}" = true ]
  [ "${lines[1]}" = '[[".github/workflows/check-updates.yml","100644","blob"],["aurtomator.sh","100755","blob"]]' ]
  cmp <(jq -j '.tree[] | select(.path == "aurtomator.sh") | .content' "$tree") "$SEED_DIR/aurtomator.sh"
  cmp <(jq -j '.tree[] | select(.path == ".github/workflows/check-updates.yml") | .content' "$tree") \
    "$SEED_DIR/.github/workflows/check-updates.yml"
  run sed -n '2,5p' "$GH_LOG"
  [ "$output" = "$(printf '%s\n' \
    "api repos/owner/seed/git/trees --input $tree --jq .sha" \
    "api repos/owner/seed/git/commits -f message=chore: bump v0.21.0 -f tree=tree123 -f parents[]=$base --jq .sha" \
    'api repos/owner/seed/git/ref/heads/chore/bump-v0.21.0 --silent' \
    'api repos/owner/seed/git/refs -f ref=refs/heads/chore/bump-v0.21.0 -f sha=commit456 --silent')" ]
  grep -q '^pr create -R owner/seed --base main --head chore/bump-v0.21.0 --title chore: bump v0.21.0 --body ' "$GH_LOG"
}

@test "release-please: template moves the branch of a stopped run" {
  make_seed
  echo 'release=0.21.0' >>"$SEED_DIR/aurtomator.sh"
  BRANCH=1 run_template_step
  [ "$status" -eq 0 ]
  grep -qxF 'api -X PATCH repos/owner/seed/git/refs/heads/chore/bump-v0.21.0 -f sha=commit456 -F force=true --silent' "$GH_LOG"
  run grep -c '^api repos/owner/seed/git/refs ' "$GH_LOG"
  [ "$output" = "0" ]
  run grep -c '^pr create ' "$GH_LOG"
  [ "$output" = "1" ]
}

@test "release-please: template mints the App token after the pin commands, right before its one use" {
  run yq -r '.jobs.template.steps[] | (.id // .name // .uses)' "$RELEASE"
  [ "$status" -eq 0 ]
  [ "$(tail -n 3 <<<"$output")" = $'Move the pins and copy aurtomator.sh\napp-token\nOpen the pull request of the template' ]
  run grep -c 'steps\.app-token\.' < <(yq '.jobs.template' "$RELEASE")
  [ "$output" = 1 ]
}

# Pushes without a release of their commit leave the tag empty, and the template keeps its pins
@test "release-please: template runs once sign names the tag of a release" {
  [ "$(yq '.jobs.template.needs' "$RELEASE")" = sign ]
  [ "$(yq '.jobs.template.if' "$RELEASE")" = "needs.sign.outputs.tag != ''" ]
  [ "$(yq '.jobs.sign.outputs.tag' "$RELEASE")" = '${{ steps.find.outputs.tag }}' ]
}

@test "release-please: the template token writes contents, pull requests and workflows of aurtomator-seed alone" {
  run yq -o=json -I=0 '.jobs.template.steps[] | select(.id == "app-token") | .with
    | del(.["client-id"], .["private-key"]) | to_entries | sort_by(.key) | from_entries' "$RELEASE"
  [ "$status" -eq 0 ]
  [ "$output" = '{"owner":"staticwire","permission-contents":"write","permission-pull-requests":"write","permission-workflows":"write","repositories":"aurtomator-seed"}' ]
}

# New repositories run the aurtomator.sh that the template commits beside its pins
@test "release-please: template moves the pins with the aurtomator.sh of the release, then checks them" {
  local ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$ws/aurtomator" "$ws/seed"
  printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "$*" >>"$PIN_LOG"' >"$ws/aurtomator/aurtomator.sh"
  chmod 644 "$ws/aurtomator/aurtomator.sh"
  echo old >"$ws/seed/aurtomator.sh"
  yq '.jobs.template.steps[] | select(.name == "Move the pins and copy aurtomator.sh") | .run' "$RELEASE" >"$BATS_TEST_TMPDIR/step.sh"
  cd "$ws/seed"
  run env PIN_LOG="$BATS_TEST_TMPDIR/pin.log" TAG=v0.21.0 bash -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  [ "$(<"$BATS_TEST_TMPDIR/pin.log")" = $'pin v0.21.0\ncheck-pins' ]
  cmp aurtomator.sh ../aurtomator/aurtomator.sh
  [ -x aurtomator.sh ]
}

# === check-updates.yml: who decides what ===

CHECK_UPDATES="$GITHUB_DIR/workflows/check-updates.yml"

# Prints the run block of step $2 in job $1 of check-updates.yml. Jobs in a
# container run steps as sh -e {0}, so the tests run them with sh -e as well.
step_run() {
  yq ".jobs.$1.steps[] | select(.name == \"$2\") | .run" "$CHECK_UPDATES"
}

# Prints the run block of step $2 of the composite action $1 of .github/actions
action_run() {
  yq ".runs.steps[] | select(.name == \"$2\") | .run" "$GITHUB_DIR/actions/$1/action.yml"
}

@test "check-updates: each job of builder adds builder after the checkouts and stops it with the actions" {
  local job at
  for job in check rules verify publish; do
    echo "$job"
    at=$(step_index "$job" "Checkout aurtomator")
    run yq -o=json -I=0 ".jobs.$job.steps[$((at + 1))] | [.name, .uses]" "$CHECK_UPDATES"
    [ "$output" = '["Add builder","./aurtomator/.github/actions/add-builder"]' ]
    run yq -o=json -I=0 ".jobs.$job.steps[] | select(.name == \"Stop builder\") | [.uses, .if, .id]" "$CHECK_UPDATES"
    [ "$output" = "[\"./aurtomator/.github/actions/stop-builder\",\"always() && steps.builder.outcome != 'skipped'\",\"stop\"]" ]
  done
  run yq '[.jobs[].steps[] | select(.name == "Close files to builder" or .name == "Check builder" or (.name == "Add builder" and has("run")) or (.name == "Stop builder" and has("run")))] | length' "$CHECK_UPDATES"
  [ "$output" = 0 ]
}

# Jobs that fail before Add builder have no builder and no aurtomator/ with the action
@test "check-updates and validate: Stop builder runs in each job that reached Add builder" {
  local file
  for file in "$CHECK_UPDATES" "$VALIDATE"; do
    run yq -o=json -I=0 '[.jobs[] | select(.steps[].name == "Stop builder") |
      [(.steps[] | select(.name == "Add builder") | .id), (.steps[] | select(.name == "Stop builder") | .if)]] | unique' "$file"
    [ "$output" = "[[\"builder\",\"always() && steps.builder.outcome != 'skipped'\"]]" ]
  done
}

@test "check-updates: every job checks out aurtomator at the SHA of the called workflow" {
  local job_names job path repo='${{ job.workflow_repository }}' sha='${{ job.workflow_sha }}'
  mapfile -t job_names < <(yq '.jobs | keys | .[]' "$CHECK_UPDATES")
  [ "${#job_names[@]}" -eq 7 ]
  for job in "${job_names[@]}"; do
    echo "$job"
    path=aurtomator
    [ "$job" != image ] || path=null
    run yq ".jobs.$job.steps[] | select(.uses | test(\"^actions/checkout@\")) |
      select(.with.repository == \"$repo\" and .with.ref == \"$sha\" and .with[\"persist-credentials\"] == false) |
      .with.path" "$CHECK_UPDATES"
    [ "$status" -eq 0 ]
    [ "$output" = "$path" ]
  done
}

@test "check-updates: check, prepare, verify and publish check out the caller first and aurtomator second" {
  local job
  for job in check prepare verify publish; do
    echo "$job"
    run yq -o=json -I=0 "[.jobs.$job.steps[] | select(.uses | test(\"^actions/checkout@\")) | .with | [has(\"repository\"), .path]]" "$CHECK_UPDATES"
    [ "$status" -eq 0 ]
    [ "$output" = '[[false,null],[true,"aurtomator"]]' ]
  done
  run yq -o=json -I=0 '[.jobs.issues.steps[] | select(.uses | test("^actions/checkout@")) | .with | [has("repository"), .path]]' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" = '[[true,"aurtomator"]]' ]
}

@test "check-updates: the image job checks the pin before its checkout" {
  local step="$BATS_TEST_TMPDIR/step.sh"
  run yq -o=json -I=0 '.jobs.image.steps[0] | [.name, .env.SHA]' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" = '["Check the pin","${{ job.workflow_sha }}"]' ]
  run yq '.jobs.image.steps[3].uses' "$CHECK_UPDATES"
  [[ "$output" == actions/checkout@* ]]
  step_run image "Check the pin" >"$step"
  run env SHA= bash -e "$step"
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'job.workflow_sha' is not a commit SHA: ''" ]
  run env SHA=abc bash -e "$step"
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'job.workflow_sha' is not a commit SHA: 'abc'" ]
  run env SHA=0123456789abcdef0123456789abcdef01234567 bash -e "$step"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "check-updates: each job gives the id of its upload as an output" {
  local pair job artifact
  for pair in image=signer check=checked verify=verified publish=published; do
    job=${pair%%=*} artifact=${pair#*=}
    echo "$job"
    run yq -o=json -I=0 "[.jobs.$job.steps[] | select(.uses | test(\"^actions/upload-artifact@\")) | [.id, .with.name]]" "$CHECK_UPDATES"
    [ "$status" -eq 0 ]
    [ "$output" = "[[\"upload\",\"$artifact\"]]" ]
    run yq ".jobs.$job.outputs[\"$artifact-id\"]" "$CHECK_UPDATES"
    [ "$output" = '${{ steps.upload.outputs.artifact-id }}' ]
  done
}

# publish runs with work after skipped or failed jobs of prepare, verify and rules, and never after a cancel
@test "check-updates: publish runs with work after the jobs it needs unless the run is canceled" {
  local condition
  condition=$(yq '.jobs.publish.if' "$CHECK_UPDATES")
  [[ "$condition" == '!cancelled() && '* ]]
  [[ "$condition" == *"needs.check.outputs.work == 'true'"* ]]
}

@test "check-updates: publish hands check-all.sh a deadline 21 minutes after its first step" {
  local now deadline
  [ "$(yq '.jobs.publish.steps[0] | [.name, .id] | join(" ")' "$CHECK_UPDATES")" = "Start start" ]
  run yq '.jobs.publish.steps[] | select(.name == "Publish updates") | .env.AURTOMATOR_PUBLISH_DEADLINE' "$CHECK_UPDATES"
  [ "$output" = '${{ steps.start.outputs.deadline }}' ]
  step_run publish Start >"$BATS_TEST_TMPDIR/step.sh"
  now=$EPOCHSECONDS
  run env GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" bash -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  deadline=$(sed -n 's/^deadline=//p' "$BATS_TEST_TMPDIR/output")
  [ "$((deadline - now))" -ge 1260 ]
  [ "$((deadline - now))" -le 1262 ]
}

@test "check-updates: publish uploads its statuses only after Publish updates ran" {
  run yq -o=json -I=0 '[.jobs.publish.steps[] | select(.name == "Publish updates" or .name == "Upload statuses") | [.id, .if]]' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" = "[[\"publish\",null],[\"upload\",\"always() && steps.publish.outcome != 'skipped'\"]]" ]
}

# Runs the Decide step with the name=status pairs in $DATA/statuses/ and prints the step outputs;
# $README_CHANGED and $NO_README_COPY change or drop the README copy in $RESULTS, $RUN_NUMBER is 0 by default,
# and nproc prints $FAKE_NPROC, 4 by default
run_decide_step() {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin" results="$BATS_TEST_TMPDIR/results" pair
  local data="$BATS_TEST_TMPDIR/data"
  mkdir -p "$ws" "$data/statuses" "$bin" "$results"
  ln -sfn "${AURTOMATOR_TREE:-$BATS_TEST_DIRNAME/..}" "$ws/aurtomator"
  for pair in "$@"; do
    printf '%s\n' "${pair#*=}" >"$data/statuses/${pair%%=*}"
    # Outdated packages have their YAML, except those named in $NO_YAML
    if [[ "${pair#*=}" =~ ^(new_version|available_downgrade|new_build|arch_back|source_check): && " ${NO_YAML:-} " != *" ${pair%%=*} "* ]]; then
      mkdir -p "$ws/packages"
      printf 'name: %s\n' "${pair%%=*}" >"$ws/packages/${pair%%=*}.yml"
    fi
  done
  echo "table" >"$ws/README.md"
  if [[ -z "${NO_README_COPY:-}" ]]; then
    echo "${README_CHANGED:+new }table" >"$results/README.md"
  fi
  printf '#!/bin/sh\nexit 97\n' >"$bin/sudo"
  printf '#!/bin/sh\nexit 97\n' >"$bin/git"
  printf '#!/bin/sh\necho "${FAKE_NPROC:-4}"\n' >"$bin/nproc"
  chmod +x "$bin/sudo" "$bin/git" "$bin/nproc"
  step_run check Decide >"$BATS_TEST_TMPDIR/step.sh"
  : >"$BATS_TEST_TMPDIR/output"
  (cd "$ws" && PATH="$bin:$PATH" DATA="$data" RESULTS="$results" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" \
    GITHUB_REPOSITORY=owner/aur-packages GITHUB_RUN_NUMBER="${RUN_NUMBER:-0}" AURTOMATOR_STATS_DATE=2026-11-10 \
    timeout 60 sh -e "$BATS_TEST_TMPDIR/step.sh") \
    >"$BATS_TEST_TMPDIR/decide.out" 2>"$BATS_TEST_TMPDIR/decide.log"
  cat "$BATS_TEST_TMPDIR/output"
}

@test "check-updates: Decide prepares when a package is outdated" {
  run run_decide_step pkg="new_version: 2.0.0" other=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=true\nwork=true\npackages=true\nprepare-matrix={"include":[{"batch":1,"packages":"pkg"}]}\nslots=4\nrules=false\nto-rules=[]' ]
  run run_decide_step pkg="available_downgrade: 1.0.0"
  [ "$output" = $'prepare=true\nwork=true\npackages=true\nprepare-matrix={"include":[{"batch":1,"packages":"pkg"}]}\nslots=4\nrules=false\nto-rules=[]' ]
  run run_decide_step pkg="new_build: 1.0.0" _assets=$'pkg\t1.0.0-b'
  [ "$output" = $'prepare=true\nwork=true\npackages=true\nprepare-matrix={"include":[{"batch":1,"packages":"pkg"}]}\nslots=4\nrules=false\nto-rules=[]' ]
  run run_decide_step pkg="arch_back: 1.0.0 aarch64" _arches=$'pkg\t1.0.0\t\t'
  [ "$output" = $'prepare=true\nwork=true\npackages=true\nprepare-matrix={"include":[{"batch":1,"packages":"pkg"}]}\nslots=4\nrules=false\nto-rules=[]' ]
  run run_decide_step pkg="source_check: 1.0.0"
  [ "$output" = $'prepare=true\nwork=true\npackages=true\nprepare-matrix={"include":[{"batch":1,"packages":"pkg"}]}\nslots=4\nrules=false\nto-rules=[]' ]
}

@test "check-updates: Decide prepares nothing while an asset is pending" {
  README_CHANGED=1 run run_decide_step pkg="pending: 2.0.0"
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=true\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

@test "check-updates: Decide prepares nothing while an update waits for its cooldown" {
  README_CHANGED=1 run run_decide_step pkg="cooldown: 2026-11-12"
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=true\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
  run run_decide_step pkg="cooldown: 2026-11-12"
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=false\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

@test "check-updates: Decide publishes only a change of the README" {
  README_CHANGED=1 run run_decide_step pkg="check_failed: API down"
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=true\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
  README_CHANGED=1 run run_decide_step pkg="downgrade_skipped: 1.0.0"
  [ "$output" = $'prepare=false\nwork=true\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

# Errors of failed checks hold lines of the server, as of a git ERR packet
@test "check-updates: Decide prepares nothing for a failed check whose error holds a version line" {
  mkdir -p "$BATS_TEST_TMPDIR/ws/packages"
  printf 'name: pkg\n' >"$BATS_TEST_TMPDIR/ws/packages/pkg.yml"
  run run_decide_step pkg=$'check_failed: fatal: remote error: access denied\nnew_version: 9.9.9'
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=true\npackages=true\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

@test "check-updates: Decide does nothing when nothing changed" {
  run run_decide_step pkg=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=false\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

# Past the limit of the README a status can change on a page of the package table alone, such as the
# date of a cooldown
@test "check-updates: Decide publishes a changed, new or removed page of the package table" {
  local ws="$BATS_TEST_TMPDIR/ws" results="$BATS_TEST_TMPDIR/results" case
  for case in same changed new removed part; do
    rm -rf "$ws" "$results"
    mkdir -p "$ws/table" "$results/table"
    echo "page a" >"$ws/table/a.md"
    echo "page a" >"$results/table/a.md"
    echo notes >"$ws/table/notes.txt"
    case $case in
      changed) echo "new page a" >"$results/table/a.md" ;;
      new) echo "page b" >"$results/table/b.md" ;;
      removed) echo "page c" >"$ws/table/c.md" ;;
      part) echo "page a, part 2" >"$results/table/a-2.md" ;;
    esac
    run run_decide_step pkg="cooldown: 2026-11-12"
    [ "$status" -eq 0 ]
    if [[ "$case" == same ]]; then
      [[ "$output" == *$'\nwork=false\n'* ]]
    else
      [[ "$output" == *$'\nwork=true\n'* ]] || {
        echo "no publish for a $case page"
        return 1
      }
    fi
  done
  # Without the copy of README.md, the run wrote no page
  rm -f "$results/README.md"
  NO_README_COPY=1 run run_decide_step pkg="cooldown: 2026-11-12"
  [[ "$output" == *$'\nwork=false\n'* ]]
}

@test "check-updates: Decide counts a missing copy of the README as unchanged" {
  NO_README_COPY=1 run run_decide_step pkg=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=false\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

# aurtomator/aurtomator.sh is the runner of the release, and aurtomator.sh of
# the workspace the runner of the repository
@test "check-updates: Decide publishes a runner of the repository that differs from the runner of the release" {
  mkdir -p "$BATS_TEST_TMPDIR/ws"
  echo "old runner" >"$BATS_TEST_TMPDIR/ws/aurtomator.sh"
  run run_decide_step pkg=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=true\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

@test "check-updates: Decide leaves an equal runner and a link alone" {
  mkdir -p "$BATS_TEST_TMPDIR/ws"
  cp "$BATS_TEST_DIRNAME/../aurtomator.sh" "$BATS_TEST_TMPDIR/ws/aurtomator.sh"
  run run_decide_step pkg=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=false\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
  echo "old runner" >"$BATS_TEST_TMPDIR/old"
  ln -sfn "$BATS_TEST_TMPDIR/old" "$BATS_TEST_TMPDIR/ws/aurtomator.sh"
  run run_decide_step pkg=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=false\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

@test "check-updates: Decide leaves the runner when the checkout of aurtomator holds none" {
  mkdir -p "$BATS_TEST_TMPDIR/ws" "$BATS_TEST_TMPDIR/bare"
  echo "old runner" >"$BATS_TEST_TMPDIR/ws/aurtomator.sh"
  AURTOMATOR_TREE="$BATS_TEST_TMPDIR/bare" run run_decide_step pkg=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=false\npackages=false\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

@test "check-updates: Decide lists the outdated packages for the jobs of prepare" {
  run run_decide_step b="new_version: 2.0.0" a="available_downgrade: 1.0.0" c="new_build: 1.0.0" \
    d=up_to_date e="pending: 2.0.0" f="check_failed: down" _assets=$'c\t1.0.0-b'
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=true\nwork=true\npackages=true\nprepare-matrix={"include":[{"batch":1,"packages":"a b c"}]}\nslots=4\nrules=false\nto-rules=[]' ]
  [ ! -e "$BATS_TEST_TMPDIR/data/statuses/_deferred" ]
}

@test "check-updates: Decide lists no name that Hand over would not take" {
  run run_decide_step "bad name=new_version: 2.0.0" "-x=new_version: 2.0.0" "Demo=new_version: 2.0.0" \
    "_x=new_version: 2.0.0" pkg="new_version: 2.0.0"
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=true\nwork=true\npackages=true\nprepare-matrix={"include":[{"batch":1,"packages":"pkg"}]}\nslots=4\nrules=false\nto-rules=[]' ]
}

# builder of check writes the statuses, so a name without a package YAML would start a job
@test "check-updates: Decide prepares no name without a package YAML" {
  NO_YAML="ghost a0" run run_decide_step ghost="new_version: 2.0.0" a0="arch_back: 1.0.0 aarch64" pkg="new_version: 2.0.0"
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=true\nwork=true\npackages=true\nprepare-matrix={"include":[{"batch":1,"packages":"pkg"}]}\nslots=4\nrules=false\nto-rules=[]' ]
}

# verify and publish take about 10 s a package of their 20 minutes
@test "check-updates: Decide prepares 100 packages and leaves the rest for the next run" {
  local pairs=() i
  for i in $(seq -w 1 102); do
    pairs+=("p$i=new_version: 2.0.0")
  done
  run run_decide_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "prepare=true" ]
  [ "$(jq -r '[.include[].packages | split(" ")[]] | sort | join(" ")' <<<"${lines[3]#prepare-matrix=}")" = \
    "$(seq -f 'p%03g' 1 100 | paste -sd ' ')" ]
  [ "$(cat "$BATS_TEST_TMPDIR/data/statuses/_deferred")" = $'p101\np102' ]
  grep -qxF '::warning::2 outdated packages wait for the next run, which prepares at most 100' "$BATS_TEST_TMPDIR/decide.out"
}

@test "check-updates: Decide prepares in the next run the packages it left out" {
  local pairs=() i deferred name prepared
  for i in $(seq -w 1 102); do
    pairs+=("p$i=new_version: 2.0.0")
  done
  RUN_NUMBER=1 run run_decide_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  deferred=$(cat "$BATS_TEST_TMPDIR/data/statuses/_deferred")
  [ "$(wc -l <<<"$deferred")" -eq 2 ]
  RUN_NUMBER=2 run run_decide_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  prepared=" $(jq -r '.include[].packages' <<<"${lines[3]#prepare-matrix=}" | paste -sd ' ') "
  for name in $deferred; do
    [[ "$prepared" == *" $name "* ]]
  done
}

@test "check-updates: Decide runs as many slots as the runner has CPUs, at most 4" {
  FAKE_NPROC=1 run run_decide_step pkg="new_version: 2.0.0"
  [ "$status" -eq 0 ]
  [ "${lines[4]}" = "slots=1" ]
  FAKE_NPROC=2 run run_decide_step pkg="new_version: 2.0.0"
  [ "$status" -eq 0 ]
  [ "${lines[4]}" = "slots=2" ]
  FAKE_NPROC=8 run run_decide_step pkg="new_version: 2.0.0"
  [ "$status" -eq 0 ]
  [ "${lines[4]}" = "slots=4" ]
}

@test "check-updates: Decide deals the packages round-robin into batches of 5 packages a slot at most" {
  local pairs=() i
  for i in $(seq -w 1 13); do
    pairs+=("p$i=new_version: 2.0.0")
  done
  FAKE_NPROC=1 run run_decide_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [ "${lines[3]}" = 'prepare-matrix={"include":[{"batch":1,"packages":"p01 p04 p07 p10 p13"},{"batch":2,"packages":"p02 p05 p08 p11"},{"batch":3,"packages":"p03 p06 p09 p12"}]}' ]
  pairs=()
  for i in $(seq -w 1 100); do
    pairs+=("p$i=new_version: 2.0.0")
  done
  run run_decide_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.include[] | [.batch, (.packages | split(" ") | length)]]' <<<"${lines[3]#prepare-matrix=}")" = \
    '[[1,20],[2,20],[3,20],[4,20],[5,20]]' ]
}

# The issue step reads the times of _synced as written by publish alone
@test "check-updates: Decide removes the _without, the _deferred and the _synced of builder" {
  run run_decide_step pkg="new_version: 2.0.0" _without="" _deferred=other _synced=$'pkg\tsoon'
  [ "$status" -eq 0 ]
  [ "${lines[3]}" = 'prepare-matrix={"include":[{"batch":1,"packages":"pkg"}]}' ]
  [ ! -e "$BATS_TEST_TMPDIR/data/statuses/_without" ]
  [ ! -e "$BATS_TEST_TMPDIR/data/statuses/_deferred" ]
  [ ! -e "$BATS_TEST_TMPDIR/data/statuses/_synced" ]
}

# Puts package a, its journal and the card of day $1 into the workspace of
# run_decide_step
decide_stats() {
  local ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$ws/packages" "$ws/stats"
  echo "name: a" >"$ws/packages/a.yml"
  printf '%s\n' 'time,package,event,version,previous,run' '2026-11-08T05:17:41Z,a,tracked,1.0,,6' >"$ws/stats/events.csv"
  AURTOMATOR_STATS_DATE="$1" "$BATS_TEST_DIRNAME/../scripts/stats-card.sh" --journal "$ws/stats/events.csv" \
    --packages "$ws/packages" --name aur-packages --out "$ws/stats" 2>/dev/null
}

@test "check-updates: Decide publishes when the journal or the card is missing" {
  mkdir -p "$BATS_TEST_TMPDIR/ws/packages"
  echo "name: a" >"$BATS_TEST_TMPDIR/ws/packages/a.yml"
  run run_decide_step a=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=true\npackages=true\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
  decide_stats 2026-11-10
  rm "$BATS_TEST_TMPDIR/ws/stats/card.svg"
  run run_decide_step a=up_to_date
  [ "$output" = $'prepare=false\nwork=true\npackages=true\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
  decide_stats 2026-11-10
  rm "$BATS_TEST_TMPDIR/ws/stats/events.csv"
  run run_decide_step a=up_to_date
  [ "$output" = $'prepare=false\nwork=true\npackages=true\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

@test "check-updates: Decide publishes once the windows of the card moved" {
  decide_stats 2026-11-09
  run run_decide_step a=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=true\npackages=true\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
  decide_stats 2026-11-10
  run run_decide_step a=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=false\npackages=true\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

# Journals root cannot read would set work in every run, and publish would
# record nothing
@test "check-updates: Decide warns and leaves the run alone for a journal that is a link or no file" {
  local ws="$BATS_TEST_TMPDIR/ws"
  decide_stats 2026-11-09
  mv "$ws/stats/events.csv" "$ws/key"
  ln -s "$ws/key" "$ws/stats/events.csv"
  run run_decide_step a=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=false\npackages=true\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
  grep -qx "::warning::'stats/events.csv' is a link or no regular file, so this run records no statistics" \
    "$BATS_TEST_TMPDIR/decide.out"
  rm -r "$ws/stats"
  echo x >"$ws/stats"
  run run_decide_step a=up_to_date
  [ "$output" = $'prepare=false\nwork=false\npackages=true\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
  grep -qx "::warning::'stats' is a link or no directory, so this run records no statistics" "$BATS_TEST_TMPDIR/decide.out"
  rm "$ws/stats"
  decide_stats 2026-11-09
  mv "$ws/stats" "$ws/other"
  ln -s other "$ws/stats"
  run run_decide_step a=up_to_date
  [ "$output" = $'prepare=false\nwork=false\npackages=true\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
  grep -qx "::warning::'stats' is a link or no directory, so this run records no statistics" "$BATS_TEST_TMPDIR/decide.out"
}

@test "check-updates: Decide leaves the run alone when it cannot draw the card" {
  decide_stats 2026-11-09
  echo 'time,package' >"$BATS_TEST_TMPDIR/ws/stats/events.csv"
  run run_decide_step a=up_to_date
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=false\nwork=false\npackages=true\nprepare-matrix={"include":[]}\nslots=4\nrules=false\nto-rules=[]' ]
}

# Decide, Record statistics and the commit step read the copies of Hand over
@test "check-updates: the steps that read the copies of Hand over name the same directory of root" {
  run yq '[.jobs[].steps[] | select(.env.RESULTS) | .name + " " + .env.RESULTS] | sort | unique | join(",")' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" = "Commit changes via API /results,Decide /results,Hand over /results,Record statistics /results" ]
}

@test "check-updates: update-readme.sh runs as builder after check-all.sh, in check and publish" {
  run yq -o=json -I=0 '[.jobs[].steps[] | select(.uses == "./aurtomator/.github/actions/run-as-builder") | .with.readme // "false"]' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" = '["true","false","false","true"]' ]
  run run_blocks "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [[ "$output" != *"update-readme.sh"* ]]
  [[ "${output//"./aurtomator/scripts/"/}" != *"./scripts/"* ]]
}

@test "check-updates: Name the attempt puts the handoff in a directory of the attempt" {
  local ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$ws/upload/prepared/foo"
  echo pkgbuild >"$ws/upload/prepared/foo/PKGBUILD"
  step_run prepare "Name the attempt" >"$BATS_TEST_TMPDIR/step.sh"
  run env -C "$ws" ATTEMPT=3 DATA="$ws" sh -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$ws/handoff-out/3/prepared/foo/PKGBUILD")" = "pkgbuild" ]
  [ ! -e "$ws/upload" ]
  # prepare-batch.sh makes no upload when the host fails its checks
  rm -rf "$ws"
  mkdir "$ws"
  run env -C "$ws" ATTEMPT=3 DATA="$ws" sh -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$ws/handoff-out")" ]
  # Prepare updates can stop before it makes $DATA
  run env -C "$ws" ATTEMPT=3 DATA="$ws/data" sh -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$ws/data/handoff-out")" ]
}

# The packages of a batch run in the containers of prepare-batch.sh on the runner VM, so the job
# has no container and no step of builder, and the packages that handed over go up after a failure
@test "check-updates: prepare runs each batch of Decide through prepare-batch.sh" {
  local now deadline skipped="always() && steps.prepare.outcome != 'skipped'"
  run yq -o=json -I=0 '.jobs.prepare | [.name, has("container"), .strategy.matrix, .strategy["fail-fast"], .["timeout-minutes"]]' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" = '["prepare (${{ matrix.batch }})",false,"${{ fromJSON(needs.check.outputs.prepare-matrix) }}",false,30]' ]
  run yq -o=json -I=0 'explode(.) | [.jobs.prepare.steps[].name]' "$CHECK_UPDATES"
  [ "$output" = '["Start","Install dependencies","Checkout","Checkout aurtomator","Download statuses","Prepare updates","Name the attempt","Upload handoff","Drop the checkouts"]' ]
  [ "$(step_run prepare "Prepare updates")" = $'mkdir "$DATA"\n./aurtomator/scripts/prepare-batch.sh' ]
  run yq -o=json -I=0 '.jobs.prepare.steps[] | select(.name == "Prepare updates") | [.id, .env.PACKAGES, .env.SLOTS, .env.DEADLINE]' "$CHECK_UPDATES"
  [ "$output" = '["prepare","${{ matrix.packages }}","${{ needs.check.outputs.slots }}","${{ steps.start.outputs.deadline }}"]' ]
  run yq -o=json -I=0 '[.jobs.prepare.steps[] | select(.name == "Name the attempt" or .name == "Upload handoff") | [.if, .with.name]]' "$CHECK_UPDATES"
  [ "$output" = "[[\"$skipped\",null],[\"$skipped\",\"handoff-\${{ matrix.batch }}-\${{ github.run_attempt }}\"]]" ]
  # Packages start while their time limit ends 27 minutes after Start
  step_run prepare Start >"$BATS_TEST_TMPDIR/step.sh"
  now=$EPOCHSECONDS
  run env GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" bash -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  deadline=$(sed -n 's/^deadline=//p' "$BATS_TEST_TMPDIR/output")
  [ "$((deadline - now))" -ge 1620 ]
  [ "$((deadline - now))" -le 1622 ]
}

# Helper: the prepared files of attempt $1 of a job of prepare for package
# $2, each holding $3, as verify downloads them into handoffs/
add_attempt() {
  local dir="$BATS_TEST_TMPDIR/ws/handoffs/$1" file
  mkdir -p "$dir/prepared/$2"
  for file in PKGBUILD .SRCINFO base; do
    echo "$3" >"$dir/prepared/$2/$file"
  done
}

# Runs the step of verify that takes the newest handoffs, and lists every
# file of handoff/ with its content
run_take_step() {
  local ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$ws"
  step_run verify "Take the newest handoffs" >"$BATS_TEST_TMPDIR/step.sh"
  (cd "$ws" && DATA="$ws" sh -e "$BATS_TEST_TMPDIR/step.sh") || return
  (cd "$ws/handoff" && find . -type f | LC_ALL=C sort | while read -r f; do printf '%s %s\n' "$f" "$(cat "$f")"; done)
}

@test "check-updates: verify takes the handoff of the newest attempt of each package" {
  add_attempt 1 foo old
  add_attempt 1 bar first
  add_attempt 2 foo new
  echo forged >"$BATS_TEST_TMPDIR/ws/handoffs/2/prepared/foo/aur-log"
  run run_take_step
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' './prepared/bar/.SRCINFO first' './prepared/bar/PKGBUILD first' './prepared/bar/base first' \
    './prepared/foo/.SRCINFO new' './prepared/foo/PKGBUILD new' './prepared/foo/base new')" ]
}

# Re-runs of a prepare job can end a package at the deadline after an earlier attempt prepared it
@test "check-updates: verify takes the prepared files of an older attempt over a status alone of a newer one" {
  local dir="$BATS_TEST_TMPDIR/ws/handoffs/2/status"
  add_attempt 1 foo old
  mkdir -p "$dir"
  echo "update_failed: boom" >"$dir/foo"
  echo "update_failed: late" >"$dir/bar"
  run run_take_step
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' './prepared/foo/.SRCINFO old' './prepared/foo/PKGBUILD old' './prepared/foo/base old' \
    './status/bar update_failed: late')" ]
}

# Helper: gives .SRCINFO of package $2 in attempt $1 the pkgver $3, and writes $4 as its status of the check run
checked_attempt() {
  local ws="$BATS_TEST_TMPDIR/ws"
  printf 'pkgbase = %s\n\tpkgver = %s\n\tpkgrel = 1\n' "$2" "$3" >"$ws/handoffs/$1/prepared/$2/.SRCINFO"
  mkdir -p "$ws/status"
  echo "$4" >"$ws/status/$2"
}

# Re-runs of all jobs check again, and a version released between the attempts makes the files of the older one stale
@test "check-updates: verify takes the failure of the newest attempt over prepared files of another version" {
  local dir="$BATS_TEST_TMPDIR/ws/handoffs"
  add_attempt 1 foo old
  add_attempt 1 bar old
  checked_attempt 1 foo 1.1.0 "new_version: 1.2.0"
  checked_attempt 1 bar 1.1.0 "arch_back: 1.2.0 aarch64"
  mkdir -p "$dir/2/status" "$dir/2/hosts"
  echo "update_failed: boom" | tee "$dir/2/status/foo" "$dir/2/status/bar" >/dev/null
  echo github.com >"$dir/2/hosts/foo"
  run run_take_step
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' './hosts/foo github.com' './status/bar update_failed: boom' './status/foo update_failed: boom')" ]
}

@test "check-updates: verify takes no prepared files of another version without a newer attempt" {
  add_attempt 1 foo old
  checked_attempt 1 foo 1.1.0 "new_version: 1.2.0"
  mkdir -p "$BATS_TEST_TMPDIR/ws/handoffs/1/status"
  echo "update_failed: old" >"$BATS_TEST_TMPDIR/ws/handoffs/1/status/foo"
  run run_take_step
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "check-updates: verify takes the prepared files of an older attempt at the version of the check run" {
  local ws="$BATS_TEST_TMPDIR/ws" found
  for found in "new_version: 1.1.0" "available_downgrade: 1.1.0" "new_build: 1.1.0" "source_check: 1.1.0" "arch_back: 1.1.0 aarch64"; do
    add_attempt 1 foo old
    checked_attempt 1 foo 1.1.0 "$found"
    mkdir -p "$ws/handoffs/2/status"
    echo "update_failed: boom" >"$ws/handoffs/2/status/foo"
    run run_take_step
    [ "$status" -eq 0 ]
    run bash -c 'cd "$1" && find . -type f | LC_ALL=C sort' _ "$ws/handoff"
    [ "$output" = "$(printf '%s\n' ./prepared/foo/.SRCINFO ./prepared/foo/PKGBUILD ./prepared/foo/base)" ] || {
      echo "$found: $output"
      return 1
    }
    rm -rf "$ws/handoffs" "$ws/handoff"
  done
}

@test "check-updates: verify takes no link, no other name and no other attempt directory" {
  local ws="$BATS_TEST_TMPDIR/ws"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  add_attempt 1 foo kept
  ln -sf "$BATS_TEST_TMPDIR/secret" "$ws/handoffs/1/prepared/foo/base"
  add_attempt 01 bar padded
  add_attempt x baz word
  add_attempt 1 Demo upper
  add_attempt 1 _x under
  mkdir -p "$ws/handoffs/1/status" "$BATS_TEST_TMPDIR/elsewhere/prepared/foo"
  echo x >"$ws/handoffs/1/status/-x"
  # PKGBUILD code of prepare could write the list that only verify hands publish
  echo foo >"$ws/handoffs/1/status/_unverified"
  echo linked >"$BATS_TEST_TMPDIR/elsewhere/prepared/foo/PKGBUILD"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$ws/handoffs/9"
  run run_take_step
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' './prepared/foo/.SRCINFO kept' './prepared/foo/PKGBUILD kept')" ]
}

# Verify copies no linked file, so an attempt whose PKGBUILD or package directory is a link prepared nothing
@test "check-updates: verify takes the prepared files of an older attempt over linked ones of a newer one" {
  local ws="$BATS_TEST_TMPDIR/ws" elsewhere="$BATS_TEST_TMPDIR/elsewhere"
  add_attempt 1 foo old
  add_attempt 1 bar old
  add_attempt 2 foo new
  ln -sf "$ws/handoffs/2/prepared/foo/base" "$ws/handoffs/2/prepared/foo/PKGBUILD"
  mkdir -p "$elsewhere/bar"
  echo linked | tee "$elsewhere/bar/PKGBUILD" "$elsewhere/bar/.SRCINFO" "$elsewhere/bar/base" >/dev/null
  ln -s "$elsewhere/bar" "$ws/handoffs/2/prepared/bar"
  run run_take_step
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' './prepared/bar/.SRCINFO old' './prepared/bar/PKGBUILD old' './prepared/bar/base old' \
    './prepared/foo/.SRCINFO old' './prepared/foo/PKGBUILD old' './prepared/foo/base old')" ]
}

# Prepare jobs that end at timeout-minutes during the copy of a package still upload what the copy wrote
@test "check-updates: verify takes the prepared files of an older attempt over an incomplete copy of a newer one" {
  local ws="$BATS_TEST_TMPDIR/ws" file
  for file in PKGBUILD .SRCINFO base; do
    add_attempt 1 foo old
    add_attempt 2 foo new
    rm "$ws/handoffs/2/prepared/foo/$file"
    run run_take_step
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '%s\n' './prepared/foo/.SRCINFO old' './prepared/foo/PKGBUILD old' './prepared/foo/base old')" ] || {
      echo "$file: $output"
      return 1
    }
    rm -rf "$ws/handoffs" "$ws/handoff"
  done
}

@test "check-updates: verify takes the prepared files of an older attempt over a directory in place of one of a newer one" {
  local ws="$BATS_TEST_TMPDIR/ws" file
  for file in PKGBUILD .SRCINFO base; do
    add_attempt 1 foo old
    add_attempt 2 foo new
    rm "$ws/handoffs/2/prepared/foo/$file"
    mkdir "$ws/handoffs/2/prepared/foo/$file"
    run run_take_step
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '%s\n' './prepared/foo/.SRCINFO old' './prepared/foo/PKGBUILD old' './prepared/foo/base old')" ] || {
      echo "$file: $output"
      return 1
    }
    rm -rf "$ws/handoffs" "$ws/handoff"
  done
}

@test "check-updates: verify takes the host of a failed update from the attempt of its status" {
  local dir="$BATS_TEST_TMPDIR/ws/handoffs"
  add_attempt 2 foo new
  mkdir -p "$dir/1/status" "$dir/1/hosts"
  echo "update_failed: clone" | tee "$dir/1/status/foo" "$dir/1/status/bar" "$dir/1/status/baz" >/dev/null
  echo github.com >"$dir/1/hosts/foo"
  echo aur.archlinux.org >"$dir/1/hosts/bar"
  printf '%0257d' 0 >"$dir/1/hosts/baz"
  run run_take_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoffs/1/hosts/baz is larger than 256 bytes"* ]]
  run bash -c 'cd "$1" && find hosts -type f' _ "$BATS_TEST_TMPDIR/ws/handoff"
  [ "$output" = hosts/bar ]
  [ "$(cat "$BATS_TEST_TMPDIR/ws/handoff/hosts/bar")" = aur.archlinux.org ]
}

@test "check-updates: verify takes nothing without handoffs" {
  run run_take_step
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -d "$BATS_TEST_TMPDIR/ws/handoff" ]
}

@test "check-updates: verify compares the attempts as numbers" {
  add_attempt 2 foo second
  add_attempt 10 foo tenth
  run run_take_step
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' './prepared/foo/.SRCINFO tenth' './prepared/foo/PKGBUILD tenth' './prepared/foo/base tenth')" ]
}

@test "check-updates: verify takes nothing through a linked directory of an attempt" {
  local ws="$BATS_TEST_TMPDIR/ws" linked="$BATS_TEST_TMPDIR/linked"
  mkdir -p "$linked/prepared/foo" "$linked/bar" "$linked/status" "$ws/handoffs/1" "$ws/handoffs/2/prepared" "$ws/handoffs/3"
  echo linked | tee "$linked/prepared/foo/PKGBUILD" "$linked/bar/PKGBUILD" "$linked/status/baz" >/dev/null
  ln -s "$linked/prepared" "$ws/handoffs/1/prepared"
  ln -s "$linked/bar" "$ws/handoffs/2/prepared/bar"
  ln -s "$linked/status" "$ws/handoffs/3/status"
  add_attempt 4 qux kept
  run run_take_step
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' './prepared/qux/.SRCINFO kept' './prepared/qux/PKGBUILD kept' './prepared/qux/base kept')" ]
}

@test "check-updates: verify takes no file of an attempt larger than its limit" {
  local dir="$BATS_TEST_TMPDIR/ws/handoffs/1"
  add_attempt 1 foo kept
  truncate -s $((1024 * 1024 + 1)) "$dir/prepared/foo/PKGBUILD"
  printf '%064d\n' 0 >"$dir/prepared/foo/base"
  mkdir -p "$dir/status"
  truncate -s $((64 * 1024 + 1)) "$dir/status/foo"
  run run_take_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoffs/1/prepared/foo/PKGBUILD is larger than 1048576 bytes"* ]]
  [[ "$output" == *"::warning::handoffs/1/prepared/foo/base is larger than 64 bytes"* ]]
  [[ "$output" == *"::warning::handoffs/1/status/foo is larger than 65536 bytes"* ]]
  run bash -c 'cd "$1" && find . -type f' _ "$BATS_TEST_TMPDIR/ws/handoff"
  [ "$output" = "./prepared/foo/.SRCINFO" ]
}

@test "check-updates: verify takes the key files of the newest attempt within 64 KiB" {
  local ws="$BATS_TEST_TMPDIR/ws"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  add_attempt 1 foo old
  mkdir -p "$ws/handoffs/1/prepared/foo/keys/pgp"
  echo old >"$ws/handoffs/1/prepared/foo/keys/pgp/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA.asc"
  add_attempt 2 foo new
  make_key_files "$ws/handoffs/2"
  run run_take_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoffs/2/prepared/foo/keys/pgp/89ABCDEF0123456789ABCDEF0123456789ABCDEF.asc is larger than 65536 bytes"* ]]
  run bash -c 'cd "$1/handoff/prepared/foo" && find . -path "./keys/*" -type f | LC_ALL=C sort' _ "$ws"
  [ "$output" = "$KEYS_TAKEN" ]
  [ "$(stat -c %a "$ws/handoff/prepared/foo/keys/pgp/0123456789ABCDEF0123456789ABCDEF01234567.asc")" = "644" ]
}

@test "check-updates: verify takes no key file of a package past 32 files or 256 KiB" {
  local ws="$BATS_TEST_TMPDIR/ws" keys="$BATS_TEST_TMPDIR/ws/handoff/prepared/foo/keys"
  add_attempt 1 foo kept
  make_many_keys "$ws/handoffs/1" 32 8192
  run run_take_step
  [ "$status" -eq 0 ]
  [ "$(find "$keys/pgp" -type f | wc -l)" -eq 32 ]
  [[ "$output" != *"key files of"* ]]

  rm -r "$ws/handoff"
  make_many_keys "$ws/handoffs/1" 33 8
  run run_take_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoffs/1/prepared/foo/keys/pgp holds 33 key files of 264 bytes, past 32 files or 262144 bytes, so 'verify' takes none of them"* ]]
  [ ! -e "$keys" ]
  [ -f "$ws/handoff/prepared/foo/PKGBUILD" ]

  rm -r "$ws/handoff" "$ws/handoffs/1/prepared/foo/keys"
  make_many_keys "$ws/handoffs/1" 5 52429
  run run_take_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"holds 5 key files of 262145 bytes, past 32 files or 262144 bytes"* ]]
  [ ! -e "$keys" ]
}

@test "check-updates: verify takes no key file through a linked keys or keys/pgp directory" {
  local ws="$BATS_TEST_TMPDIR/ws" dir
  echo secret >"$BATS_TEST_TMPDIR/secret"
  for dir in keys keys/pgp; do
    echo "$dir"
    rm -rf "$ws" "$BATS_TEST_TMPDIR/elsewhere"
    add_attempt 1 foo kept
    make_key_files "$ws/handoffs/1"
    mv "$ws/handoffs/1/prepared/foo/$dir" "$BATS_TEST_TMPDIR/elsewhere"
    ln -s "$BATS_TEST_TMPDIR/elsewhere" "$ws/handoffs/1/prepared/foo/$dir"
    run run_take_step
    [ "$status" -eq 0 ]
    [ "$output" = "$(printf '%s\n' './prepared/foo/.SRCINFO kept' './prepared/foo/PKGBUILD kept' './prepared/foo/base kept')" ]
  done
}

@test "check-updates: verify takes nothing from handoffs that is a link" {
  local ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere/1/prepared/foo" "$ws"
  echo linked >"$BATS_TEST_TMPDIR/elsewhere/1/prepared/foo/PKGBUILD"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$ws/handoffs"
  run run_take_step
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# Runs Hand over the rules for package $PACKAGE with the files of $BATS_TEST_TMPDIR/work, and prints
# each file it hands over with its content
run_rules_hand_over() {
  local bin="$BATS_TEST_TMPDIR/bin" data="$BATS_TEST_TMPDIR/data"
  mkdir -p "$bin" "$data"
  printf '#!/bin/sh\nshift 2\nexec "$@"\n' >"$bin/sudo"
  chmod +x "$bin/sudo"
  step_run rules "Hand over the rules" >"$BATS_TEST_TMPDIR/step.sh"
  (PATH="$bin:$PATH" ATTEMPT=2 DATA="$data" WORK="$BATS_TEST_TMPDIR/work" sh -e "$BATS_TEST_TMPDIR/step.sh") || return
  (cd "$data" && find rules-out -type f | LC_ALL=C sort | while read -r f; do printf '%s %s\n' "$f" "$(cat "$f")"; done)
}

@test "check-updates: Hand over the rules takes the file of its package alone, within 64 KiB and no link" {
  local work="$BATS_TEST_TMPDIR/work"
  mkdir -p "$work/rules"
  echo mine >"$work/rules/foo"
  echo other >"$work/rules/bar"
  PACKAGE=foo run run_rules_hand_over
  [ "$status" -eq 0 ]
  [ "$output" = "rules-out/2/foo mine" ]
  rm -rf "$BATS_TEST_TMPDIR/data"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  ln -sf "$BATS_TEST_TMPDIR/secret" "$work/rules/foo"
  PACKAGE=foo run run_rules_hand_over
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  rm -rf "$BATS_TEST_TMPDIR/data" "$work/rules/foo"
  truncate -s $((64 * 1024 + 1)) "$work/rules/foo"
  PACKAGE=foo run run_rules_hand_over
  [ "$status" -eq 0 ]
  [ "$output" = "::warning::rules/foo is larger than 65536 bytes, so 'Hand over the rules' skips it" ]
  PACKAGE=../foo run run_rules_hand_over
  [ "$status" -ne 0 ]
  [ "$output" = "::error::Not a package name: ../foo" ]
}

# Adds file $3 of attempt $1 of the rules job of package $2, as publish downloads it into rules-in/
add_rules_attempt() {
  mkdir -p "$BATS_TEST_TMPDIR/ws/rules-in/$1"
  printf '%s\n' "$3" >"$BATS_TEST_TMPDIR/ws/rules-in/$1/$2"
}

# Runs the step of publish that takes the newest rules, and lists every file of handoff/rules/
run_take_rules() {
  local ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$ws"
  step_run publish "Take the newest rules" >"$BATS_TEST_TMPDIR/step.sh"
  (cd "$ws" && DATA="$ws" sh -e "$BATS_TEST_TMPDIR/step.sh") || return
  (cd "$ws/handoff/rules" && find . -type f | LC_ALL=C sort | while read -r f; do printf '%s %s\n' "$f" "$(cat "$f")"; done)
}

@test "check-updates: publish takes the rules of the newest attempt of each package" {
  local ws="$BATS_TEST_TMPDIR/ws"
  add_rules_attempt 1 foo old
  add_rules_attempt 1 bar first
  add_rules_attempt 10 foo new
  add_rules_attempt 2 foo second
  add_rules_attempt 01 baz padded
  add_rules_attempt 1 Bad upper
  echo secret >"$BATS_TEST_TMPDIR/secret"
  ln -s "$BATS_TEST_TMPDIR/secret" "$ws/rules-in/1/qux"
  truncate -s $((64 * 1024 + 1)) "$ws/rules-in/1/big"
  run run_take_rules
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' "::warning::rules-in/1/big is larger than 65536 bytes, so 'publish' skips it" './bar first' './foo new')" ]
}

@test "check-updates: publish takes no rules of an unknown size" {
  local bin="$BATS_TEST_TMPDIR/bin" ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$bin"
  printf '#!/bin/sh\nexit 1\n' >"$bin/stat"
  chmod +x "$bin/stat"
  add_rules_attempt 1 foo new
  PATH="$bin:$PATH" run run_take_rules
  [ "$status" -ne 0 ]
  [ ! -e "$ws/handoff/rules/foo" ]
}

@test "check-updates: publish takes no rules without them or through a link" {
  run run_take_rules
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -d "$BATS_TEST_TMPDIR/ws/handoff/rules" ]
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere/1"
  echo linked >"$BATS_TEST_TMPDIR/elsewhere/1/foo"
  rm -rf "$BATS_TEST_TMPDIR/ws"
  mkdir -p "$BATS_TEST_TMPDIR/ws"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$BATS_TEST_TMPDIR/ws/rules-in"
  run run_take_rules
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "run-as-builder: gives builder the files of the rules jobs in the handoff" {
  local work="$BATS_TEST_TMPDIR/work" rules="$BATS_TEST_TMPDIR/data/handoff/rules"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  mkdir -p "$rules/sub"
  printf 'version\t1.0\n' >"$rules/foo"
  echo x >"$rules/Bad"
  echo x >"$rules/sub/foo"
  truncate -s $((64 * 1024 + 1)) "$rules/big"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  ln -s "$BATS_TEST_TMPDIR/secret" "$rules/link"
  SUDO_OUT=ok run_builder_step publish "Publish updates"
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1/handoff/rules" && find . | LC_ALL=C sort' _ "$work"
  [ "$output" = $'.\n./foo' ]
  [ "$(cat "$work/handoff/rules/foo")" = $'version\t1.0' ]
}

# Publish fails a package of _rules without the file of the rules job, so _rules lists the packages of
# the jobs of rules alone
@test "check-updates: Decide lists the packages of _rules among those to prepare for the jobs of rules" {
  run run_decide_step a="new_version: 2.0.0" b="new_version: 2.0.0" c=up_to_date _rules=$'b\nc\nzz\nBad name\n../x\nb'
  [ "$status" -eq 0 ]
  [ "$output" = $'prepare=true\nwork=true\npackages=true\nprepare-matrix={"include":[{"batch":1,"packages":"a b"}]}\nslots=4\nrules=true\nto-rules=["b"]' ]
  [ "$(cat "$BATS_TEST_TMPDIR/data/statuses/_rules")" = b ]
  rm -rf "$BATS_TEST_TMPDIR/data" "$BATS_TEST_TMPDIR/ws/packages"
  run run_decide_step a="new_version: 2.0.0" _rules=c
  [ "$output" = $'prepare=true\nwork=true\npackages=true\nprepare-matrix={"include":[{"batch":1,"packages":"a"}]}\nslots=4\nrules=false\nto-rules=[]' ]
  [ ! -e "$BATS_TEST_TMPDIR/data/statuses/_rules" ]
}

@test "check-updates: Stop builder, Hand over and Drop the checkouts run nothing from the workspace" {
  local step
  for step in "Stop builder" "Hand over" "Drop the checkouts"; do
    echo "$step"
    if [[ "$step" == "Stop builder" ]]; then
      run action_run stop-builder "$step"
    elif [[ "$step" == "Hand over" ]]; then
      [ "$(step_run check "$step")" = "./aurtomator/scripts/hand-over.sh" ]
      run cat "$BATS_TEST_DIRNAME/../scripts/hand-over.sh"
    else
      run step_run prepare "$step"
    fi
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    [[ "$output" != *"./scripts/"* ]]
    [[ "$output" != *"GITHUB_OUTPUT"* ]]
    # As builder, Stop builder only signals and Hand over only reads files
    output=${output//"sudo -u builder kill -KILL -1 "/}
    [[ "${output//'sudo -u builder head -c "$(($3 + 1))" -- '/}" != *"sudo"* ]]
  done
}

# Prints the index of step $2 of job $1
step_index() {
  yq ".jobs.$1.steps | to_entries | map(select(.value.name == \"$2\")) | .[0].key" "$CHECK_UPDATES"
}

# Publish loads the keys only for packages to push, and each download takes the artifact of a job that wrote it
@test "check-updates: the key setup and the downloads of rules and statuses run on their conditions" {
  local i job name want
  local -a steps=(
    publish "Download rules" "needs.check.outputs.rules == 'true'"
    publish "Setup AUR SSH" "steps.handoff.outputs.packages == 'true'"
    publish "Setup GPG" "steps.handoff.outputs.packages == 'true'"
    image "Upload the public key" "steps.signer.outputs.key == 'true'"
    verify "Download the public key" "needs.image.outputs.signer-id != ''"
    verify "Import the public key" "needs.image.outputs.signer-id != ''"
    issues "Download statuses of check"
    "(needs.publish.result == 'skipped' || needs.publish.outputs.published-id == '') && needs.check.outputs.checked-id != ''"
    issues "Download statuses of publish" "needs.publish.result != 'skipped' && needs.publish.outputs.published-id != ''"
  )
  for ((i = 0; i < ${#steps[@]}; i += 3)); do
    job=${steps[i]} name=${steps[i + 1]} want=${steps[i + 2]}
    run yq ".jobs.$job.steps[] | select(.name == \"$name\") | .if" "$CHECK_UPDATES"
    [ "$status" -eq 0 ]
    [ "$output" = "$want" ] || {
      echo "$job: $name: $output"
      return 1
    }
  done
}

# Verify uploads its handoff before the last steps of its job, so a failed verify can leave one behind
@test "check-updates: publish downloads the handoff of a verify that succeeded" {
  run yq '.jobs.publish.steps[] | select(.name == "Download verified handoff") | .if' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" = "needs.verify.result == 'success'" ]
}

# image takes the public part out of the signing key and runs no code of others. The secrets stay repository
# secrets without the rules of an environment
@test "check-updates: only publish names the SSH key, only image and publish the signing key, and no job an environment" {
  local job exprs
  local -a job_names
  mapfile -t job_names < <(yq '.jobs | keys | .[]' "$CHECK_UPDATES")
  [ "${#job_names[@]}" -gt 5 ]
  for job in "${job_names[@]}"; do
    exprs=$(job_expressions "$CHECK_UPDATES" "$job")
    exprs=${exprs,,}
    case "$job" in
      image) exprs=${exprs//secrets.gpg_signing_key/} ;;
      verify) exprs=${exprs//secrets.aur_git_/} ;;
    esac
    if [[ "$job" == publish ]]; then
      [[ "$exprs" == *secrets.aur_ssh_key* && "$exprs" == *secrets.gpg_signing_key* ]]
    elif [[ "${exprs//secrets.gitlab_token_/}" == *secrets* ]]; then
      echo "$job: $exprs"
      return 1
    fi
  done
  run yq '[.jobs[] | select(has("environment"))] | length' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" = 0 ]
}

# Root reads what builder wrote only once no process of builder runs, and
# the post step of a checkout comes after the last step of the job
@test "check-updates: Stop builder and Hand over follow the step of builder, and the checkouts go last" {
  local job builder hand
  for job in check verify publish; do
    echo "$job"
    builder=$(yq ".jobs.$job.steps | to_entries | map(select(.value.uses == \"./aurtomator/.github/actions/run-as-builder\")) | .[0].key" "$CHECK_UPDATES")
    hand=$((builder + 2))
    # Stop builder ends every process of builder with its SSH connections, and the gpg-agent of
    # root, which outlives it, ends right after
    if [[ "$job" == publish ]]; then
      run yq -o=json -I=0 ".jobs.$job.steps[$((builder + 2))] | [.name, .if]" "$CHECK_UPDATES"
      [ "$output" = '["Stop the key agents","always()"]' ]
      hand=$((hand + 1))
    fi
    # Hand over reads nothing while a process of builder may still run
    run yq -o=json -I=0 "[.jobs.$job.steps[$((builder + 1))], .jobs.$job.steps[$hand], .jobs.$job.steps[-1]] | map([.name, .if, .id])" "$CHECK_UPDATES"
    [ "$status" -eq 0 ]
    [ "$output" = "[[\"Stop builder\",\"always() && steps.builder.outcome != 'skipped'\",\"stop\"],[\"Hand over\",\"always() && steps.stop.outcome == 'success'\",null],[\"Drop the checkouts\",\"always()\",null]]" ]
    [ "$(step_run "$job" "Hand over")" = "$(step_run check "Hand over")" ]
    [ "$(step_run "$job" "Drop the checkouts")" = "$(step_run check "Drop the checkouts")" ]
    # Nothing after the step of builder runs as builder except the kill of Stop builder and the
    # reads of Hand over
    run yq ".jobs.$job.steps[$((builder + 1)):] | .[] | select(has(\"run\")) | .run" "$CHECK_UPDATES"
    [ "$status" -eq 0 ]
    output=${output//"sudo -u builder kill -KILL -1 "/}
    [[ "${output//'sudo -u builder head -c "$(($3 + 1))" -- '/}" != *"sudo -u builder"* ]]
    run yq ".jobs.$job.steps[$((builder + 1)):] | .[] | .uses // \"\"" "$CHECK_UPDATES"
    [[ "$output" != *run-as-builder* ]]
  done
}

# Runs Drop the checkouts in a workspace that holds README.md and the git
# directory of the caller's checkout, and aurtomator/ unless it exists
run_drop_step() {
  local ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$ws/.git"
  echo "[core]" >"$ws/.git/config"
  echo "readme" >"$ws/README.md"
  if [[ ! -e "$ws/aurtomator" && ! -L "$ws/aurtomator" ]]; then
    mkdir -p "$ws/aurtomator/.git"
    echo "[core]" >"$ws/aurtomator/.git/config"
  fi
  step_run check "Drop the checkouts" >"$BATS_TEST_TMPDIR/step.sh"
  run env -C "$ws" sh -e "$BATS_TEST_TMPDIR/step.sh"
}

@test "check-updates: Drop the checkouts removes .git and aurtomator, and nothing else" {
  run_drop_step
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/ws/.git" ]
  [ ! -e "$BATS_TEST_TMPDIR/ws/aurtomator" ]
  [ "$(cat "$BATS_TEST_TMPDIR/ws/README.md")" = "readme" ]
}

@test "check-updates: Drop the checkouts removes a link named aurtomator, not what it points to" {
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere/.git" "$BATS_TEST_TMPDIR/ws"
  echo "[core]" >"$BATS_TEST_TMPDIR/elsewhere/.git/config"
  ln -s ../elsewhere "$BATS_TEST_TMPDIR/ws/aurtomator"
  run_drop_step
  [ "$status" -eq 0 ]
  [ ! -L "$BATS_TEST_TMPDIR/ws/aurtomator" ]
  [ -f "$BATS_TEST_TMPDIR/elsewhere/.git/config" ]
}

BUILDER_ACTION="$GITHUB_DIR/actions/run-as-builder/action.yml"

# builder never writes the checkout, so git there runs as root, and only in the steps
# of publish that read the branch. builder's global config holds its name and key for the AUR.
@test "check-updates: git runs only in the defer and commit steps, as root, in the checkout" {
  local job steps step line count=0 git_re='(^|[[:space:];&|(!$])git[[:space:]]' ws_git='git -c safe.directory="$PWD" '
  for job in check prepare verify publish; do
    mapfile -t steps < <(yq ".jobs.$job.steps[] | select(has(\"run\") and .name != \"Install dependencies\") | .name" "$CHECK_UPDATES")
    for step in "${steps[@]}"; do
      run step_run "$job" "$step"
      [ "$status" -eq 0 ]
      for line in "${lines[@]}"; do
        [[ ! "$line" =~ ^[[:space:]]*# && "$line" =~ $git_re ]] || continue
        echo "$job, $step: $line"
        [[ "$line" != *"sudo -u builder git config --global "* ]] || continue
        [[ "$job $step" == "publish Commit changes via API" || "$job $step" == "publish Defer packages changed during the run" ]]
        [[ "${line//"$ws_git"/}" != *"git "* ]]
        count=$((count + 1))
      done
    done
  done
  [ "$count" -gt 0 ]
  run yq '.runs.steps[] | .run' "$BUILDER_ACTION"
  [ "$status" -eq 0 ]
  [[ ! "$output" =~ $git_re ]]
}

# The workspace stays root's: builder gets its own directory, its SSH directory and its keyring
@test "check-updates: nothing gives the workspace to builder" {
  local line count=0
  run bash -c 'yq ".jobs[].steps[] | select(has(\"run\")) | .run" "$1"; yq ".runs.steps[] | .run" "$2"; cat "$3"' _ \
    "$CHECK_UPDATES" "$BUILDER_ACTION" "$BATS_TEST_DIRNAME/../scripts/copy-inputs.sh"
  [ "$status" -eq 0 ]
  for line in "${lines[@]}"; do
    [[ "$line" == *chown* && ! "$line" =~ ^[[:space:]]*# ]] || continue
    echo "$line"
    [[ "$line" == *'chown -R builder:builder "$SSH_DIR"' || "$line" == *'chown -R builder:builder "$BUILDER_GNUPG"' ||
      "$line" == *'chown -R builder:builder "$WORK"' ]]
    count=$((count + 1))
  done
  [ "$count" -eq 4 ]
}

# Prints job and step name, tab-separated, of every step that runs
# check-all.sh as builder through the run-as-builder action
builder_steps() {
  yq '.jobs | to_entries[] | .key as $job | .value.steps[] |
    select(.uses == "./aurtomator/.github/actions/run-as-builder") | $job + "\t" + .name' "$CHECK_UPDATES"
}

@test "check-updates: check-all.sh runs only through the run-as-builder action and prepare-batch.sh" {
  run run_blocks "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [[ "$output" != *"scripts/check-all.sh"* ]]
  run builder_steps
  [ "${#lines[@]}" -eq 4 ]
}

# builder parses the answers of upstreams in check, so the tokens stay with root, which parses none.
# The step and the secrets of the workflow name the variable of each host of GITLAB_HOSTS.
@test "check-updates: root fetches the GitLab tags with the GitLab tokens before builder checks" {
  local step='.jobs.check.steps[] | select(.name == "Fetch GitLab tags")' ws="$BATS_TEST_TMPDIR/ws" vars
  vars=$(bash -c 'source "$0" && for host in "${GITLAB_HOSTS[@]}"; do gitlab_token_var "$host"; done' \
    "$BATS_TEST_DIRNAME/../scripts/lib/common.sh")
  [ "$vars" = $'GITLAB_TOKEN_GITLAB_COM\nGITLAB_TOKEN_GITLAB_GNOME_ORG\nGITLAB_TOKEN_GITLAB_FREEDESKTOP_ORG\nGITLAB_TOKEN_INVENT_KDE_ORG\nGITLAB_TOKEN_SALSA_DEBIAN_ORG\nGITLAB_TOKEN_GITLAB_ARCHLINUX_ORG' ]
  run yq -r "$step | .env | to_entries | .[] | select(.value == \"\${{ secrets.\" + .key + \" }}\") | .key" "$CHECK_UPDATES"
  [ "$output" = "$vars" ]
  run yq "$step | .env | length" "$CHECK_UPDATES"
  [ "$output" = 7 ]
  run yq -r '.on.workflow_call.secrets | keys | .[] | select(test("^GITLAB_"))' "$CHECK_UPDATES"
  [ "$output" = "$vars" ]
  run yq "$step | .id" "$CHECK_UPDATES"
  [ "$output" = gitlab ]
  [ "$(step_index check "Add builder")" -lt "$(step_index check "Fetch GitLab tags")" ]
  [ "$(step_index check "Fetch GitLab tags")" -lt "$(step_index check "Check updates")" ]
  run yq '.jobs.check.steps[] | select(.name == "Check updates") | .with.gitlab' "$CHECK_UPDATES"
  [ "$output" = /data/gitlab ]
  # The seconds from the first step of the job count in the budget of the checks
  run yq '.jobs.check.steps[] | select(.name == "Check updates") | .env.AURTOMATOR_CHECK_SPENT' "$CHECK_UPDATES"
  [ "$output" = '${{ steps.gitlab.outputs.spent }}' ]
  run yq "$step | .env.JOB_START" "$CHECK_UPDATES"
  [ "$output" = '${{ steps.start.outputs.start }}' ]
  mkdir -p "$ws/aurtomator/scripts"
  printf '%s\n' 'gitlab_prefetch() { sleep 1; printf "%s\n" "$*" >"$CALLS"; }' >"$ws/aurtomator/scripts/lib.sh"
  step_run check "Fetch GitLab tags" >"$BATS_TEST_TMPDIR/step.sh"
  # Container steps without a shell run as sh -e
  run env -C "$ws" CALLS="$BATS_TEST_TMPDIR/calls" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" JOB_START=$((EPOCHSECONDS - 30)) \
    sh -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/calls")" = "/data/gitlab packages/*.yml" ]
  [[ "$(cat "$BATS_TEST_TMPDIR/output")" =~ ^spent=(3[1-3])$ ]]
}

@test "check-updates: check takes the start of the budget of the checks in its first step" {
  local now start
  [ "$(yq '.jobs.check.steps[0] | [.name, .id] | join(" ")' "$CHECK_UPDATES")" = "Start start" ]
  step_run check Start >"$BATS_TEST_TMPDIR/step.sh"
  now=$EPOCHSECONDS
  run env GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" sh -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  start=$(sed -n 's/^start=//p' "$BATS_TEST_TMPDIR/output")
  [ "$((start - now))" -ge 0 ]
  [ "$((start - now))" -le 1 ]
}

# Runs the run-as-builder action with the inputs of step $2 of job $1 in $BATS_TEST_TMPDIR/ws,
# with /data of the inputs in $BATS_TEST_TMPDIR/data and mocks of sudo, chown and git that log
# their calls; $PACKAGE_INPUT and $COMPANIONS_INPUT take the place of the inputs of the step
run_builder_step() {
  local bin="$BATS_TEST_TMPDIR/bin" ws="$BATS_TEST_TMPDIR/ws" step=".jobs.$1.steps[] | select(.name == \"$2\")" args keep readme package
  local statuses handoff companions gitlab
  local action_dir="$BATS_TEST_TMPDIR/ws/aurtomator/.github/actions/run-as-builder"
  mkdir -p "$bin" "$action_dir" "$ws/aurtomator/scripts"
  ln -sfn "$BATS_TEST_DIRNAME/../scripts/copy-inputs.sh" "$ws/aurtomator/scripts/copy-inputs.sh"
  printf '#!/bin/sh\necho "$*" >>"$CALL_LOGS/chown.log"\n' >"$bin/chown"
  printf '#!/bin/sh\necho "$*" >>"$CALL_LOGS/git.log"\n' >"$bin/git"
  rm -f "$BATS_TEST_TMPDIR/chown.log" "$BATS_TEST_TMPDIR/git.log"
  cat >"$bin/sudo" <<'EOF'
#!/usr/bin/env bash
if [[ "$1 $2 $3" == "-u builder test" ]]; then
  exit "${TEST_X_RC:-0}"
fi
# The kill of builder ends the process that LEFTOVER starts through the file it waits for
if [[ "$1 $2 $3" == "-u builder kill" ]]; then
  echo "$*" >>"$CALL_LOGS/kill.log"
  [[ -z "${STOP_FILE:-}" ]] || : >"$STOP_FILE"
  exit 0
fi
{ printf '%s cwd=%s\n' "$*" "$PWD"; env; } >>"$SUDO_LOG"
if [[ -n "${LEFTOVER:-}" && "$*" == */check-all.sh* ]]; then
  # Holds stdout until the kill of builder, or 5 s
  (for _ in $(seq 50); do [[ ! -e "$STOP_FILE" ]] || { echo stopped; exit 0; }; sleep 0.1; done; echo held) &
fi
printf '%s\n' "$SUDO_OUT"
printf '%s\n' "$SUDO_OUT" >&2
if [[ -n "${LATE_OUT:-}" ]]; then
  (exec 2>/dev/null && sleep 0.5 && printf '%s\n' "$LATE_OUT") &
  (exec >/dev/null && sleep 1 && printf '%s\n' "$LATE_OUT" >&2) &
fi
if [[ "$*" == */update-readme.sh ]]; then
  # update-readme.sh writes the README and its pages in the directory of builder
  [[ -z "${README_PAGE:-}" ]] || { mkdir -p table && echo "$README_PAGE" >table/a.md && echo table >README.md; }
  exit "${README_RC:-${SUDO_RC:-0}}"
fi
exit "${SUDO_RC:-0}"
EOF
  chmod +x "$bin/chown" "$bin/git" "$bin/sudo"
  run yq '.runs.steps[0].shell' "$BUILDER_ACTION"
  [ "$output" = "bash" ]
  yq '.runs.steps[0].run' "$BUILDER_ACTION" >"$BATS_TEST_TMPDIR/step.sh"
  args=$(yq "$step | .with.args // \"\"" "$CHECK_UPDATES")
  keep=$(yq "$step | .with[\"keep-env\"] // \"\"" "$CHECK_UPDATES")
  readme=$(yq "$step | .with.readme // \"false\"" "$CHECK_UPDATES")
  companions=$(yq "$step | .with.companions // \"false\"" "$CHECK_UPDATES")
  companions=${COMPANIONS_INPUT-$companions}
  package=$(yq "$step | .with.package // \"\"" "$CHECK_UPDATES")
  # shellcheck disable=SC2016
  package=${package//'${{ matrix.package }}'/${MATRIX_PACKAGE-foo}}
  package=${PACKAGE_INPUT-$package}
  statuses=$(yq "$step | .with.statuses // \"\"" "$CHECK_UPDATES")
  handoff=$(yq "$step | .with.handoff // \"\"" "$CHECK_UPDATES")
  gitlab=$(yq "$step | .with.gitlab // \"\"" "$CHECK_UPDATES")
  statuses=${statuses/#\/data\//$BATS_TEST_TMPDIR/data/}
  handoff=${handoff/#\/data\//$BATS_TEST_TMPDIR/data/}
  gitlab=${gitlab/#\/data\//$BATS_TEST_TMPDIR/data/}
  rm -f "$SUDO_LOG"
  run env -C "$ws" PATH="$bin:$PATH" GITHUB_WORKSPACE="$ws" CALL_LOGS="$BATS_TEST_TMPDIR" \
    GITHUB_ACTION_PATH="${ACTION_PATH:-$action_dir}" SUDO_LOG="$SUDO_LOG" TEST_X_RC="${TEST_X_RC:-0}" \
    ARGS="$args" KEEP_ENV="$keep" PACKAGE="$package" README_TOO="$readme" COMPANIONS="$companions" WORK="$BATS_TEST_TMPDIR/work" \
    STATUSES="$statuses" HANDOFF="$handoff" GITLAB_ANSWERS="$gitlab" bash --noprofile --norc -eo pipefail "$BATS_TEST_TMPDIR/step.sh"
}

# Prints the command lines that sudo recorded, without the environments
sudo_commands() {
  grep -E ' cwd=/' "$SUDO_LOG"
}

@test "check-updates: each builder step runs check-all.sh in its mode, with only the variables it needs" {
  local expected entry job name code="$BATS_TEST_TMPDIR/ws/aurtomator/scripts" work="$BATS_TEST_TMPDIR/work" tab=$'\t'
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  expected=(
    "check${tab}Check updates${tab}--preserve-env=GITHUB_REPOSITORY,GITHUB_TOKEN,GITHUB_RUN_NUMBER,AURTOMATOR_CHECK_SPENT,AURTOMATOR_GITLAB_ANSWERS,AURTOMATOR_README_BUDGET -u builder $code/check-all.sh --rules-later cwd=$work${tab}--preserve-env=GITHUB_REPOSITORY -u builder timeout --kill-after=10 180 $code/update-readme.sh cwd=$work"
    "rules${tab}Run the requires rules${tab}--preserve-env=GITHUB_REPOSITORY -u builder $code/check-all.sh --rules rules cwd=$work${tab}"
    "verify${tab}Verify checksums${tab}--preserve-env=GITHUB_REPOSITORY,GITHUB_TOKEN,GITHUB_RUN_NUMBER,GPG_KEY_ID,GIT_AUTHOR_NAME,GIT_AUTHOR_EMAIL -u builder $code/check-all.sh --verify handoff cwd=$work${tab}"
    "publish${tab}Publish updates${tab}--preserve-env=GITHUB_REPOSITORY,GITHUB_RUN_NUMBER,GPG_KEY_ID,GIT_AUTHOR_NAME,GIT_AUTHOR_EMAIL,AURTOMATOR_PUBLISH_DEADLINE,AURTOMATOR_README_BUDGET -u builder $code/check-all.sh --publish handoff cwd=$work${tab}--preserve-env=GITHUB_REPOSITORY -u builder timeout --kill-after=10 180 $code/update-readme.sh cwd=$work"
  )
  for entry in "${expected[@]}"; do
    IFS=$'\t' read -r job name want readme <<<"$entry"
    echo "$job: $name"
    rm -rf "$BATS_TEST_TMPDIR/work"
    SUDO_OUT=ok run_builder_step "$job" "$name"
    [ "$status" -eq 0 ]
    run sudo_commands
    [ "${lines[0]}" = "$want" ]
    [ "${lines[1]:-}" = "$readme" ]
    [ "${#lines[@]}" -le 2 ]
  done
}

# PKGBUILD code can leave a process that holds the pipe of the step, and cat and the token would
# wait for it until the job ends
@test "run-as-builder: ends the processes of builder after check-all.sh, before the token" {
  local i stopped=-1 token=-1
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  STOP_FILE="$BATS_TEST_TMPDIR/stopped" LEFTOVER=1 SUDO_OUT=ok run_builder_step rules "Run the requires rules"
  [ "$status" -eq 0 ]
  for i in "${!lines[@]}"; do
    [[ "${lines[i]}" != stopped ]] || stopped=$i
    [[ ! "${lines[i]}" =~ ^::[0-9a-f]{32}::$ ]] || token=$i
  done
  [ "$stopped" -ge 0 ]
  [ "$token" -gt "$stopped" ]
  [[ "$output" != *held* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/kill.log")" = "-u builder kill -KILL -1" ]
}

@test "run-as-builder: runs update-readme.sh only after a successful check-all.sh" {
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  SUDO_OUT=boom SUDO_RC=3 run_builder_step check "Check updates"
  [ "$status" -eq 3 ]
  run sudo_commands
  [ "${#lines[@]}" -eq 1 ]
  [[ "${lines[0]}" == *"/check-all.sh --rules-later cwd="* ]]
}

# update-readme.sh ends with 3 when it leaves README.md as it is, and the step warns after
# the token, where the runner reads workflow commands again
@test "run-as-builder: warns and goes on when update-readme.sh leaves the README as it is" {
  local i resumed=-1 warned=-1
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  SUDO_OUT=ok README_RC=3 run_builder_step check "Check updates"
  [ "$status" -eq 0 ]
  for i in "${!lines[@]}"; do
    [[ ! "${lines[i]}" =~ ^::[0-9a-f]{32}::$ ]] || resumed=$i
    [[ "${lines[i]}" != "::warning::'README.md' stays as it is"* ]] || warned=$i
  done
  ((resumed >= 0 && warned > resumed))
  # The step refuses a directory of builder that an earlier step left
  rm -rf "$BATS_TEST_TMPDIR/work"
  SUDO_OUT=ok README_RC=1 run_builder_step check "Check updates"
  [ "$status" -eq 1 ]
  [[ "$output" != *"::warning::"* && "$output" != *"exists already"* ]]
  # timeout ends with 124 past the share of the README, which check-all.sh left out of its loop
  rm -rf "$BATS_TEST_TMPDIR/work"
  SUDO_OUT=ok README_RC=124 run_builder_step publish "Publish updates"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::'update-readme.sh' ran out of its 180 s in this run"* ]]
}

# The commit removes the pages that a run with a README did not write. update-readme.sh ends with 3
# before its pages, and a script killed in the middle of them leaves the README of the checkout.
@test "run-as-builder: hands over no README and no page of an update-readme.sh that failed or ran out of time" {
  local rc
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  mkdir -p "$BATS_TEST_TMPDIR/ws"
  echo checkout >"$BATS_TEST_TMPDIR/ws/README.md"
  SUDO_OUT=ok README_RC=3 run_builder_step check "Check updates"
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/work/README.md" ]
  for rc in 124 137; do
    rm -rf "$BATS_TEST_TMPDIR/work"
    SUDO_OUT=ok README_RC=$rc README_PAGE="half a page" run_builder_step check "Check updates"
    [ "$status" -eq 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/work/README.md" ]
    [ ! -e "$BATS_TEST_TMPDIR/work/table" ]
  done
  rm -rf "$BATS_TEST_TMPDIR/work"
  SUDO_OUT=ok README_PAGE="whole page" run_builder_step check "Check updates"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/work/table/a.md")" = "whole page" ]
  [ "$(cat "$BATS_TEST_TMPDIR/work/README.md")" = table ]
}

@test "run-as-builder: gives builder its own directory and runs no git" {
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  SUDO_OUT=ok run_builder_step check "Check updates"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/chown.log")" = "-R builder:builder $BATS_TEST_TMPDIR/work" ]
  [ "$(stat -c %a "$BATS_TEST_TMPDIR/work")" = "700" ]
  [ ! -e "$BATS_TEST_TMPDIR/git.log" ]
}

# Writes the inputs that a job hands to builder into the workspace and into
# $BATS_TEST_TMPDIR/data, with files of other names and links beside them
make_builder_inputs() {
  local ws="$BATS_TEST_TMPDIR/ws" st="$BATS_TEST_TMPDIR/data/status" ho="$BATS_TEST_TMPDIR/data/handoff"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  mkdir -p "$ws/packages/sub" "$st" "$ho/prepared/foo" "$ho/status"
  echo "name: foo" >"$ws/packages/foo.yml"
  echo "name: _x" >"$ws/packages/_x.yml"
  echo "notes" >"$ws/packages/notes.txt"
  echo "name: x" >"$ws/packages/sub/x.yml"
  echo "name: bad" >"$ws/packages/bad name.yml"
  ln -s "$BATS_TEST_TMPDIR/secret" "$ws/packages/link.yml"
  echo "readme" >"$ws/README.md"
  echo "other" >"$ws/other.md"
  echo "new_version: 2.0" >"$st/foo"
  echo "newer: 0.9.0" >"$st/_upstream"
  echo "x" >"$st/.hidden"
  echo "x" >"$st/-dash"
  ln -s "$BATS_TEST_TMPDIR/secret" "$st/link"
  echo pkgbuild >"$ho/prepared/foo/PKGBUILD"
  echo srcinfo >"$ho/prepared/foo/.SRCINFO"
  echo base >"$ho/prepared/foo/base"
  echo notes >"$ho/prepared/foo/notes.txt"
  ln -s "$BATS_TEST_TMPDIR/secret" "$ho/prepared/foo/link"
  echo "update_failed: boom" >"$ho/status/foo"
  echo foo >"$ho/status/_unverified"
  printf 'foo\t1\tsha256sums\tx\t1\t2\n' >"$ho/status/_moved"
  echo x >"$ho/status/_other"
  mkdir -p "$ho/status/sub" "$ho/prepared/foo/status" "$ho/prepared/xstatus"
  echo x >"$ho/status/sub/x"
  echo x >"$ho/prepared/foo/status/x"
  echo x >"$ho/prepared/xstatus/x"
  echo other >"$ho/other"
}

@test "run-as-builder: copies the regular files of the expected names into the directory of builder" {
  local work="$BATS_TEST_TMPDIR/work"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  echo log >"$BATS_TEST_TMPDIR/data/handoff/prepared/foo/aur-log"
  SUDO_OUT=ok run_builder_step publish "Publish updates"
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1" && find . -mindepth 1 | LC_ALL=C sort' _ "$work"
  [ "$output" = "$(printf '%s\n' ./.status ./.status/_upstream ./.status/foo ./README.md ./handoff ./handoff/prepared \
    ./handoff/prepared/foo ./handoff/prepared/foo/.SRCINFO ./handoff/prepared/foo/PKGBUILD ./handoff/prepared/foo/aur-log ./handoff/prepared/foo/base \
    ./handoff/status ./handoff/status/_moved ./handoff/status/_unverified ./handoff/status/foo ./packages ./packages/foo.yml \
    ./packages/link.yml)" ]
  [ "$(cat "$work/packages/foo.yml")" = "name: foo" ]
  [ "$(cat "$work/handoff/status/foo")" = "update_failed: boom" ]
  [ "$(stat -c %a "$work/handoff/prepared/foo/PKGBUILD")" = "644" ]
}

@test "run-as-builder: gives builder the host of each failed update within 256 bytes" {
  local work="$BATS_TEST_TMPDIR/work" ho="$BATS_TEST_TMPDIR/data/handoff"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  mkdir -p "$ho/hosts/sub"
  echo aur.archlinux.org >"$ho/hosts/foo"
  printf '%0257d' 0 >"$ho/hosts/bar"
  echo x | tee "$ho/hosts/_x" "$ho/hosts/sub/x" >/dev/null
  ln -s "$BATS_TEST_TMPDIR/secret" "$ho/hosts/baz"
  SUDO_OUT=ok run_builder_step verify "Verify checksums"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoff/hosts/bar is larger than 256 bytes"* ]]
  run bash -c 'cd "$1/handoff" && find hosts -type f' _ "$work"
  [ "$output" = hosts/foo ]
  [ "$(cat "$work/handoff/hosts/foo")" = aur.archlinux.org ]
}

# verify gets no status/ from a prepare in which no update failed
@test "run-as-builder: copies a handoff without statuses" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  rm -r "$BATS_TEST_TMPDIR/data/handoff/status"
  SUDO_OUT=ok run_builder_step verify "Verify checksums"
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1/handoff" && find . -type f | LC_ALL=C sort' _ "$work"
  [ "$output" = $'./prepared/foo/.SRCINFO\n./prepared/foo/PKGBUILD\n./prepared/foo/base' ]
}

@test "run-as-builder: copies no status and no handoff file larger than its limit" {
  local work="$BATS_TEST_TMPDIR/work" data="$BATS_TEST_TMPDIR/data"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  truncate -s $((1024 * 1024 + 1)) "$data/handoff/prepared/foo/PKGBUILD"
  printf '%064d\n' 0 >"$data/handoff/prepared/foo/base"
  truncate -s $((64 * 1024 + 1)) "$data/handoff/status/foo"
  truncate -s $((16 * 1024 * 1024 + 1)) "$data/status/foo"
  SUDO_OUT=ok run_builder_step verify "Verify checksums"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoff/prepared/foo/PKGBUILD is larger than 1048576 bytes"* ]]
  [[ "$output" == *"::warning::handoff/prepared/foo/base is larger than 64 bytes"* ]]
  [[ "$output" == *"::warning::handoff/status/foo is larger than 65536 bytes"* ]]
  [[ "$output" == *"::warning::.status/foo is larger than 16777216 bytes"* ]]
  run bash -c 'cd "$1" && find . -type f | LC_ALL=C sort' _ "$work"
  [ "$output" = "$(printf '%s\n' ./.status/_upstream ./README.md ./handoff/prepared/foo/.SRCINFO \
    ./handoff/status/_moved ./handoff/status/_unverified ./packages/foo.yml)" ]
}

# The echo here fails on the limit of base, 64 bytes
@test "run-as-builder: gives builder no cut file when the limit of a file cannot be read" {
  local work="$BATS_TEST_TMPDIR/work"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  echo() {
    [[ "$*" != 64 ]] && builtin echo "$@"
  }
  export -f echo
  SUDO_OUT=ok run_builder_step verify "Verify checksums"
  unset -f echo
  [ "$status" -ne 0 ]
  [ ! -e "$work/handoff/prepared/foo/base" ]
}

@test "run-as-builder: gives builder the key files of keys/pgp within 64 KiB" {
  local work="$BATS_TEST_TMPDIR/work"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  make_key_files "$BATS_TEST_TMPDIR/data/handoff"
  SUDO_OUT=ok run_builder_step verify "Verify checksums"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoff/prepared/foo/keys/pgp/89ABCDEF0123456789ABCDEF0123456789ABCDEF.asc is larger than 65536 bytes"* ]]
  run bash -c 'cd "$1/handoff/prepared/foo" && find . -path "./keys/*" -type f | LC_ALL=C sort' _ "$work"
  [ "$output" = "$KEYS_TAKEN" ]
}

# verify trusts the AUR commits of these keys
@test "run-as-builder: gives builder the key files of maintainers/ named by their fingerprints within 64 KiB" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" good=0123456789ABCDEF0123456789ABCDEF01234567
  local long=ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  mkdir -p "$ws/maintainers/0000000000000000000000000000000000000000.asc" "$BATS_TEST_TMPDIR/keys"
  echo key >"$ws/maintainers/$good.asc"
  echo key >"$ws/maintainers/$long.asc"
  echo key >"$ws/maintainers/${long:0:50}.asc"
  echo key >"$ws/maintainers/${good,,}.asc"
  echo key >"$ws/maintainers/notes.txt"
  truncate -s 65537 "$ws/maintainers/89ABCDEF0123456789ABCDEF0123456789ABCDEF.asc"
  ln -s "$BATS_TEST_TMPDIR/secret" "$ws/maintainers/FEDCBA9876543210FEDCBA9876543210FEDCBA98.asc"
  SUDO_OUT=ok run_builder_step publish "Publish updates"
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1" && find maintainers | LC_ALL=C sort' _ "$work"
  [ "$output" = $'maintainers\nmaintainers/'"$good.asc"$'\nmaintainers/'"$long.asc" ]
  [ "$(stat -c %a "$work/maintainers/$good.asc")" = 644 ]
  rm -rf "$work"
  mv "$ws/maintainers/$good.asc" "$BATS_TEST_TMPDIR/keys/"
  rm -rf "$ws/maintainers"
  ln -s "$BATS_TEST_TMPDIR/keys" "$ws/maintainers"
  SUDO_OUT=ok run_builder_step publish "Publish updates"
  [ "$status" -eq 0 ]
  [ ! -e "$work/maintainers" ]
}

@test "run-as-builder: gives builder the first 256 key files of maintainers/ by name" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" i
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  mkdir -p "$ws/maintainers"
  for ((i = 1; i <= 256; i++)); do
    echo key >"$ws/maintainers/$(printf '%040X' "$i").asc"
  done
  SUDO_OUT=ok run_builder_step publish "Publish updates"
  [ "$status" -eq 0 ]
  [ "$(find "$work/maintainers" -type f | wc -l)" -eq 256 ]
  [[ "$output" != *"::warning::maintainers"* ]]
  rm -rf "$work"
  echo key >"$ws/maintainers/$(printf '%040X' 257).asc"
  echo key >"$ws/maintainers/$(printf '%040X' 0).asc"
  SUDO_OUT=ok run_builder_step publish "Publish updates"
  [ "$status" -eq 0 ]
  [ "$(find "$work/maintainers" -type f | wc -l)" -eq 256 ]
  [ -f "$work/maintainers/$(printf '%040X' 0).asc" ]
  [ ! -e "$work/maintainers/$(printf '%040X' 256).asc" ]
  [ ! -e "$work/maintainers/$(printf '%040X' 257).asc" ]
  [[ "$output" == *"::warning::maintainers holds 258 key files"* ]]
}

@test "run-as-builder: gives builder no key file of a package past 32 files or 256 KiB" {
  local work="$BATS_TEST_TMPDIR/work" handoff="$BATS_TEST_TMPDIR/data/handoff"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  make_many_keys "$handoff" 32 8192
  SUDO_OUT=ok run_builder_step verify "Verify checksums"
  [ "$status" -eq 0 ]
  [ "$(find "$work/handoff/prepared/foo/keys/pgp" -type f | wc -l)" -eq 32 ]
  [[ "$output" != *"key files of"* ]]

  rm -rf "$work"
  make_many_keys "$handoff" 33 8
  SUDO_OUT=ok run_builder_step verify "Verify checksums"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoff/prepared/foo/keys/pgp holds 33 key files of 264 bytes, past 32 files or 262144 bytes, so 'builder' gets none of them"* ]]
  [ ! -e "$work/handoff/prepared/foo/keys" ]
  [ -f "$work/handoff/prepared/foo/PKGBUILD" ]

  rm -rf "$work" "$handoff/prepared/foo/keys"
  make_many_keys "$handoff" 5 52429
  SUDO_OUT=ok run_builder_step verify "Verify checksums"
  [ "$status" -eq 0 ]
  [[ "$output" == *"holds 5 key files of 262145 bytes, past 32 files or 262144 bytes"* ]]
  [ ! -e "$work/handoff/prepared/foo/keys" ]
}

@test "run-as-builder: copies nothing from an input that is a link" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" input
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  for input in ws/packages data/status data/handoff ws/README.md; do
    mv "$BATS_TEST_TMPDIR/$input" "$BATS_TEST_TMPDIR/real-${input##*/}"
    ln -s "$BATS_TEST_TMPDIR/real-${input##*/}" "$BATS_TEST_TMPDIR/$input"
  done
  SUDO_OUT=ok run_builder_step verify "Verify checksums"
  [ "$status" -eq 0 ]
  [ -d "$work" ]
  [ -z "$(ls -A "$work")" ]
}

# Root fetched the answers of GitLab with the GitLab tokens, and each is named by the SHA-256 of its URL
@test "run-as-builder: gives builder the GitLab answers named by 64 hex digits alone" {
  local work="$BATS_TEST_TMPDIR/work" gl="$BATS_TEST_TMPDIR/data/gitlab" key big
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  key=$(printf 'a%.0s' {1..64})
  big=$(printf 'c%.0s' {1..64})
  mkdir -p "$gl/$(printf 'd%.0s' {1..64})"
  echo '[]' >"$gl/$key"
  echo '[]' >"$gl/${key}0"
  echo '[]' >"$gl/.part.x"
  ln -s "$BATS_TEST_TMPDIR/secret" "$gl/$(printf 'b%.0s' {1..64})"
  truncate -s $((16 * 1024 * 1024 + 1)) "$gl/$big"
  SUDO_OUT=ok run_builder_step check "Check updates"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::.gitlab/$big is larger than 16777216 bytes"* ]]
  run bash -c 'cd "$1/.gitlab" && find . -mindepth 1' _ "$work"
  [ "$output" = "./$key" ]
  [ "$(stat -c %a "$work/.gitlab/$key")" = 644 ]
  # gitlab_api reads the answers from the directory this variable names alone
  grep -qx "AURTOMATOR_GITLAB_ANSWERS=$work/.gitlab" "$SUDO_LOG"
  rm -rf "$work"
  SUDO_OUT=ok run_builder_step verify "Verify checksums"
  [ "$status" -eq 0 ]
  run ! grep -q AURTOMATOR_GITLAB_ANSWERS "$SUDO_LOG"
}

# check-all.sh and update-readme.sh then fail the YAML by its file name, so its issues stay open
@test "run-as-builder: gives builder a package YAML that is a link as a link to itself" {
  local work="$BATS_TEST_TMPDIR/work"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  ln -s "$BATS_TEST_TMPDIR/secret" "$BATS_TEST_TMPDIR/ws/packages/bad link.yml"
  SUDO_OUT=ok run_builder_step check "Check updates"
  [ "$status" -eq 0 ]
  [ -L "$work/packages/link.yml" ]
  [ "$(readlink "$work/packages/link.yml")" = link.yml ]
  [ ! -L "$work/packages/bad link.yml" ]
  [ ! -e "$work/packages/bad link.yml" ]
  run grep -rl secret "$work"
  [ "$status" -eq 1 ]
}

# Pull requests can commit .status/ and handoff/, which the jobs never read
@test "run-as-builder: takes no status and no handoff from the checkout" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" entry
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  rm -rf "$BATS_TEST_TMPDIR/data"
  mkdir -p "$ws/.status" "$ws/handoff/prepared/foo" "$BATS_TEST_TMPDIR/data/status" "$BATS_TEST_TMPDIR/data/handoff"
  printf 'foo\n' >"$ws/.status/_deferred"
  echo "new_version: 2.0" >"$ws/.status/foo"
  echo pkgbuild >"$ws/handoff/prepared/foo/PKGBUILD"
  for entry in "check:Check updates" "prepare:Prepare updates" "verify:Verify checksums" "publish:Publish updates"; do
    echo "$entry"
    rm -rf "$work"
    SUDO_OUT=ok run_builder_step "${entry%%:*}" "${entry#*:}"
    [ "$status" -eq 0 ]
    [ ! -e "$work/.status" ]
    [ ! -e "$work/handoff" ]
  done
}

@test "run-as-builder: gives builder the files of one package when the input names it" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  echo "name: bar" >"$ws/packages/bar.yml"
  echo "new_version: 3.0" >"$BATS_TEST_TMPDIR/data/status/bar"
  printf 'foo\t2.0-x\nbar\t3.0-x\n' >"$BATS_TEST_TMPDIR/data/status/_assets"
  printf 'foo\t2.0\taarch64\t\nbar\t3.0\t\t\n' >"$BATS_TEST_TMPDIR/data/status/_arches"
  printf 'bar\tnotice\tNote\n' >"$BATS_TEST_TMPDIR/data/status/_alerts"
  PACKAGE_INPUT=foo COMPANIONS_INPUT=false SUDO_OUT=ok run_builder_step rules "Run the requires rules"
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1" && find . -mindepth 1 | LC_ALL=C sort' _ "$work"
  [ "$output" = "$(printf '%s\n' ./.status ./.status/_alerts ./.status/_arches ./.status/_assets ./.status/_upstream ./.status/foo ./packages ./packages/foo.yml)" ]
  [ ! -s "$work/.status/_alerts" ]
}

# The requires rules read upstream.pin_from of the other packages, whose companion pins they apply
@test "run-as-builder: gives the rules job the YAMLs of the other packages and no status of theirs" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  echo "name: bar" >"$ws/packages/bar.yml"
  echo "new_version: 3.0" >"$BATS_TEST_TMPDIR/data/status/bar"
  MATRIX_PACKAGE=foo SUDO_OUT=ok run_builder_step rules "Run the requires rules"
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1" && find . -mindepth 1 | LC_ALL=C sort' _ "$work"
  [ "$output" = "$(printf '%s\n' ./.status ./.status/_upstream ./.status/foo ./packages ./packages/bar.yml ./packages/foo.yml)" ]
  [ "$(cat "$work/packages/bar.yml")" = "name: bar" ]
  run yq -o=json -I=0 '[.jobs | to_entries[] | select([.value.steps[] | select(.with.companions)] | length > 0) | .key]' "$CHECK_UPDATES"
  [ "$output" = '["rules"]' ]
  [ "$(yq '.jobs.rules.steps[] | select(.name == "Run the requires rules") | .with.companions' "$CHECK_UPDATES")" = true ]
}

# PKGBUILD code of the package runs as builder in prepare
@test "run-as-builder: gives builder only the lines of its package in _arches, _assets, _alerts and _sources" {
  local work="$BATS_TEST_TMPDIR/work"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  printf 'foo\t2.0-x\nbar\t3.0-x\nfoo2\t4.0-x\n' >"$BATS_TEST_TMPDIR/data/status/_assets"
  printf 'bar\t3.0\t\t\nfoo\t2.0\taarch64\t\n' >"$BATS_TEST_TMPDIR/data/status/_arches"
  printf 'bar\thold\tSplit package\nfoo\tnotice\tRead the notes\nfoo2\tnotice\tOther\n' >"$BATS_TEST_TMPDIR/data/status/_alerts"
  printf 'bar\tb\t\t\tv3\to/r\t\t\t\nfoo\tf\t\taccept\tv2\to/r\t\t\ta.tar.gz\n' >"$BATS_TEST_TMPDIR/data/status/_sources"
  PACKAGE_INPUT=foo COMPANIONS_INPUT=false SUDO_OUT=ok run_builder_step rules "Run the requires rules"
  [ "$status" -eq 0 ]
  [ "$(cat "$work/.status/_assets")" = $'foo\t2.0-x' ]
  [ "$(cat "$work/.status/_arches")" = $'foo\t2.0\taarch64\t' ]
  [ "$(cat "$work/.status/_alerts")" = $'foo\tnotice\tRead the notes' ]
  [ "$(cat "$work/.status/_sources")" = $'foo\tf\t\taccept\tv2\to/r\t\t\ta.tar.gz' ]
  [ "$(stat -c %a "$work/.status/_assets" "$work/.status/_arches" "$work/.status/_alerts" "$work/.status/_sources")" = $'644\n644\n644\n644' ]
}

# awk compares two fields that look like numbers as numbers, and 1e2 and 100 are both 100
@test "run-as-builder: gives builder no line of a package that awk reads as the same number" {
  local work="$BATS_TEST_TMPDIR/work"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  printf '100\t9.9-z\n1e2\t2.0-x\n' >"$BATS_TEST_TMPDIR/data/status/_assets"
  PACKAGE_INPUT=1e2 COMPANIONS_INPUT=false SUDO_OUT=ok run_builder_step rules "Run the requires rules"
  [ "$status" -eq 0 ]
  [ "$(cat "$work/.status/_assets")" = $'1e2\t2.0-x' ]
}

@test "run-as-builder: copies nothing of one package through a link" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" input
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  make_builder_inputs
  for input in ws/packages data/status; do
    mv "$BATS_TEST_TMPDIR/$input" "$BATS_TEST_TMPDIR/real-${input##*/}"
    ln -s "$BATS_TEST_TMPDIR/real-${input##*/}" "$BATS_TEST_TMPDIR/$input"
  done
  PACKAGE_INPUT=foo COMPANIONS_INPUT=false SUDO_OUT=ok run_builder_step rules "Run the requires rules"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$work")" ]
}

@test "run-as-builder: refuses a package that is no package name" {
  local name
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  for name in '../x' 'a b' '.x' '-x'; do
    echo "$name"
    rm -rf "$BATS_TEST_TMPDIR/work"
    PACKAGE_INPUT="$name" SUDO_OUT=ok run_builder_step check "Check updates"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::Not a package name: $name"* ]]
    [ ! -e "$BATS_TEST_TMPDIR/work" ]
    [ ! -e "$SUDO_LOG" ]
  done
}

# Directories left by an earlier step could hold files that builder chose
@test "run-as-builder: refuses a directory of builder that exists already" {
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  mkdir -p "$BATS_TEST_TMPDIR/work"
  SUDO_OUT=ok run_builder_step check "Check updates"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::$BATS_TEST_TMPDIR/work exists already"* ]]
  [ ! -e "$SUDO_LOG" ]
  rmdir "$BATS_TEST_TMPDIR/work"
  ln -s "$BATS_TEST_TMPDIR/missing" "$BATS_TEST_TMPDIR/work"
  SUDO_OUT=ok run_builder_step check "Check updates"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::$BATS_TEST_TMPDIR/work exists already"* ]]
  [ ! -e "$SUDO_LOG" ]
}

@test "run-as-builder: stops when builder cannot run check-all.sh" {
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  TEST_X_RC=1 SUDO_OUT=ok run_builder_step check "Check updates"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'builder' cannot run $BATS_TEST_TMPDIR/ws/aurtomator/scripts/check-all.sh"* ]]
  [[ "$output" != *"::stop-commands::"* ]]
  [ ! -e "$SUDO_LOG" ]
}

# Wrong GITHUB_ACTION_PATH values fail the step before it stops the workflow
# commands and before builder runs anything
@test "run-as-builder: fails at once when its checkout is missing" {
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  ACTION_PATH="$BATS_TEST_TMPDIR/missing/.github/actions/run-as-builder" SUDO_OUT=ok \
    run_builder_step check "Check updates"
  [ "$status" -eq 1 ]
  [[ "$output" != *"::stop-commands::"* ]]
  [ ! -e "$SUDO_LOG" ]
}

@test "check-updates: no line of builder reaches the runner as a command" {
  local steps step token runs
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  mapfile -t steps < <(builder_steps)
  [ "${#steps[@]}" -eq 4 ]
  for step in "${steps[@]}"; do
    echo "$step"
    rm -rf "$BATS_TEST_TMPDIR/work"
    runs=1
    [ "$(yq ".jobs.${step%%$'\t'*}.steps[] | select(.name == \"${step#*$'\t'}\") | .with.readme // \"false\"" "$CHECK_UPDATES")" = false ] || runs=2
    SUDO_OUT=$'::add-mask::true\nfatal: ##[add-mask]true' LATE_OUT="::error::late" \
      run_builder_step "${step%%$'\t'*}" "${step#*$'\t'}"
    [ "$status" -eq 0 ]
    # stop, then for each run two lines on stdout, two on stderr and the
    # late lines, then resume
    [ "${#lines[@]}" -eq $((2 + 6 * runs)) ]
    [[ "${lines[0]}" =~ ^::stop-commands::([0-9a-f]{32})$ ]]
    token="${BASH_REMATCH[1]}"
    [ "${lines[-3]}" = "::error::late" ]
    [ "${lines[-2]}" = "::error::late" ]
    [ "${lines[-1]}" = "::$token::" ]
    run grep -c -F "$token" "$SUDO_LOG"
    [ "$output" = "0" ]
  done
}

@test "check-updates: a failing builder run fails its step and resumes commands" {
  local steps step
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  mapfile -t steps < <(builder_steps)
  [ "${#steps[@]}" -eq 4 ]
  for step in "${steps[@]}"; do
    echo "$step"
    rm -rf "$BATS_TEST_TMPDIR/work"
    SUDO_OUT="boom" SUDO_RC=3 run_builder_step "${step%%$'\t'*}" "${step#*$'\t'}"
    [ "$status" -eq 3 ]
    [[ "${lines[-1]}" =~ ^::[0-9a-f]{32}::$ ]]
  done
}

# check takes the start of its budget and requires a branch before it installs anything, publish takes
# its deadline, and the action of Add builder comes with the checkout of aurtomator
@test "check-updates: check, rules, verify and publish install first and check out before Add builder" {
  local job first
  for job in check rules verify publish; do
    echo "$job"
    first=0
    [[ "$job" != publish ]] || first=1
    [[ "$job" != check ]] || first=2
    run yq ".jobs.$job.steps[$first].name" "$CHECK_UPDATES"
    [ "$output" = "Install dependencies" ]
    [ "$(step_index "$job" Checkout)" -lt "$(step_index "$job" "Add builder")" ]
  done
}

@test "check-updates: only Add builder and the image of prepare add a user, builder with the uid 2000 and no subordinate ids" {
  local file
  # has() does not follow an alias, so explode() writes out each one first
  run yq 'explode(.) | .jobs | to_entries[] | .key as $job | .value.steps[] | select(has("run")) |
    select(.run | test("useradd")) | $job + ": " + .name' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" = "prepare: Install dependencies" ]
  run step_run prepare "Install dependencies"
  [ "$(grep -v '^[[:space:]]*#' <<<"$output" | grep -oE 'useradd [^|]*builder')" = \
    $'useradd -m -u 2000 -g 2000 -K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0 builder\nuseradd -M -U -u 2000 -s /usr/sbin/nologin -K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0 builder' ]
  for file in "$GITHUB_DIR"/actions/*/action.yml; do
    run yq '.runs.steps[] | select(has("run")) | .run' "$file"
    if [[ "$file" == */add-builder/action.yml ]]; then
      [ "$(grep -v '^[[:space:]]*#' <<<"$output" | grep useradd)" = "useradd -m -u 2000 -K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0 builder" ]
    else
      [ "$(grep -v '^[[:space:]]*#' <<<"$output" | grep -c useradd)" -eq 0 ]
    fi
  done
}

# Runs the Add builder step with $RUNNER_TEMP set to /__w/_temp; useradd and find log to $CALLS,
# id prints $BUILDER_UID and stat prints $TEMP_OWNER as the owner of $RUNNER_TEMP
run_add_builder_step() {
  local bin="$BATS_TEST_TMPDIR/bin"
  CALLS="$BATS_TEST_TMPDIR/calls"
  mkdir -p "$bin" "$CALLS"
  printf '#!/bin/sh\necho "$*" >>"$CALLS/useradd"\nexit "$USERADD_RC"\n' >"$bin/useradd"
  printf '#!/bin/sh\n[ "$*" = "-u builder" ] && echo "$BUILDER_UID"\n' >"$bin/id"
  printf '#!/bin/sh\n[ "$*" = "-c %%u $RUNNER_TEMP" ] && [ "$STAT_RC" = 0 ] && echo "$TEMP_OWNER"\nexit "$STAT_RC"\n' >"$bin/stat"
  printf '#!/bin/sh\necho "$*" >>"$CALLS/find"\n[ -z "$FOUND" ] || echo "$FOUND"\nexit "$FIND_RC"\n' >"$bin/find"
  chmod +x "$bin/useradd" "$bin/id" "$bin/stat" "$bin/find"
  action_run add-builder "Add builder" >"$BATS_TEST_TMPDIR/step.sh"
  run env PATH="$bin:$PATH" CALLS="$CALLS" RUNNER_TEMP=/__w/_temp USERADD_RC="${USERADD_RC:-0}" \
    BUILDER_UID="${BUILDER_UID:-2000}" TEMP_OWNER="${TEMP_OWNER:-1001}" STAT_RC="${STAT_RC:-0}" FOUND="${FOUND:-}" \
    FIND_RC="${FIND_RC:-0}" sh -e "$BATS_TEST_TMPDIR/step.sh"
}

@test "check-updates: Add builder adds builder with the uid 2000 when it owns no file of the runner" {
  run_add_builder_step
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$CALLS/useradd")" = "-m -u 2000 -K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0 builder" ]
  # Close files to builder closes the tool cache, so the search reads /__t and nothing under it
  [ "$(cat "$CALLS/find")" = "/__w /__e /__t ( -user builder -o -group builder ) -print -quit -o -path /__t -prune" ]
}

@test "check-updates: Add builder fails when the uid of builder is taken" {
  USERADD_RC=4 run_add_builder_step
  [ "$status" -ne 0 ]
  [ ! -e "$CALLS/find" ]
}

@test "check-updates: Add builder fails when builder has the uid of the owner of the runner temp" {
  BUILDER_UID=1001 TEMP_OWNER=1001 run_add_builder_step
  [ "$status" -ne 0 ]
  [[ "$output" == "::error::"* ]]
}

@test "check-updates: Add builder fails when builder owns a file of the runner" {
  FOUND=/__w/_temp/_runner_file_commands/set_env_1 run_add_builder_step
  [ "$status" -ne 0 ]
  [ "$output" = "::error::'builder' owns /__w/_temp/_runner_file_commands/set_env_1" ]
}

@test "check-updates: Add builder fails when find cannot read the mounts" {
  FIND_RC=1 run_add_builder_step
  [ "$status" -ne 0 ]
  [ "$output" = "::error::'find' could not search /__w, /__e and /__t for the files of 'builder'" ]
}

@test "check-updates: Add builder fails when stat cannot read the owner of the runner temp" {
  STAT_RC=1 run_add_builder_step
  [ "$status" -ne 0 ]
  [ "$output" = "::error::Could not read the owner of /__w/_temp" ]
  [ ! -e "$CALLS/find" ]
}

# Runs the Stop builder step in an empty workspace; ps lists $PS_LINES until pkill runs and
# $PS_AFTER_KILL after it, as "<uid> <ruid> <state>" separated by commas. It fails after 20 s.
run_stop_builder_step() {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$ws" "$bin"
  cat >"$bin/ps" <<'EOF'
#!/usr/bin/env bash
if [[ -e "$CALLS/pkill" || (-n "$KILL_ENDS" && -e "$CALLS/sudo") ]]; then
  lines="$PS_AFTER_KILL"
else
  lines="$PS_LINES"
fi
[[ "${PS_RC:-0}" -eq 0 ]] || exit "$PS_RC"
echo "0 0 R"
[[ -z "$lines" ]] || tr ',' '\n' <<<"$lines"
EOF
  printf '#!/bin/sh\nps | grep -q " 2000 \\| 2000 "\n' >"$bin/pgrep"
  printf '#!/bin/sh\n[ "$*" = "-u builder" ] && [ -z "$NO_BUILDER" ] && echo 2000\n' >"$bin/id"
  printf '#!/bin/sh\necho "$*" >>"$CALLS/sudo"\necho "sudo $*" >>"$CALLS/seq"\nexit "$SUDO_RC"\n' >"$bin/sudo"
  printf '#!/bin/sh\necho "$*" >>"$CALLS/pkill"\necho "pkill $*" >>"$CALLS/seq"\n' >"$bin/pkill"
  printf '#!/bin/sh\necho x >>"$CALLS/sleep"\n' >"$bin/sleep"
  chmod +x "$bin/ps" "$bin/pgrep" "$bin/id" "$bin/sudo" "$bin/pkill" "$bin/sleep"
  CALLS="$BATS_TEST_TMPDIR/calls"
  mkdir -p "$CALLS"
  action_run stop-builder "Stop builder" >"$BATS_TEST_TMPDIR/step.sh"
  run timeout 20 env -C "$ws" PATH="$bin:$PATH" CALLS="$CALLS" PS_LINES="${PS_LINES:-}" \
    PS_AFTER_KILL="${PS_AFTER_KILL:-}" PS_RC="${PS_RC:-0}" NO_BUILDER="${NO_BUILDER:-}" \
    KILL_ENDS="${KILL_ENDS:-}" SUDO_RC="${SUDO_RC:-0}" sh -e "$BATS_TEST_TMPDIR/step.sh"
}

@test "check-updates: Stop builder goes on when builder runs nothing" {
  PS_LINES="0 0 S" run_stop_builder_step
  [ "$status" -eq 0 ]
  [ ! -e "$CALLS/pkill" ]
}

# Jobs that failed before useradd have no builder and no checkout
@test "check-updates: Stop builder does nothing when the job has no builder" {
  NO_BUILDER=1 PS_RC=1 run_stop_builder_step
  [ "$status" -eq 0 ]
  [ ! -e "$CALLS/pkill" ]
  [ ! -e "$CALLS/sudo" ]
}

# kill -1 as builder reaches every process builder may signal in one call,
# also one that forks while pkill lists the processes
@test "check-updates: Stop builder first signals every process of builder in one call" {
  KILL_ENDS=1 PS_LINES="2000 2000 S,2000 2000 R" PS_AFTER_KILL="" run_stop_builder_step
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS/sudo")" = "-u builder kill -KILL -1" ]
  [ ! -e "$CALLS/pkill" ]
}

@test "check-updates: Stop builder goes on when the kill of builder fails" {
  SUDO_RC=1 PS_LINES="0 0 S" run_stop_builder_step
  [ "$status" -eq 0 ]
  [ "$(cat "$CALLS/sudo")" = "-u builder kill -KILL -1" ]
}

@test "check-updates: Stop builder kills builder and goes on when its processes end" {
  PS_LINES="2000 2000 S,2000 2000 R" PS_AFTER_KILL="" run_stop_builder_step
  [ "$status" -eq 0 ]
  grep -qx -- "-KILL -u builder" "$CALLS/pkill"
  grep -qx -- "-KILL -U builder" "$CALLS/pkill"
  # The one kill -1 comes before the rounds of pkill
  [ "$(head -n 1 "$CALLS/seq")" = "sudo -u builder kill -KILL -1" ]
  [ "$(grep -c '^sudo ' "$CALLS/seq")" -eq 1 ]
}

@test "check-updates: Stop builder does not wait for zombies" {
  PS_LINES="2000 2000 S" PS_AFTER_KILL="2000 2000 Z,2000 2000 Z+" run_stop_builder_step
  [ "$status" -eq 0 ]
}

@test "check-updates: Stop builder fails when a process of builder survives" {
  PS_LINES="2000 2000 S" PS_AFTER_KILL="2000 2000 Z,2000 2000 D" run_stop_builder_step
  [ "$status" -ne 0 ]
  [[ "$output" == *"::error::"* ]]
  [ "$(wc -l <"$CALLS/sleep")" -le 30 ]
}

@test "check-updates: Stop builder counts a process whose real user is builder" {
  PS_LINES="0 2000 S" PS_AFTER_KILL="0 2000 S" run_stop_builder_step
  [ "$status" -ne 0 ]
  [[ "$output" == *"::error::"* ]]
}

@test "check-updates: Stop builder fails when the process list cannot be read" {
  PS_RC=1 run_stop_builder_step
  [ "$status" -ne 0 ]
  [[ "$output" == *"::error::"* ]]
}

# Runs hand-over.sh in $BATS_TEST_TMPDIR/ws, with work/ of builder, results/ of root and
# a new data/ beside it; sudo runs the command of -u builder as the test user
run_hand_over_step() {
  local bin="$BATS_TEST_TMPDIR/bin"
  rm -rf "$BATS_TEST_TMPDIR/data"
  mkdir -p "$BATS_TEST_TMPDIR/ws" "$BATS_TEST_TMPDIR/data" "$bin"
  cat >"$bin/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SUDO_LOG"
[[ "$1 $2" == "-u builder" ]] || exit 97
shift 2
exec "$@"
EOF
  chmod +x "$bin/sudo"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  : >"$SUDO_LOG"
  run env -C "$BATS_TEST_TMPDIR/ws" PATH="$bin:$PATH" SUDO_LOG="$SUDO_LOG" WORK="$BATS_TEST_TMPDIR/work" \
    DATA="$BATS_TEST_TMPDIR/data" RESULTS="$BATS_TEST_TMPDIR/results" PACKAGE="${HAND_OVER_PACKAGE:-}" \
    "$BATS_TEST_DIRNAME/../scripts/hand-over.sh"
}

# Writes the files that prepare hands over for the package foo into the
# directory of builder
make_handoff() {
  local dir="$BATS_TEST_TMPDIR/work/handoff"
  mkdir -p "$dir/prepared/foo" "$dir/status"
  echo pkgbuild >"$dir/prepared/foo/PKGBUILD"
  echo srcinfo >"$dir/prepared/foo/.SRCINFO"
  echo base >"$dir/prepared/foo/base"
  echo "updated: 2.0" >"$dir/status/foo"
}

# Writes key files of foo into keys/ of the handoff directory $1: three that the handoff takes, one
# of them of 65,536 bytes and one of a 64-digit name, and one larger, a link, and names it leaves out
make_key_files() {
  local dir="$1/prepared/foo/keys" good=0123456789ABCDEF0123456789ABCDEF01234567
  local long=ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789
  mkdir -p "$dir/pgp"
  echo key >"$dir/pgp/$good.asc"
  echo key >"$dir/pgp/$long.asc"
  echo key >"$dir/pgp/${long:0:50}.asc"
  head -c 65536 /dev/zero | tr '\0' k >"$dir/pgp/1111111111111111111111111111111111111111.asc"
  head -c 65537 /dev/zero | tr '\0' k >"$dir/pgp/89ABCDEF0123456789ABCDEF0123456789ABCDEF.asc"
  ln -s "$BATS_TEST_TMPDIR/secret" "$dir/pgp/FEDCBA9876543210FEDCBA9876543210FEDCBA98.asc"
  echo key >"$dir/pgp/${good,,}.asc"
  echo key >"$dir/pgp/${good}0.asc"
  echo key >"$dir/pgp/$good.gpg"
  echo key >"$dir/other.asc"
}

# Writes $2 key files of $3 bytes each for foo into keys/pgp/ of the handoff directory $1, named by
# fingerprints of 40 digits for odd numbers and of 64 digits for even ones
make_many_keys() {
  local dir="$1/prepared/foo/keys/pgp" i width
  mkdir -p "$dir"
  for ((i = 1; i <= $2; i++)); do
    width=40
    ((i % 2)) || width=64
    head -c "$3" /dev/zero | tr '\0' k >"$dir/$(printf '%0*X' "$width" "$i").asc"
  done
}

# The key files that make_key_files writes and the handoff takes, as find lists them below foo/
KEYS_TAKEN=$'./keys/pgp/0123456789ABCDEF0123456789ABCDEF01234567.asc\n./keys/pgp/1111111111111111111111111111111111111111.asc\n./keys/pgp/ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789.asc'

@test "check-updates: Hand over takes the key files of keys/pgp within 64 KiB" {
  echo secret >"$BATS_TEST_TMPDIR/secret"
  make_handoff
  make_key_files "$BATS_TEST_TMPDIR/work/handoff"
  run_hand_over_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoff/prepared/foo/keys/pgp/89ABCDEF0123456789ABCDEF0123456789ABCDEF.asc is larger than 65536 bytes"* ]]
  run bash -c 'cd "$1/upload/prepared/foo" && find . -path "./keys/*" -type f | LC_ALL=C sort' _ "$BATS_TEST_TMPDIR/data"
  [ "$output" = "$KEYS_TAKEN" ]
  [ "$(cat "$BATS_TEST_TMPDIR/data/upload/prepared/foo/keys/pgp/0123456789ABCDEF0123456789ABCDEF01234567.asc")" = key ]
}

@test "check-updates: Hand over takes no key file of a package past 32 files or 256 KiB" {
  local work="$BATS_TEST_TMPDIR/work" up="$BATS_TEST_TMPDIR/data/upload/prepared/foo"
  make_handoff
  make_many_keys "$work/handoff" 32 8192
  run_hand_over_step
  [ "$status" -eq 0 ]
  [ "$(find "$up/keys/pgp" -type f | wc -l)" -eq 32 ]
  [[ "$output" != *"key files of"* ]]

  make_many_keys "$work/handoff" 33 8
  run_hand_over_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoff/prepared/foo/keys/pgp holds 33 key files of 264 bytes, past 32 files or 262144 bytes, so 'Hand over' takes none of them"* ]]
  [ ! -e "$up/keys" ]
  [ -f "$up/PKGBUILD" ]

  rm -r "$work/handoff/prepared/foo/keys"
  make_many_keys "$work/handoff" 5 52429
  run_hand_over_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"holds 5 key files of 262145 bytes, past 32 files or 262144 bytes"* ]]
  [ ! -e "$up/keys" ]
}

@test "check-updates: Hand over copies the prepared files and the statuses, nothing else" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work"
  make_handoff
  chmod 0755 "$work/handoff/prepared/foo/PKGBUILD"
  echo notes >"$work/handoff/prepared/foo/notes.txt"
  mkdir -p "$work/handoff/prepared/.x" "$work/handoff/status/sub" "$work/handoff/prepared/foo/status" "$work/handoff/prepared/xstatus"
  echo hidden >"$work/handoff/prepared/.x/PKGBUILD"
  echo x >"$work/handoff/status/sub/x"
  echo x >"$work/handoff/prepared/foo/status/x"
  echo x >"$work/handoff/prepared/xstatus/x"
  echo other >"$work/handoff/other"
  run_hand_over_step
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1/upload" && find . -type f | LC_ALL=C sort' _ "$BATS_TEST_TMPDIR/data"
  [ "$output" = $'./prepared/foo/.SRCINFO\n./prepared/foo/PKGBUILD\n./prepared/foo/base\n./status/foo' ]
  [ "$(stat -c %a "$BATS_TEST_TMPDIR/data/upload/prepared/foo/PKGBUILD")" = "644" ]
  [ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")" = "updated: 2.0" ]
}

@test "check-updates: Hand over takes the host of each failed update within 256 bytes" {
  local work="$BATS_TEST_TMPDIR/work"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  make_handoff
  mkdir -p "$work/handoff/hosts/sub"
  echo aur.archlinux.org >"$work/handoff/hosts/foo"
  echo github.com >"$work/handoff/hosts/bar"
  echo x | tee "$work/handoff/hosts/_x" "$work/handoff/hosts/sub/x" >/dev/null
  HAND_OVER_PACKAGE=foo run_hand_over_step
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1/upload" && find hosts -type f' _ "$BATS_TEST_TMPDIR/data"
  [ "$output" = hosts/foo ]
  [ "$(cat "$BATS_TEST_TMPDIR/data/upload/hosts/foo")" = aur.archlinux.org ]
  printf '%0257d' 0 >"$work/handoff/hosts/foo"
  ln -s "$BATS_TEST_TMPDIR/secret" "$work/handoff/hosts/baz"
  run_hand_over_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::handoff/hosts/foo is larger than 256 bytes"* ]]
  run bash -c 'cd "$1/upload" && find hosts -type f' _ "$BATS_TEST_TMPDIR/data"
  [ "$output" = hosts/bar ]
}

@test "check-updates: Hand over takes only the package of its job" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work"
  make_handoff
  mkdir -p "$work/handoff/prepared/bar"
  echo pkgbuild >"$work/handoff/prepared/bar/PKGBUILD"
  echo "update_failed: forged" >"$work/handoff/status/bar"
  # The lists of the packages that verify did not reach and of the sources that moved go out of verify alone,
  # and so do the signers of the AUR commits
  echo log >"$work/handoff/prepared/foo/aur-log"
  echo foo >"$work/handoff/status/_unverified"
  printf 'foo\t1\tsha256sums\tx\t1\t2\n' >"$work/handoff/status/_moved"
  HAND_OVER_PACKAGE=foo run_hand_over_step
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1/upload" && find . -type f | LC_ALL=C sort' _ "$BATS_TEST_TMPDIR/data"
  [ "$output" = $'./prepared/foo/.SRCINFO\n./prepared/foo/PKGBUILD\n./prepared/foo/base\n./status/foo' ]
  rm -rf "$ws"
  run_hand_over_step
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1/upload" && find . -type f | LC_ALL=C sort' _ "$BATS_TEST_TMPDIR/data"
  [ "$output" = $'./prepared/bar/PKGBUILD\n./prepared/foo/.SRCINFO\n./prepared/foo/PKGBUILD\n./prepared/foo/aur-log\n./prepared/foo/base\n./status/_moved\n./status/_unverified\n./status/bar\n./status/foo' ]
}

# prepare-batch.sh uploads the handoff alone, and copies of other files would fill the runner
# disk that the packages of a batch share
@test "check-updates: Hand over of one package copies no status, YAML, README or page" {
  local work="$BATS_TEST_TMPDIR/work"
  make_handoff
  mkdir -p "$work/.status" "$work/packages" "$work/table"
  echo "new_version: 2.0" >"$work/.status/foo"
  echo "name: foo" >"$work/packages/foo.yml"
  echo readme >"$work/README.md"
  echo page >"$work/table/a.md"
  HAND_OVER_PACKAGE=foo run_hand_over_step
  [ "$status" -eq 0 ]
  [ -f "$BATS_TEST_TMPDIR/data/upload/prepared/foo/PKGBUILD" ]
  run find "$BATS_TEST_TMPDIR/data/statuses" "$BATS_TEST_TMPDIR/results" -type f
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# Links would put a file that root can read into an artifact anyone with
# read access to the repository can download
@test "check-updates: Hand over copies no link, also one that find lists" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" bin="$BATS_TEST_TMPDIR/bin" round
  echo secret >"$BATS_TEST_TMPDIR/secret"
  for round in real listed; do
    echo "$round"
    rm -rf "$ws" "$work"
    make_handoff
    ln -sf "$BATS_TEST_TMPDIR/secret" "$work/handoff/prepared/foo/PKGBUILD"
    if [[ "$round" == listed ]]; then
      mkdir -p "$bin"
      # Lists links too, as a link swapped in after the listing would be
      printf '#!/usr/bin/env bash\nexec %q prepared status -print0\n' "$(command -v find)" >"$bin/find"
      chmod +x "$bin/find"
    fi
    run_hand_over_step
    [ "$status" -eq 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/data/upload/prepared/foo/PKGBUILD" ]
    [ -f "$BATS_TEST_TMPDIR/data/upload/prepared/foo/base" ]
  done
}

@test "check-updates: Hand over copies nothing from a directory that is a link" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" dir
  for dir in handoff .status packages work; do
    echo "$dir"
    rm -rf "$ws" "$work" "$BATS_TEST_TMPDIR/results" "$BATS_TEST_TMPDIR/elsewhere"
    make_handoff
    mkdir -p "$work/.status" "$work/packages"
    echo "updated: 2.0" >"$work/.status/foo"
    echo "current: 2.0" >"$work/packages/foo.yml"
    if [[ "$dir" == work ]]; then
      mv "$work" "$BATS_TEST_TMPDIR/elsewhere"
      ln -s "$BATS_TEST_TMPDIR/elsewhere" "$work"
    else
      mv "$work/$dir" "$BATS_TEST_TMPDIR/elsewhere"
      ln -s "$BATS_TEST_TMPDIR/elsewhere" "$work/$dir"
    fi
    run_hand_over_step
    [ "$status" -eq 0 ]
    run find "$BATS_TEST_TMPDIR/data/upload" "$BATS_TEST_TMPDIR/data/statuses" "$BATS_TEST_TMPDIR/results/packages" -type f
    [ "$status" -eq 0 ]
    case "$dir" in
      handoff) [[ "$output" != *"/upload/"* && "$output" == *"/statuses/foo"* ]] ;;
      .status) [[ "$output" != *"/statuses/"* && "$output" == *"/upload/"* ]] ;;
      packages) [[ "$output" != *"/results/packages/"* && "$output" == *"/upload/"* ]] ;;
      work) [ -z "$output" ] ;;
    esac
  done
}

@test "check-updates: Hand over copies the statuses, README and YAMLs of builder into directories of root" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" results="$BATS_TEST_TMPDIR/results"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  mkdir -p "$work/.status/dir" "$work/packages/sub"
  printf '%s\n' "updated: 2.0" >"$work/.status/foo"
  printf '%s\n' $'foo\tnotice\tNote' >"$work/.status/_alerts"
  printf '%s\n' "newer: 0.9.0" >"$work/.status/_upstream"
  echo x >"$work/.status/.hidden"
  echo x >"$work/.status/-dash"
  printf '%s\n' "updated: 2.0" >"$work/.status/Demo"
  ln -s "$BATS_TEST_TMPDIR/secret" "$work/.status/link"
  echo "new table" >"$work/README.md"
  echo "current: 2.0" >"$work/packages/foo.yml"
  echo notes >"$work/packages/notes.txt"
  echo "current: 1.0" >"$work/packages/sub/x.yml"
  echo "current: 1.0" >"$work/packages/bad name.yml"
  echo "current: 1.0" >"$work/packages/Demo.yml"
  echo "current: 1.0" >"$work/packages/_x.yml"
  ln -s "$BATS_TEST_TMPDIR/secret" "$work/packages/link.yml"
  run_hand_over_step
  [ "$status" -eq 0 ]
  run env LC_ALL=C ls -A "$BATS_TEST_TMPDIR/data/statuses"
  [ "$output" = $'_alerts\n_upstream\nfoo' ]
  [ "$(<"$BATS_TEST_TMPDIR/data/statuses/foo")" = "updated: 2.0" ]
  [ "$(<"$results/README.md")" = "new table" ]
  run env LC_ALL=C ls -A "$BATS_TEST_TMPDIR/data/packages"
  [ "$output" = "foo.yml" ]
  [ "$(stat -c %a "$results")" = "700" ]
}

# Publish writes current, current_asset, current_source, last_updated, arch_wait and arch_out, and
# deletes accept_moved; YAMLs of builder that change any other key stay out of the commit
@test "check-updates: Hand over refuses YAMLs of builder that change more than the state of a push" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" results="$BATS_TEST_TMPDIR/results" name
  mkdir -p "$ws/packages" "$work/packages"
  for name in foo bar baz qux quux; do
    cat >"$ws/packages/$name.yml" <<'EOF'
name: demo # the name
strategy: github-release
upstream:
  project: demo/demo
current: 1.0.0
accept_moved:
  aur: 0123456789abcdef0123456789abcdef01234567
alerts:
  - kind: notice
    text: hi
EOF
    cp "$ws/packages/$name.yml" "$work/packages/$name.yml"
  done
  yq -i '.current = "2.0.0" | .current_asset = "x" | .last_updated = "2026-12-16" | del(.accept_moved) |
    .current_source = {"commit": "0123456789abcdef0123456789abcdef01234567"} |
    .arch_wait = {"version": "2.0.0", "since": "2026-12-16T00:00:00Z"} | .arch_out.aarch64 = "0123456789abcdef0123456789abcdef01234567"' \
    "$work/packages/foo.yml"
  yq -i '.upstream.project = "other/demo"' "$work/packages/bar.yml"
  yq -i '.accept_moved.aur = "fedcba9876543210fedcba9876543210fedcba98"' "$work/packages/baz.yml"
  # Rebuilds of another archive of the same commit keep current and current_source
  yq -i 'del(.accept_moved) | .last_updated = "2026-12-16"' "$work/packages/qux.yml"
  # Publish writes no anchor or alias, and JSON output would expand the aliases
  yq -i '.current = "2.0.0" | .current anchor = "v" | .last_updated alias = "v"' "$work/packages/quux.yml"
  run_hand_over_step
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"packages/bar.yml"* ]]
  [[ "$output" == *"::error::"*"packages/baz.yml"* ]]
  [[ "$output" == *"::error::"*"packages/quux.yml"* ]]
  run env LC_ALL=C ls -A "$results/packages"
  [ "$output" = $'foo.yml\nqux.yml' ]
  cmp "$work/packages/foo.yml" "$results/packages/foo.yml"
}

@test "check-updates: Hand over writes the YAML of the checkout with the values of the keys of a push from builder" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" results="$BATS_TEST_TMPDIR/results" name
  mkdir -p "$ws/packages" "$work/packages"
  for name in foo bar baz; do
    cat >"$ws/packages/$name.yml" <<'EOF'
# Demo package
name: demo # the name
strategy: github-release
upstream:
    project: demo/demo # the project
current: 1.0.0 # the version
current_source:
    commit: 0123456789abcdef0123456789abcdef01234567
accept_moved:
    aur: 0123456789abcdef0123456789abcdef01234567
arch_wait:
    version: 1.0.0
    since: "2026-12-01T00:00:00Z"
EOF
    cp "$ws/packages/$name.yml" "$work/packages/$name.yml"
  done
  yq -i '. head_comment = "builder head" | . foot_comment = "builder foot" | .current = "2.0.0" |
    .current line_comment = "builder line" | .last_updated = "2026-12-16"' "$work/packages/foo.yml"
  yq -i '.current = .current' "$work/packages/bar.yml"
  yq -i 'del(.current_source, .arch_wait, .accept_moved) | .current = "2.0.0"' "$work/packages/baz.yml"
  run_hand_over_step
  [ "$status" -eq 0 ]
  run ! grep -q builder "$results/packages/foo.yml"
  [ "$(yq -o json -I0 '[.current, .last_updated, (.name | line_comment), (.upstream.project | line_comment)]' "$results/packages/foo.yml")" = \
    '["2.0.0","2026-12-16","the name","the project"]' ]
  cmp "$ws/packages/bar.yml" "$results/packages/bar.yml"
  [ "$(yq -o json -I0 '[has("current_source"), has("arch_wait"), has("accept_moved"), .current]' "$results/packages/baz.yml")" = \
    '[false,false,false,"2.0.0"]' ]
}

# The commit takes no YAML whose checkout copy is a link, so Hand over compares no YAML of builder with the target
@test "check-updates: Hand over compares no YAML of builder with a checkout YAML that is a link" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" results="$BATS_TEST_TMPDIR/results"
  mkdir -p "$ws/packages" "$work/packages"
  printf '%s\n' "name: foo" "strategy: github-release" "upstream:" "  project: demo/demo" "current: 1.0.0" >"$BATS_TEST_TMPDIR/foo.yml"
  ln -s "$BATS_TEST_TMPDIR/foo.yml" "$ws/packages/foo.yml"
  cp "$BATS_TEST_TMPDIR/foo.yml" "$work/packages/foo.yml"
  yq -i '.upstream.project = "other/demo"' "$work/packages/foo.yml"
  run_hand_over_step
  [ "$status" -eq 0 ]
  [ ! -e "$results/packages/foo.yml" ]
}

@test "check-updates: Hand over copies no YAML whose name holds a package name with more after it" {
  local work="$BATS_TEST_TMPDIR/work" results="$BATS_TEST_TMPDIR/results"
  mkdir -p "$work/packages"
  echo "current: 2.0" >"$work/packages/foo.yml"
  echo "current: 2.0" >"$work/packages/a.yml%.yml"
  run_hand_over_step
  [ "$status" -eq 0 ]
  run env LC_ALL=C ls -A "$BATS_TEST_TMPDIR/data/packages"
  [ "$output" = "foo.yml" ]
}

# update-readme.sh writes a page of the package table for each first letter past the limit of the README
@test "check-updates: Hand over copies the pages of the package table alone" {
  local work="$BATS_TEST_TMPDIR/work" results="$BATS_TEST_TMPDIR/results"
  echo secret >"$BATS_TEST_TMPDIR/secret"
  mkdir -p "$work/table/sub"
  for page in a.md a-2.md a-0.md a-.md 0-9.md z.md A.md ab.md notes.txt sub/b.md; do
    echo "page $page" >"$work/table/$page"
  done
  ln -s "$BATS_TEST_TMPDIR/secret" "$work/table/c.md"
  run_hand_over_step
  [ "$status" -eq 0 ]
  run env LC_ALL=C ls -A "$results/table"
  [ "$output" = $'0-9.md\na-2.md\na.md\nz.md' ]
  [ "$(<"$results/table/a.md")" = "page a.md" ]
  # A link to the directory reaches nothing
  rm -rf "$work/table" "$results"
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  echo "page" >"$BATS_TEST_TMPDIR/elsewhere/a.md"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$work/table"
  run_hand_over_step
  [ "$status" -eq 0 ]
  [ ! -e "$results/table" ]
}

# builder no longer runs, and it reads each file, so a link swapped in
# after the test reaches nothing that builder cannot read
@test "check-updates: Hand over reads every file as builder" {
  local work="$BATS_TEST_TMPDIR/work"
  make_handoff
  mkdir -p "$work/.status" "$work/packages"
  echo "updated: 2.0" >"$work/.status/foo"
  echo "new table" >"$work/README.md"
  echo "current: 2.0" >"$work/packages/foo.yml"
  run_hand_over_step
  [ "$status" -eq 0 ]
  run env LC_ALL=C sort "$SUDO_LOG"
  [ "$output" = "$(printf -- "-u builder head -c %s -- $work/%s\n" 16777217 .status/foo 16777217 README.md \
    1048577 handoff/prepared/foo/.SRCINFO 1048577 handoff/prepared/foo/PKGBUILD 65 handoff/prepared/foo/base \
    65537 handoff/status/foo 16777217 packages/foo.yml | LC_ALL=C sort)" ]
}

# prepare hands over no status/ when no update failed. bashcov exports
# SHELLOPTS, so in CI the step runs with pipefail.
@test "check-updates: Hand over copies a handoff without statuses" {
  make_handoff
  rm -r "$BATS_TEST_TMPDIR/work/handoff/status"
  run_hand_over_step
  [ "$status" -eq 0 ]
  run bash -c 'cd "$1/upload" && find . -type f | LC_ALL=C sort' _ "$BATS_TEST_TMPDIR/data"
  [ "$output" = $'./prepared/foo/.SRCINFO\n./prepared/foo/PKGBUILD\n./prepared/foo/base' ]
}

@test "check-updates: Hand over copies nothing without a directory of builder" {
  local ws="$BATS_TEST_TMPDIR/ws"
  run_hand_over_step
  [ "$status" -eq 0 ]
  [ -d "$BATS_TEST_TMPDIR/data/upload" ]
  [ -d "$BATS_TEST_TMPDIR/data/statuses" ]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/data/upload")" ]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/data/statuses")" ]
  [ -z "$(ls -A "$ws")" ]
  [ ! -s "$SUDO_LOG" ]
}

@test "check-updates: Hand over fails when stat fails on a copy" {
  make_handoff
  truncate -s $((64 * 1024 + 1)) "$BATS_TEST_TMPDIR/work/handoff/status/foo"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/bin/stat"
  chmod +x "$BATS_TEST_TMPDIR/bin/stat"
  run_hand_over_step
  [ "$status" -ne 0 ]
}

# PKGBUILD code of prepare writes the handoff, and verify copies the files of every package
# three times, so a file past its limit stays out; head reads one byte past the limit alone
@test "check-updates: Hand over skips each file larger than its limit" {
  local work="$BATS_TEST_TMPDIR/work" up="$BATS_TEST_TMPDIR/data/upload"
  make_handoff
  truncate -s $((1024 * 1024 + 1)) "$work/handoff/prepared/foo/PKGBUILD"
  truncate -s $((1024 * 1024)) "$work/handoff/prepared/foo/.SRCINFO"
  printf '%064d\n' 0 >"$work/handoff/prepared/foo/base"
  truncate -s $((64 * 1024 + 1)) "$work/handoff/status/foo"
  mkdir -p "$work/.status" "$work/packages"
  truncate -s $((16 * 1024 * 1024 + 1)) "$work/.status/_upstream"
  echo "updated: 2.0" >"$work/.status/foo"
  truncate -s $((64 * 1024 * 1024)) "$work/README.md"
  truncate -s $((16 * 1024 * 1024)) "$work/packages/foo.yml"
  run_hand_over_step
  [ "$status" -eq 0 ]
  [ ! -e "$up/prepared/foo/PKGBUILD" ]
  [ "$(stat -c %s "$up/prepared/foo/.SRCINFO")" -eq $((1024 * 1024)) ]
  [ ! -e "$up/prepared/foo/base" ]
  [ ! -e "$up/status/foo" ]
  [ ! -e "$BATS_TEST_TMPDIR/data/statuses/_upstream" ]
  [ "$(<"$BATS_TEST_TMPDIR/data/statuses/foo")" = "updated: 2.0" ]
  [ ! -e "$BATS_TEST_TMPDIR/results/README.md" ]
  [ "$(stat -c %s "$BATS_TEST_TMPDIR/data/packages/foo.yml")" -eq $((16 * 1024 * 1024)) ]
  [[ "$output" == *"::warning::handoff/prepared/foo/PKGBUILD is larger than 1048576 bytes"* ]]
  [[ "$output" == *"::warning::handoff/prepared/foo/base is larger than 64 bytes"* ]]
  [[ "$output" == *"::warning::handoff/status/foo is larger than 65536 bytes"* ]]
  [[ "$output" == *"::warning::.status/_upstream is larger than 16777216 bytes"* ]]
  [[ "$output" == *"::warning::README.md is larger than 16777216 bytes"* ]]
}

# Workspace with aurtomator linked in, package a at 1.0 before the run and
# at $1 after it, its status $2 in data/statuses/, and a journal of one run before
make_stats_ws() {
  local ws="$BATS_TEST_TMPDIR/ws" results="$BATS_TEST_TMPDIR/results"
  mkdir -p "$ws/packages" "$BATS_TEST_TMPDIR/data/statuses" "$ws/stats" "$results/packages"
  ln -sfn "$BATS_TEST_DIRNAME/.." "$ws/aurtomator"
  printf 'name: a\nstrategy: github-release\nupstream:\n  project: o/a\ncurrent: 1.0\n' >"$ws/packages/a.yml"
  sed "s/^current: .*/current: $1/" "$ws/packages/a.yml" >"$results/packages/a.yml"
  printf '%s\n' "$2" >"$BATS_TEST_TMPDIR/data/statuses/a"
  printf '%s\n' 'time,package,event,version,previous,run' '2026-11-08T05:17:41Z,a,tracked,1.0,,6' >"$ws/stats/events.csv"
}

# Runs Record statistics in that workspace for the repository $REPO, by
# default owner/aur-packages, at a fixed time and run
run_stats_step() {
  step_run publish "Record statistics" >"$BATS_TEST_TMPDIR/stats-step.sh"
  (cd "$BATS_TEST_TMPDIR/ws" && DATA="$BATS_TEST_TMPDIR/data" RESULTS="$BATS_TEST_TMPDIR/results" GITHUB_REPOSITORY="${REPO-owner/aur-packages}" \
    GITHUB_RUN_ID=7 AURTOMATOR_STATS_TIME=2026-11-10T05:17:22Z AURTOMATOR_STATS_DATE=2026-11-10 \
    timeout 60 sh -e "$BATS_TEST_TMPDIR/stats-step.sh")
}

@test "check-updates: Record statistics writes the journal and both cards for the commit step" {
  local stats="$BATS_TEST_TMPDIR/results/stats"
  make_stats_ws 1.1 "updated: 1.1"
  run run_stats_step
  [ "$status" -eq 0 ]
  [ "$(tail -n 1 "$stats/events.csv")" = '2026-11-10T05:17:22Z,a,updated,1.1,1.0,7' ]
  grep -q '>aur-packages</text>' "$stats/card.svg"
  grep -q '>aur-packages</text>' "$stats/card-dark.svg"
  [ "$(ls "$stats")" = $'card-dark.svg\ncard.svg\nevents.csv' ]
}

@test "check-updates: Record statistics warns and leaves stats/ empty when a script fails" {
  local stats="$BATS_TEST_TMPDIR/results/stats"
  make_stats_ws 1.1 "updated: 1.1"
  echo 'time,package' >"$BATS_TEST_TMPDIR/ws/stats/events.csv"
  run run_stats_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::The statistics of this run were not recorded"* ]]
  [ -z "$(ls -A "$stats")" ]
  make_stats_ws 1.1 "updated: 1.1"
  REPO=owner/ run run_stats_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::The statistics of this run were not recorded"* ]]
  [ -z "$(ls -A "$stats")" ]
}

@test "check-updates: Record statistics warns and leaves stats/ empty for a journal that is a link" {
  local stats="$BATS_TEST_TMPDIR/results/stats"
  make_stats_ws 1.1 "updated: 1.1"
  mv "$BATS_TEST_TMPDIR/ws/stats/events.csv" "$BATS_TEST_TMPDIR/key"
  ln -s "$BATS_TEST_TMPDIR/key" "$BATS_TEST_TMPDIR/ws/stats/events.csv"
  run run_stats_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::The statistics of this run were not recorded"* ]]
  [ -z "$(ls -A "$stats")" ]
}

@test "check-updates: Record statistics writes nothing without a package or a hand over" {
  local results="$BATS_TEST_TMPDIR/results"
  make_stats_ws 1.0 up_to_date
  rm "$BATS_TEST_TMPDIR/ws/packages/a.yml"
  run run_stats_step
  [ "$status" -eq 0 ]
  [ ! -e "$results/stats" ]
  make_stats_ws 1.0 up_to_date
  rm -r "$results/packages"
  run run_stats_step
  [ "$status" -eq 0 ]
  [ ! -e "$results/stats" ]
}

# Runs the issue step of the issues job with the name=status pairs as statuses; gh answers from $GH_TITLES
# and $GH_OTHER_TITLES and logs to $GH_LOG, the issue functions log to $BODY_LOG, and NOTICES_ONLY sets NEWER too
run_issue_step() {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin" pair
  rm -rf "$ws/.status"
  mkdir -p "$ws/.status" "$ws/aurtomator/scripts" "$bin"
  printf 'set -euo pipefail\nsource %q\nsource %q\nissue_lib=%q\n' "$BATS_TEST_DIRNAME"/../scripts/lib/{version,issue}.sh \
    "$BATS_TEST_DIRNAME/../scripts/lib/issue.sh" >"$ws/aurtomator/scripts/lib.sh"
  cat >>"$ws/aurtomator/scripts/lib.sh" <<'EOF'
failure_issue_body() { echo "failure_issue_body $*" >>"$BODY_LOG" && echo body; }
# The step compares the body of a held update with the body of its open issue
alert_issue_body() { echo "alert_issue_body $*" >>"$BODY_LOG" && (source "$issue_lib" && alert_issue_body "$@"); }
held_comment() { echo "held_comment $*" >>"$BODY_LOG" && echo comment; }
upstream_issue_body() { echo "upstream_issue_body $*" >>"$BODY_LOG" && echo body; }
# BIG_BODY writes 60000 characters of three bytes each
host_issue_body() {
  echo "host_issue_body $*" >>"$BODY_LOG"
  if [[ -n "${BIG_BODY:-}" ]]; then printf '€%.0s' {1..60000}; else echo body; fi
}
arch_issue_body() { echo "arch_issue_body $*" >>"$BODY_LOG" && echo body; }
# MOVED_BLOCK is the accept_moved block of the body of a moved source, none for a body without one, and MOVED_AUR
# the head of the AUR it names
moved_issue_body() {
  local close=$'```yaml\n'"${MOVED_BLOCK:-accept_moved:}"$'\n```'
  [[ "${MOVED_BLOCK:-}" != none ]] || close="The run read no commit of the tag."
  echo "moved_issue_body $*" >>"$BODY_LOG" &&
    printf 'body\nRun: %s\n%s\n<!-- aur: %s -->\n' "$2" "$close" "${MOVED_AUR:-a}"
}
moved_compare_counts() { echo "moved_compare_counts $*" >>"$BODY_LOG" && echo "1 file, +1 -1"; }
others_issue_body() { echo "others_issue_body $*" >>"$BODY_LOG" && echo body; }
# OTHERS_KEY is the key of the commits by others of a package
others_key() { echo "others_key $*" >>"$BODY_LOG" && echo "${OTHERS_KEY:-$(printf '7%.0s' {1..64})}"; }
others_comment() { echo "others_comment $*" >>"$BODY_LOG" && echo comment; }
EOF
  for pair in "$@"; do
    # Each failed check adds its line to _hosts
    if [[ "${pair%%=*}" == _hosts ]]; then
      printf '%s\n' "${pair#*=}" >>"$ws/.status/_hosts"
    else
      printf '%s\n' "${pair#*=}" >"$ws/.status/${pair%%=*}"
    fi
  done
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
# The size of a body that comes on stdin, in bytes, and the last such body in $GH_BODY_LOG.last
if [[ " $* " == *" --body-file - "* ]]; then
  tee "$GH_BODY_LOG.last" | wc -c >>"$GH_BODY_LOG"
fi
if [[ "$*" == "api repos/$GITHUB_REPOSITORY --jq .has_issues" ]]; then
  [[ -z "${GH_API_FAIL:-}" ]] || exit 1
  echo "${GH_HAS_ISSUES:-true}"
  exit 0
fi
if [[ "$*" == "api repos/$GITHUB_REPOSITORY --jq .default_branch" ]]; then
  # gh prints the JSON of an error answer on stdout, with --jq too
  if [[ -n "${GH_BRANCH_FAIL:-}" ]]; then
    printf '{"message":"You have exceeded a secondary rate limit.","status":"403"}'
    exit 1
  fi
  echo trunk
  exit 0
fi
if [[ "$*" == "api rate_limit --jq .resources.graphql.remaining" ]]; then
  echo "${GH_POINTS:-}"
  exit 0
fi
if [[ "$1 $2" == "issue create" && -n "${GH_CREATE_FAIL:-}" ]]; then
  printf 'HTTP 502: Bad Gateway (https://api.github.com/graphql)\nsecond line\n' >&2
  exit 1
fi
# GitHub refuses each issue of a package for its limit of writes a minute, and the issue of the
# failed packages past the writes comes after a pause
if [[ "$1 $2" == "issue create" && -n "${GH_CREATE_LIMIT:-}" && "$*" != *" failed packages of run "* ]]; then
  printf 'GraphQL: was submitted too quickly (createIssue)\n' >&2
  exit 1
fi
# GitHub refuses the first GH_GROUPED_LIMIT issues of the failed packages for its limits, and the first GH_GROUPED_FAIL with HTTP 502,
# and with GH_GROUPED_KEPT creates the issue that it answers with HTTP 502
if [[ "$1 $2" == "issue create" && "$*" == *" failed packages of run "* ]]; then
  printf 'x\n' >>"$GH_LOG.grouped"
  if (($(wc -l <"$GH_LOG.grouped") <= ${GH_GROUPED_LIMIT:-0})); then
    printf 'GraphQL: was submitted too quickly (createIssue)\n' >&2
    exit 1
  elif (($(wc -l <"$GH_LOG.grouped") <= ${GH_GROUPED_FAIL:-0})); then
    [[ -z "${GH_GROUPED_KEPT:-}" ]] || printf '%s\n' "$4" >>"$GH_LOG.kept"
    printf 'HTTP 502: Bad Gateway (https://api.github.com/graphql)\n' >&2
    exit 1
  fi
fi
# GH_WRITE_FAIL names the write to an issue, comment, edit or close, that fails
if [[ "$1" == issue && "$2" == "${GH_WRITE_FAIL:-}" ]]; then
  printf 'HTTP 502: Bad Gateway (https://api.github.com/graphql)\n' >&2
  exit 1
fi
# GH_WRITE_LIMIT names the write to an issue, comment, edit or close, that GitHub refuses for its limits
if [[ "$1" == issue && "$2" == "${GH_WRITE_LIMIT:-}" ]]; then
  printf 'GraphQL: was submitted too quickly\n' >&2
  exit 1
fi
if [[ "$1 $2" == "issue comment" && -n "${GH_COMMENT_LIMIT:-}" ]]; then
  printf 'GraphQL: was submitted too quickly (addComment)\n' >&2
  exit 1
fi
if [[ "$1 $2" == "issue create" && -n "${GH_CREATE_FAIL_HOST:-}" && "$*" == *" packages failed to check "* ]]; then
  printf 'GraphQL: body is too long (maximum is 65536 characters)\n' >&2
  exit 1
fi
if [[ "$1 $2" == "issue view" ]]; then
  [[ -z "${GH_VIEW_FAIL:-}" ]] || exit 1
  printf '%s\n' "${GH_BODY:-}"
  exit 0
fi
# GH_COMMENTS is the JSON array of the comments of an issue
if [[ "$1" == api && "$2" == "repos/$GITHUB_REPOSITORY/issues/"*"/comments"* ]]; then
  [[ -z "${GH_COMMENTS_FAIL:-}" ]] || exit 1
  filter=.
  while (($#)); do
    [[ "$1" != --jq ]] || filter=$2
    shift
  done
  jq -r "$filter" <<<"${GH_COMMENTS:-[]}"
  exit 0
fi
# Run 4007 is this run 7 of workflow 77, runs 4000 and 5041 of it come before and after, run 6000 is of workflow 88;
# runs 7000 and 7001 give no workflow and number, run 8000 fails, and GitHub holds no other run
if [[ "$1" == api && "$2" == "repos/$GITHUB_REPOSITORY/actions/runs/"* ]]; then
  # GH_RUN_FAIL is the run whose read fails
  [[ "${2##*/}" != "${GH_RUN_FAIL:-}" ]] || exit 1
  case "${2##*/}" in
    4000) run='{"workflow_id": 77, "run_number": 6}' ;;
    4007) run='{"workflow_id": 77, "run_number": 7}' ;;
    5041) run='{"workflow_id": 77, "run_number": 9}' ;;
    6000) run='{"workflow_id": 88, "run_number": 12}' ;;
    7000) run='{"workflow_id": 77, "run_number": "5 x"}' ;;
    7001) run='{"workflow_id": "x 77", "run_number": 5}' ;;
    8000)
      echo "gh: HTTP 502: Bad Gateway (https://api.github.com/$2)" >&2
      exit 1
      ;;
    *)
      echo "gh: Not Found (HTTP 404)" >&2
      exit 1
      ;;
  esac
  jq -r "$4" <<<"$run"
  exit 0
fi
# gh issue list --label searches, and a search stops at 1000 issues
[[ "$1 $2" != "issue list" ]] || exit 2
[[ "$1" == api && "$2" == "repos/$GITHUB_REPOSITORY/issues?labels="* ]] || exit 0
[[ -z "${GH_FAIL:-}" ]] || exit 1
# GH_FAIL_LIST is the part of the address of each list that fails
[[ -z "${GH_FAIL_LIST:-}" || "$2" != *"$GH_FAIL_LIST"* ]] || exit 1
# GH_FAIL_RETRY fails the list after the first issue of the failed packages past the writes
[[ -z "${GH_FAIL_RETRY:-}" || ! -e "$GH_LOG.grouped" ]] || exit 1
label=${2#*labels=}
label=${label%%&*}
# Closed issues of the workflow come from $GH_CLOSED_TITLES and are numbered from 61
state=open
[[ "$2" != *"&state=closed&"* ]] || state=closed
[[ "$2" != *"&state=all&"* ]] || state=all
# The first list of label GH_FAIL_LABEL fails, as one answer of HTTP 502 does
if [[ "$label" == "${GH_FAIL_LABEL:-}" && ! -e "$GH_LOG.failed" ]]; then
  : >"$GH_LOG.failed"
  exit 1
fi
case "$label" in
  auto-update) emoji="❌" ;;
  update-held) emoji="✋" ;;
  update-notice) emoji="🔔" ;;
  aurtomator-update) emoji="🚀" ;;
  arch-missing) emoji="⚠️ [a-z0-9]" ;;
  missing-key) emoji="⚠️ Packages" ;;
  *) exit 2 ;;
esac
per_page=30
[[ "$2" != *"per_page="* ]] || per_page=${2##*per_page=}
since=""
[[ "$2" != *"&since="* ]] || since=${2#*&since=}
filter="" paginate=""
while (($#)); do
  [[ "$1" != --jq ]] || filter=$2
  [[ "$1" != --paginate ]] || paginate=1
  shift
done
titles=$(grep "^$emoji" <<<"${GH_TITLES:-}"$'\n'"$(cat "$GH_LOG.kept" 2>/dev/null)") || true
closed=$(grep "^$emoji" <<<"${GH_CLOSED_TITLES:-}") || true
others=$(grep "^$emoji" <<<"${GH_OTHER_TITLES:-}") || true
# Open issues of the workflow are numbered from 41, those of $GH_OTHER_TITLES from 31 and first; gh pages with --paginate alone.
# Titles in $GH_LATER are created after the start of the run at 08:00, in $GH_CHANGED updated after it, in $GH_NEWER by
# the newer run 5041, else by 4000; $GH_BODIES maps titles to other bodies
bodies=${GH_BODIES:-}
[[ -n "$bodies" ]] || bodies="{}"
json=$(jq -n --arg t "$titles" --arg c "$closed" --arg o "$others" --arg state "$state" --arg later "${GH_LATER:-}" --arg changed "${GH_CHANGED:-}" \
  --arg newer "${GH_NEWER:-}" --argjson bodies "$bodies" '
  def among($list): IN($list | split("\n") | .[]);
  def issues($text; $from; $login): $text | split("\n") | map(select(length > 0)) | to_entries |
    map({number: (.key + $from), title: .value, user: {login: $login},
      created_at: (if .value | among($later) then "2026-12-10T09:00:00Z" else "2026-12-10T07:00:00Z" end),
      updated_at: (if (.value | among($later)) or (.value | among($changed)) then "2026-12-10T09:00:00Z" else "2026-12-10T07:00:00Z" end),
      body: (.value as $title | if $bodies | has($title) then $bodies[$title] else
        "Package: x\nRun: https://github.com/owner/fork/actions/runs/" + (if $title | among($newer) then "5041" else "4000" end) end)});
  (if $state == "closed" then [] else issues($o; 31; "mallory") + issues($t; 41; "github-actions[bot]") end) +
    (if $state == "open" then [] else issues($c; 61; "github-actions[bot]") end)')
# GitHub lists the issues updated at `since` or later
[[ -z "$since" ]] || json=$(jq --arg s "${since%%&*}" 'map(select(.updated_at >= $s))' <<<"$json")
[[ -n "$paginate" ]] || json=$(jq --argjson n "$per_page" '.[:$n]' <<<"$json")
jq -r "$filter" <<<"$json"
EOF
  printf '#!/bin/sh\nexit 97\n' >"$bin/sudo"
  chmod +x "$bin/gh" "$bin/sudo"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  BODY_LOG="$BATS_TEST_TMPDIR/body.log"
  GH_BODY_LOG="$BATS_TEST_TMPDIR/gh-body.log"
  : >"$GH_LOG"
  : >"$BODY_LOG"
  : >"$GH_BODY_LOG"
  rm -rf "$BATS_TEST_TMPDIR/runner-temp" "$BATS_TEST_TMPDIR/summary" "$GH_LOG.failed" "$GH_LOG.grouped" "$GH_LOG.kept"
  mkdir -p "$BATS_TEST_TMPDIR/runner-temp"
  step_run issues "Create issues" >"$BATS_TEST_TMPDIR/step.sh"
  run env -C "$ws" PATH="$bin:$PATH" GH_LOG="$GH_LOG" BODY_LOG="$BODY_LOG" GH_TITLES="${GH_TITLES:-}" \
    GH_OTHER_TITLES="${GH_OTHER_TITLES:-}" GH_FAIL="${GH_FAIL:-}" GH_FAIL_LABEL="${GH_FAIL_LABEL:-}" GH_HAS_ISSUES="${GH_HAS_ISSUES:-}" GH_API_FAIL="${GH_API_FAIL:-}" \
    GH_CREATE_FAIL="${GH_CREATE_FAIL:-}" GH_CREATE_FAIL_HOST="${GH_CREATE_FAIL_HOST:-}" GITHUB_REPOSITORY=owner/fork \
    GH_POINTS="${GH_POINTS:-}" GH_CREATE_LIMIT="${GH_CREATE_LIMIT:-}" GH_COMMENT_LIMIT="${GH_COMMENT_LIMIT:-}" GH_GROUPED_LIMIT="${GH_GROUPED_LIMIT:-}" GH_GROUPED_FAIL="${GH_GROUPED_FAIL:-}" GH_GROUPED_KEPT="${GH_GROUPED_KEPT:-}" ISSUE_RETRY_S=0 \
    GH_BODY_LOG="$GH_BODY_LOG" BIG_BODY="${BIG_BODY:-}" GH_BODY="${GH_BODY:-}" MOVED_BLOCK="${MOVED_BLOCK:-}" MOVED_AUR="${MOVED_AUR:-}" RUN_URL=https://example.invalid/run \
    GH_COMMENTS="${GH_COMMENTS:-}" GH_VIEW_FAIL="${GH_VIEW_FAIL:-}" GH_COMMENTS_FAIL="${GH_COMMENTS_FAIL:-}" OTHERS_KEY="${OTHERS_KEY:-}" NOTICES_ONLY="${NOTICES_ONLY:-false}" NEWER="${NEWER:-${NOTICES_ONLY:-false}}" \
    GH_CLOSED_TITLES="${GH_CLOSED_TITLES:-}" GITHUB_RUN_ATTEMPT="${GITHUB_RUN_ATTEMPT:-1}" GH_LATER="${GH_LATER:-}" GH_CHANGED="${GH_CHANGED:-}" \
    RUN_CREATED="${RUN_CREATED:-2026-12-10T08:00:00Z}" GITHUB_RUN_ID=4007 GH_NEWER="${GH_NEWER:-}" GH_BODIES="${GH_BODIES:-}" RUNNER_TEMP="$BATS_TEST_TMPDIR/runner-temp" ISSUE_WRITE_PAUSE_MS=0 ISSUE_WRITE_MAX="${ISSUE_WRITE_MAX:-450}" \
    GITHUB_RUN_NUMBER=7 GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary" sh -e "$BATS_TEST_TMPDIR/step.sh"
}

# The list of every check run opens, edits or closes one issue
@test "check-updates: keeps one issue for the packages whose YAML names no source of their requirements" {
  local title="⚠️ Packages need a python or ruby key" body
  run_issue_step _requirements=$'foo\tpython'
  [ "$status" -eq 0 ]
  grep -qxF "issue create --title $title --label missing-key --body-file -" "$GH_LOG"
  # An open issue with the same list stays as it is
  printf 'foo\tpython\n' >"$BATS_TEST_TMPDIR/req"
  body=$(bash -c 'source "$1" && source "$2" && requirements_issue_body "$3"' _ "$BATS_TEST_DIRNAME"/../scripts/lib/{version,issue}.sh "$BATS_TEST_TMPDIR/req")
  GH_BODY=$body GH_TITLES="$title" run_issue_step _requirements=$'foo\tpython'
  [ "$status" -eq 0 ]
  no_call '^issue create'
  no_call '^issue edit'
  no_call '^issue close'
  # Another list edits it
  GH_BODY=$body GH_TITLES="$title" run_issue_step _requirements=$'foo\tpython\nbar\truby'
  [ "$status" -eq 0 ]
  grep -qxF "issue edit 41 --body-file -" "$GH_LOG"
  no_call '^issue create'
  no_call '^issue close'
  # An empty list closes it, and a run without the list leaves it
  GH_BODY=$body GH_TITLES="$title" run_issue_step _requirements=
  [ "$status" -eq 0 ]
  grep -qxF "issue close 41 --comment No package misses the source of its requirements in https://example.invalid/run." "$GH_LOG"
  GH_BODY=$body GH_TITLES="$title" run_issue_step foo=up_to_date
  [ "$status" -eq 0 ]
  no_call missing-key
  no_call '^issue close'
  # Repositories with Issues turned off get the notice of every issue step
  GH_HAS_ISSUES=false run_issue_step _requirements=$'foo\tpython'
  [ "$status" -eq 0 ]
  [ "$output" = "::notice::Issues are disabled in owner/fork, so the run opens no issue" ]
  # A list that fails stops the step before a second issue with the title opens
  GH_FAIL_LABEL=missing-key GH_TITLES="$title" run_issue_step _requirements=$'foo\tpython\nbar\truby'
  [ "$status" -ne 0 ]
  no_call '^issue create'
  no_call '^issue edit'
}

# The failed packages past the limits of GitHub get their issue after that of the missing keys
@test "check-updates: goes on after a failed read of or write to the issue of the missing keys" {
  local knob list
  for knob in GH_FAIL_LABEL=missing-key GH_VIEW_FAIL=1 GH_WRITE_FAIL=edit GH_WRITE_FAIL=close; do
    list=$'foo\tpython'
    [[ "$knob" != GH_WRITE_FAIL=close ]] || list=""
    export "${knob?}"
    GH_CREATE_LIMIT=1 GH_TITLES="⚠️ Packages need a python or ruby key" run_issue_step a="check_failed: boom" _requirements="$list"
    unset "${knob%%=*}"
    grep -qx 'issue create --title ❌ 1 failed packages of run 7 --label auto-update --body-file -' "$GH_LOG"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::"*"missing-key"* || "$output" == *"::error::"*"Packages need a python or ruby key"* ]]
  done
}

@test "check-updates: an open issue of another package holds back no issue" {
  GH_TITLES="❌ foo-bar: update failed" run_issue_step foo="update_failed: boom"
  [ "$status" -eq 0 ]
  grep -q '^issue create --title ❌ foo: update failed ' "$GH_LOG"
}

@test "check-updates: an open issue of the package holds back another one" {
  GH_TITLES="❌ foo: check failed" run_issue_step foo="update_failed: boom"
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: an open issue of the package that another account opened holds back no issue" {
  GH_OTHER_TITLES="❌ foo: check failed" run_issue_step foo="update_failed: boom"
  [ "$status" -eq 0 ]
  grep -q '^issue create --title ❌ foo: update failed ' "$GH_LOG"
}

# Prints what function $1 of scripts/lib/issue.sh writes for status $2 of package foo
failure_text() {
  local dir="$BATS_TEST_TMPDIR/failed"
  mkdir -p "$dir"
  printf '%s\n' "$2" >"$dir/foo"
  bash -c 'source "$1" && source "$2" && "$3" "$4" https://example.invalid/old' _ \
    "$BATS_TEST_DIRNAME"/../scripts/lib/{version,issue}.sh "$1" "$dir/foo"
}

# The newest error of an open failure issue is that of its newest comment by the workflow, or of its body
@test "check-updates: the open failure issue of a package gets a comment when the error changes" {
  local late='https://e.org/x: Operation timed out after 30001 milliseconds with 0 bytes received' comment bot
  GH_TITLES="❌ foo: check failed" GH_BODY=$(failure_text failure_issue_body "check_failed: boom") \
    run_issue_step foo="check_failed: boom"
  [ "$status" -eq 0 ]
  no_issue_write
  GH_TITLES="❌ foo: check failed" GH_BODY=$(failure_text failure_issue_body "check_failed: boom") \
    run_issue_step foo="check_failed: gone"
  [ "$status" -eq 0 ]
  grep -qx 'issue comment 41 --body-file -' "$GH_LOG"
  no_call '^issue create'
  # The open issue of a failed update takes the failed check
  GH_TITLES="❌ foo: update failed" GH_BODY=$(failure_text failure_issue_body "update_failed: boom") \
    run_issue_step foo="check_failed: boom"
  [ "$status" -eq 0 ]
  grep -qx 'issue comment 41 --body-file -' "$GH_LOG"
  # curl counts the time and the bytes of each try anew
  GH_TITLES="❌ foo: check failed" GH_BODY=$(failure_text failure_issue_body "check_failed: $late") \
    run_issue_step foo="check_failed: ${late/30001 milliseconds with 0/30002 milliseconds with 512}"
  [ "$status" -eq 0 ]
  no_issue_write
  comment=$(failure_text failure_comment "check_failed: gone")
  bot=$(jq -n --arg b "$comment" '[{user: {login: "github-actions[bot]"}, body: $b}]')
  GH_COMMENTS=$bot GH_TITLES="❌ foo: check failed" GH_BODY=$(failure_text failure_issue_body "check_failed: boom") \
    run_issue_step foo="check_failed: gone"
  [ "$status" -eq 0 ]
  no_issue_write
  GH_COMMENTS=${bot/github-actions\[bot\]/mal} GH_TITLES="❌ foo: check failed" \
    GH_BODY=$(failure_text failure_issue_body "check_failed: boom") run_issue_step foo="check_failed: gone"
  [ "$status" -eq 0 ]
  grep -qx 'issue comment 41 --body-file -' "$GH_LOG"
  # A key inside the error is text of upstream, and the key the workflow writes after it counts
  GH_TITLES="❌ foo: check failed" GH_BODY=$(failure_text failure_issue_body "check_failed: boom"$'\n'"$comment") \
    run_issue_step foo="check_failed: gone"
  [ "$status" -eq 0 ]
  grep -qx 'issue comment 41 --body-file -' "$GH_LOG"
}

@test "check-updates: the issue step finds an open issue behind 30 others" {
  GH_TITLES="$(printf '❌ pkg%s: check failed\n' {1..30})"$'\n❌ foo: update failed' \
    run_issue_step foo="update_failed: boom"
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

# The notice of a push has one run to be written, so a failure at the issue of another package fails the step at its end
@test "check-updates: goes on after a failed read of or comment on the open failure issue of a package" {
  local knob
  for knob in GH_VIEW_FAIL=1 GH_COMMENTS_FAIL=1 GH_WRITE_FAIL=comment; do
    export "${knob?}"
    GH_TITLES="❌ abc: update failed" run_issue_step abc="update_failed: boom" zed="updated: 2.0" _alerts=$'zed\tnotice\tCheck it'
    unset "${knob%%=*}"
    grep -qx 'issue create --title 🔔 zed: 2.0 notice --label update-notice --body-file -' "$GH_LOG"
    [ "$status" -eq 1 ]
    [[ "$knob" == GH_WRITE_FAIL=* ]] || no_call '^issue comment'
  done
}

@test "check-updates: goes on after a failed read of or write to the open issue of a held update" {
  local knob alerts=$'foo\thold\tRaise makedepends\nzed\tnotice\tCheck it'
  for knob in GH_WRITE_FAIL=comment GH_WRITE_FAIL=edit GH_VIEW_FAIL=1 GH_COMMENTS_FAIL=1; do
    export "${knob?}"
    GH_TITLES="✋ foo: update held" GH_BODY=$(held_body "held: 29+1" $'foo\thold\tRaise makedepends' https://example.invalid/old) \
      run_issue_step foo="held: 29+2" zed="updated: 2.0" _alerts="$alerts"
    unset "${knob%%=*}"
    grep -qx 'issue create --title 🔔 zed: 2.0 notice --label update-notice --body-file -' "$GH_LOG"
    [ "$status" -eq 1 ]
    # The next run finds the old version in the body and writes both
    [[ "$knob" == GH_WRITE_FAIL=edit ]] || no_call '^issue edit'
  done
}

@test "check-updates: goes on after a failed read of or write to the open issue of a moved source" {
  local knob
  for knob in GH_BRANCH_FAIL=1 GH_VIEW_FAIL=1 GH_WRITE_FAIL=edit; do
    export "${knob?}"
    GH_TITLES="✋ abc: source moved" run_issue_step abc="moved: 1.0" def="moved: 1.0" zed="updated: 2.0" \
      _moved=$'abc\t1\tsha256sums\tx\ta\tb\t\ndef\t1\tsha256sums\tx\ta\tb\t' _alerts=$'zed\tnotice\tCheck it'
    unset "${knob%%=*}"
    grep -qx 'issue create --title 🔔 zed: 2.0 notice --label update-notice --body-file -' "$GH_LOG"
    [ "$status" -eq 1 ]
    [[ "$knob" == GH_WRITE_FAIL=* ]] || no_call '^issue edit'
    # The link of each issue of a moved source names the default branch
    if [[ "$knob" == GH_BRANCH_FAIL=1 ]]; then
      no_call '^issue create --title ✋ def: source moved '
    else
      grep -q '^issue create --title ✋ def: source moved ' "$GH_LOG"
    fi
  done
}

# The next run makes these writes
@test "check-updates: writes to open issues past the limits of GitHub fail no step" {
  local pairs keyed="⚠️ Packages need a python or ruby key"
  GH_WRITE_LIMIT=edit GH_TITLES="✋ abc: source moved" run_issue_step abc="moved: 1.0" _moved=$'abc\t1\tsha256sums\tx\ta\tb\t'
  [ "$status" -eq 0 ]
  grep -q '^issue edit 41 ' "$GH_LOG"
  GH_WRITE_LIMIT=edit GH_TITLES="✋ foo: update held" GH_BODY=$(held_body "held: 29+1" $'foo\thold\tRaise makedepends' https://example.invalid/old) \
    run_issue_step foo="held: 29+2" _alerts=$'foo\thold\tRaise makedepends'
  [ "$status" -eq 0 ]
  grep -q '^issue edit 41 ' "$GH_LOG"
  GH_WRITE_LIMIT=comment GH_TITLES="❌ abc: update failed" run_issue_step abc="update_failed: boom"
  [ "$status" -eq 0 ]
  grep -q '^issue comment 41 ' "$GH_LOG"
  mapfile -t pairs < <(host_failures 3 api.github.com a)
  GH_WRITE_LIMIT=comment GH_BODY=$(named_host_body 2) GH_TITLES="❌ api.github.com: 5 packages failed to check" \
    run_issue_step "${pairs[@]}" "a4=unchecked: the check ran out of its 20 minutes in this run"
  [ "$status" -eq 0 ]
  grep -q '^issue comment 41 ' "$GH_LOG"
  GH_WRITE_LIMIT=edit GH_TITLES=$keyed run_issue_step _requirements=$'foo\tpython'
  [ "$status" -eq 0 ]
  grep -q '^issue edit 41 ' "$GH_LOG"
  GH_WRITE_LIMIT=close GH_TITLES=$keyed run_issue_step _requirements=
  [ "$status" -eq 0 ]
  grep -q '^issue close 41 ' "$GH_LOG"
}

@test "check-updates: the issue step fails when the open issues cannot be listed" {
  GH_FAIL=1 run_issue_step foo="update_failed: boom"
  [ "$status" -ne 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: goes on after a failed list of the issues of one label" {
  GH_FAIL_LABEL=auto-update run_issue_step abc="update_failed: boom" zed="updated: 2.0" _alerts=$'zed\tnotice\tCheck it'
  grep -qx 'issue create --title 🔔 zed: 2.0 notice --label update-notice --body-file -' "$GH_LOG"
  no_call '^issue create --title ❌'
  [ "$status" -eq 1 ]
  # The run cannot tell which notices are open, so their bodies go into the log
  GH_FAIL_LABEL=update-notice run_issue_step abc="update_failed: boom" yes="updated: 2.0" zed="updated: 2.0" \
    _alerts=$'zed\tnotice\tCheck the port' _others=$'yes\t2.0-1\tc3\tJohn\tFix'
  grep -q '^issue create --title ❌ abc: update failed ' "$GH_LOG"
  no_call '^issue create --title 🔔'
  [[ "$output" == *"Check the port"* ]]
  [[ "$output" == *$'\n'"body"$'\n'* ]]
  [ "$status" -eq 1 ]
}

# GH_FAIL fails each list, so the step reads has_issues before any list
@test "check-updates: the issue step gives a notice when Issues are disabled" {
  GH_HAS_ISSUES=false GH_FAIL=1 run_issue_step foo="update_failed: boom"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::Issues are disabled in owner/fork"* ]]
  run grep -c -e '^issue ' -e '/issues?' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the issue step skips issues only when GitHub says Issues are off" {
  GH_HAS_ISSUES=null run_issue_step foo="update_failed: boom"
  [ "$status" -eq 0 ]
  grep -q '^issue create --title ❌ foo: update failed ' "$GH_LOG"
}

# Without the answer the step goes on. With Issues off GitHub lists no issue and refuses each new one
@test "check-updates: a failed read of whether Issues are on loses no notice" {
  GH_API_FAIL=1 run_issue_step foo="update_failed: boom" zed="updated: 2.0" _alerts=$'zed\tnotice\tCheck the port'
  [ "$status" -eq 0 ]
  grep -q '^issue create --title ❌ foo: update failed ' "$GH_LOG"
  grep -qx 'issue create --title 🔔 zed: 2.0 notice --label update-notice --body-file -' "$GH_LOG"
  GH_API_FAIL=1 GH_WRITE_FAIL=create run_issue_step foo="update_failed: boom" zed="updated: 2.0" _alerts=$'zed\tnotice\tCheck the port'
  [ "$status" -eq 1 ]
  [[ "$output" == *"Check the port"* ]]
}

@test "check-updates: the issue step asks GitHub nothing when no package failed" {
  run_issue_step foo=up_to_date bar="new_version: 2.0.0"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "check-updates: the issue step asks GitHub nothing for an update in its cooldown" {
  run_issue_step foo="cooldown: 2026-11-12"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "check-updates: the issue step opens an issue for a held update" {
  run_issue_step foo="held: 29+1" _alerts=$'foo\thold\tRaise makedepends'
  [ "$status" -eq 0 ]
  grep -qx 'label create update-held --color fbca04 --description Update waits for a hand edit' "$GH_LOG"
  grep -qx 'issue create --title ✋ foo: update held --label update-held --body-file -' "$GH_LOG"
}

@test "check-updates: the issue step opens no issue for a held update that only waits for another" {
  run_issue_step bar="held: 0.0.43" _alerts=$'bar\twait\tWaits for the held update of foo'
  [ "$status" -eq 0 ]
  [[ "$output" == *"bar waits for the package of its project and gets no issue"* ]]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the issue step opens an issue for a held update that waits and holds" {
  run_issue_step bar="held: 0.0.43" _alerts=$'bar\twait\tWaits for the held update of foo\nbar\thold\tOwn note'
  [ "$status" -eq 0 ]
  grep -qx 'issue create --title ✋ bar: update held --label update-held --body-file -' "$GH_LOG"
}

# Prints the body of the held issue of package foo with status $1 and the lines $2 of _alerts for run URL $3
held_body() {
  local dir="$BATS_TEST_TMPDIR/held"
  mkdir -p "$dir"
  printf '%s\n' "$1" >"$dir/foo"
  printf '%s\n' "$2" >"$dir/_alerts"
  bash -c 'source "$1" && source "$2" && alert_issue_body "$3" "$4"' _ "$BATS_TEST_DIRNAME"/../scripts/lib/{version,issue}.sh "$dir/foo" "$3"
}

# Fails when the step wrote to an issue
no_issue_write() {
  no_call '^issue create' && no_call '^issue comment' && no_call '^issue edit'
}

@test "check-updates: the open issue of a held update at the version and notes of the run gets no write" {
  local notes=$'foo\thold\tRaise makedepends'
  GH_TITLES=$'❌ bar: check failed\n✋ foo: update held' GH_BODY=$(held_body "held: 29+2" "$notes" https://example.invalid/run) \
    run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Issue already open: ✋ foo: update held"* ]]
  no_issue_write
  # The Run line names the run that wrote the body
  GH_TITLES=$'✋ foo: update held' GH_BODY=$(held_body "held: 29+2" "$notes" https://example.invalid/old) \
    run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  no_issue_write
}

@test "check-updates: the open issue of a held update at the version of the run takes other notes into its body alone" {
  local old=$'foo\thold\tRaise makedepends' notes=$'foo\thold\tRaise makedepends\nfoo\tnotice\tCreate the old major' body
  GH_TITLES=$'✋ foo: update held' GH_BODY=$(held_body "held: 29+2" "$old" https://example.invalid/old) \
    run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue [a-z]* 41 --body-file' "$GH_LOG")" = "issue edit 41 --body-file -" ]
  # The same notes in a code block in place of the list
  body=$(held_body "held: 29+2" "$notes" https://example.invalid/old)
  body=$(awk '/^- `.*`$/ { if (!inside) print "```"; inside = 1; print substr($0, 4, length($0) - 4); next }
    inside { print "```"; inside = 0 } 1' <<<"$body")
  [[ "$body" == *$'\n```\nRaise makedepends\nCreate the old major\n```\n'* ]]
  GH_TITLES=$'✋ foo: update held' GH_BODY=$body run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue [a-z]* 41 --body-file' "$GH_LOG")" = "issue edit 41 --body-file -" ]
}

@test "check-updates: a new held version comments the old and the new version on the open issue before the edit of its body" {
  local notes=$'foo\thold\tRaise makedepends'
  GH_TITLES=$'✋ foo: update held' GH_BODY=$(held_body "held: 29+1" "$notes" https://example.invalid/old) \
    run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue [a-z]* 41 --body-file' "$GH_LOG")" = $'issue comment 41 --body-file -\nissue edit 41 --body-file -' ]
  grep -qx 'held_comment .status/foo 29+1 https://example.invalid/run' "$BODY_LOG"
  no_call '^issue create'
  # Bodies without the Held version line name no old version
  GH_TITLES=$'✋ foo: update held' GH_BODY=body run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue [a-z]* 41 --body-file' "$GH_LOG")" = $'issue comment 41 --body-file -\nissue edit 41 --body-file -' ]
  grep -qx 'held_comment .status/foo  https://example.invalid/run' "$BODY_LOG"
}

@test "check-updates: a new held version that the newest held key of the workflow names edits the body alone" {
  local notes=$'foo\thold\tRaise makedepends' bot='"user": {"login": "github-actions[bot]"}'
  GH_COMMENTS="[{$bot, \"body\": \"comment\n\n<!-- held: 29+2 -->\"}]" GH_TITLES=$'✋ foo: update held' \
    GH_BODY=$(held_body "held: 29+1" "$notes" https://example.invalid/old) run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue [a-z]* 41 --body-file' "$GH_LOG")" = "issue edit 41 --body-file -" ]
  # The versions 29+2, 29+3 and back to 29+2 give three comments
  GH_COMMENTS="[{$bot, \"body\": \"comment\n\n<!-- held: 29+2 -->\"}, {$bot, \"body\": \"comment\n\n<!-- held: 29+3 -->\"}]" \
    GH_TITLES=$'✋ foo: update held' GH_BODY=$(held_body "held: 29+3" "$notes" https://example.invalid/old) \
    run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue [a-z]* 41 --body-file' "$GH_LOG")" = $'issue comment 41 --body-file -\nissue edit 41 --body-file -' ]
  # Anyone can comment on an issue
  GH_COMMENTS='[{"user": {"login": "mal"}, "body": "<!-- held: 29+2 -->"}]' GH_TITLES=$'✋ foo: update held' \
    GH_BODY=$(held_body "held: 29+1" "$notes" https://example.invalid/old) run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue [a-z]* 41 --body-file' "$GH_LOG")" = $'issue comment 41 --body-file -\nissue edit 41 --body-file -' ]
}

# The next run finds the old version in the body and writes both
@test "check-updates: a refused comment of a new held version skips the edit of the body" {
  local notes=$'foo\thold\tRaise makedepends'
  ISSUE_WRITE_MAX=1 GH_TITLES=$'✋ foo: update held' GH_BODY=$(held_body "held: 29+1" "$notes" https://example.invalid/old) \
    run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  no_issue_write
  GH_COMMENT_LIMIT=1 GH_TITLES=$'✋ foo: update held' GH_BODY=$(held_body "held: 29+1" "$notes" https://example.invalid/old) \
    run_issue_step foo="held: 29+2" _alerts="$notes"
  [ "$status" -eq 0 ]
  grep -qx 'issue comment 41 --body-file -' "$GH_LOG"
  no_call '^issue edit'
}

@test "check-updates: the issue step opens an issue for a notice of a published update" {
  run_issue_step foo="updated: 29+1" bar="downgrade: 1.0" \
    _alerts=$'foo\tnotice\tCreate the package for the old major\nbar\tnotice\tCheck the old line'
  [ "$status" -eq 0 ]
  grep -qx 'label create update-notice --color 1d76db --description Published update needs a hand edit' "$GH_LOG"
  grep -qx 'issue create --title 🔔 foo: 29+1 notice --label update-notice --body-file -' "$GH_LOG"
  grep -qx 'issue create --title 🔔 bar: 1.0 notice --label update-notice --body-file -' "$GH_LOG"
}

@test "check-updates: an open notice of the version holds back another one" {
  GH_TITLES=$'🔔 foo: 29+1 notice\n✋ foo: update held' \
    run_issue_step foo="updated: 29+1" _alerts=$'foo\tnotice\tCreate the package for the old major'
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

# The run of a push whose YAML commit is missing can give its notice, and the maintainer can close it
@test "check-updates: a notice created after the commit of a synced push holds back another one" {
  GH_CLOSED_TITLES='🔔 foo: 2.0 notice' run_issue_step foo="updated: 2.0" _alerts=$'foo\tnotice\tCheck it' \
    _synced=$'foo\t2026-12-10T06:30:00Z'
  [ "$status" -eq 0 ]
  no_call '^issue create'
  # Notices created before the commit belong to an earlier push
  GH_CLOSED_TITLES='🔔 foo: 2.0 notice' run_issue_step foo="updated: 2.0" _alerts=$'foo\tnotice\tCheck it' \
    _synced=$'foo\t2026-12-10T08:00:00Z'
  [ "$status" -eq 0 ]
  grep -qx 'issue create --title 🔔 foo: 2.0 notice --label update-notice --body-file -' "$GH_LOG"
  # A failed list of those notices fails the step, as a failed list of any issues does
  GH_FAIL_LABEL=update-notice GH_CLOSED_TITLES='🔔 foo: 2.0 notice' run_issue_step foo="updated: 2.0" \
    _alerts=$'foo\tnotice\tCheck it' _synced=$'foo\t2026-12-10T06:30:00Z'
  [ "$status" -ne 0 ]
  grep -q '^api repos/owner/fork/issues?labels=update-notice&state=all&since=2026-12-10T06:30:00Z&' "$GH_LOG"
  no_call '^issue create'
}

# Lists of closed and later notices tell whether GitHub has the notice of a push, so without them its body goes into the log
@test "check-updates: goes on after a failed list of the notices that hold back another one" {
  local list alerts=$'abc\tnotice\tCheck the port\nzed\tnotice\tCheck it' others=$'yes\t2.0-1\tc3\tJohn\tFix'
  local synced=$'abc\t2026-12-10T06:30:00Z\nyes\t2026-12-10T06:30:00Z'
  # Closed issues of a re-run
  GITHUB_RUN_ATTEMPT=2 GH_FAIL_LIST='labels=update-notice&state=closed' run_issue_step abc="updated: 2.0" yes="updated: 2.0" \
    _alerts=$'abc\tnotice\tCheck the port' _others="$others" _without=$'zed\t2.0\taarch64'
  [ "$status" -eq 1 ]
  [[ "$output" == *"Check the port"* && "$output" == *$'\n'"body"$'\n'* ]]
  [ "$(grep '^issue create' "$GH_LOG")" = "issue create --title ⚠️ zed: 2.0 without aarch64 --label arch-missing --body-file -" ]
  # The next run opens an arch issue
  GITHUB_RUN_ATTEMPT=2 GH_FAIL_LIST='labels=arch-missing&state=closed' run_issue_step zed="updated: 2.0" \
    _without=$'zed\t2.0\taarch64' _others=$'zed\t2.0-1\tc3\tJohn\tFix'
  [ "$status" -eq 1 ]
  [ "$(grep '^issue create' "$GH_LOG")" = "issue create --title 🔔 zed: commits by others in the AUR --label update-notice --body-file -" ]
  # Notices created or changed after the commit of a synced push
  for list in state=all state=closed; do
    GH_FAIL_LIST="labels=update-notice&$list&since=2026-12-10T06:30:00Z" run_issue_step abc="updated: 2.0" yes="updated: 2.0" \
      zed="updated: 2.0" _alerts="$alerts" _others="$others" _synced="$synced"
    [ "$status" -eq 1 ]
    grep -q '^issue create --title 🔔 zed: 2.0 notice ' "$GH_LOG"
    if [[ "$list" == state=all ]]; then
      no_call '^issue create --title 🔔 abc: '
      [[ "$output" == *"Check the port"* ]]
    else
      no_call '^issue create --title 🔔 yes: '
      [[ "$output" == *$'\n'"body"$'\n'* ]]
    fi
  done
  # Notices of later runs in an older re-run
  NOTICES_ONLY=true GITHUB_RUN_ATTEMPT=2 GH_FAIL_LIST='labels=update-notice&state=all' run_issue_step abc="updated: 2.0" \
    yes="updated: 2.0" _alerts=$'abc\tnotice\tCheck the port' _others="$others"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Check the port"* ]]
  [ "$(grep '^issue create' "$GH_LOG")" = "issue create --title 🔔 yes: commits by others in the AUR --label update-notice --body-file -" ]
}

# The run of a push whose YAML commit is missing can give its list of commits by others, as a notice or as a comment
# on an older one, and the maintainer can close it
@test "check-updates: a closed notice that a synced push changed holds back its list of commits by others" {
  local key title='🔔 foo: commits by others in the AUR'
  key=$(printf '7%.0s' {1..64})
  GH_CLOSED_TITLES=$title GH_CHANGED=$title GH_BODY="<!-- others: $key -->" run_issue_step foo="updated: 2.0" \
    _others=$'foo\t2.0-1\tc1\tJane\tFix' _synced=$'foo\t2026-12-10T08:00:00Z'
  [ "$status" -eq 0 ]
  no_call '^issue \(create\|comment\)'
  # Notices changed before the commit belong to an earlier push
  GH_CLOSED_TITLES=$title GH_BODY="<!-- others: $key -->" run_issue_step foo="updated: 2.0" \
    _others=$'foo\t2.0-1\tc1\tJane\tFix' _synced=$'foo\t2026-12-10T08:00:00Z'
  [ "$status" -eq 0 ]
  grep -qx "issue create --title $title --label update-notice --body-file -" "$GH_LOG"
  # Closed notices of other commits by others hold nothing back
  GH_CLOSED_TITLES=$title GH_BODY="<!-- others: other -->" run_issue_step foo="updated: 2.0" \
    _others=$'foo\t2.0-1\tc1\tJane\tFix' _synced=$'foo\t2026-12-10T06:30:00Z'
  [ "$status" -eq 0 ]
  grep -qx "issue create --title $title --label update-notice --body-file -" "$GH_LOG"
}

# Each package keeps the notice of its newest version with notes, and titles with no version stay open
@test "check-updates: a new notice closes the notices of other versions of the package" {
  local titles=$'🔔 foo: 29 notice\n🔔 foo: commits by others in the AUR\n🔔 foo-bar: 29 notice\n🔔 foo: 29+0 notice\n🔔 foo: read this notice'
  GH_TITLES=$titles run_issue_step foo="updated: 29+1" _alerts=$'foo\tnotice\tCreate the package for the old major'
  [ "$status" -eq 0 ]
  grep -q '^issue create --title 🔔 foo: 29+1 notice ' "$GH_LOG"
  [ "$(grep '^issue close' "$GH_LOG" | cut -d ' ' -f 3)" = $'41\n44' ]
  # The open notice of the version closes none, and neither does a notice that GitHub refuses
  GH_TITLES=$titles$'\n🔔 foo: 29+1 notice' run_issue_step foo="updated: 29+1" _alerts=$'foo\tnotice\tCreate the package'
  [ "$status" -eq 0 ]
  no_call '^issue close'
  GH_CREATE_FAIL=1 GH_TITLES=$titles run_issue_step foo="updated: 29+1" _alerts=$'foo\tnotice\tCreate the package'
  [ "$status" -ne 0 ]
  no_call '^issue close'
}

@test "check-updates: the issue step opens one notice for each package with commits of others under its push" {
  GH_TITLES=$'🔔 bar: commits by others in the AUR' run_issue_step foo="updated: 1.1" bar="updated: 2.0" \
    _others=$'foo\t1.1-1\tc1\tJane\tFix\nfoo\t1.1-1\tc2\tJane\tAdd\nbar\t2.0-1\tc3\tJohn\tFix'
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "1" ]
  grep -qx 'issue create --title 🔔 foo: commits by others in the AUR --label update-notice --body-file -' "$GH_LOG"
  grep -qx 'others_issue_body .status/foo https://example.invalid/run' "$BODY_LOG"
}

@test "check-updates: the issue step comments the list of a push on the open notice of commits by others" {
  GH_TITLES=$'🔔 bar: commits by others in the AUR' GH_BODY=body run_issue_step bar="updated: 2.0" \
    _others=$'bar\t2.0-1\tc3\tJohn\tFix'
  [ "$status" -eq 0 ]
  grep -qx 'issue comment 41 --body-file -' "$GH_LOG"
  grep -qx 'others_comment .status/bar https://example.invalid/run' "$BODY_LOG"
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the issue step comments no list whose key ends the notice or a comment of the workflow" {
  local mark
  mark="<!-- others: $(printf '7%.0s' {1..64}) -->"
  GH_TITLES=$'🔔 bar: commits by others in the AUR' GH_BODY=$'body\n'"$mark" run_issue_step bar="updated: 2.0" \
    _others=$'bar\t2.0-1\tc3\tJohn\tFix'
  [ "$status" -eq 0 ]
  [[ "$output" == *"Issue already open: 🔔 bar: commits by others in the AUR"* ]]
  [ -z "$(grep '^issue comment' "$GH_LOG")" ]
  GH_COMMENTS=$(jq -n --arg b "comment"$'\n'"$mark" '[{user: {login: "github-actions[bot]"}, body: $b}]') \
  GH_TITLES=$'🔔 bar: commits by others in the AUR' GH_BODY=body run_issue_step bar="updated: 2.0" _others=$'bar\t2.0-1\tc3\tJohn\tFix'
  [ "$status" -eq 0 ]
  [ -z "$(grep '^issue comment' "$GH_LOG")" ]
  # Anyone can comment on an issue, and subjects of others stand in the body beside the key
  GH_COMMENTS=$(jq -n --arg b "$mark" '[{user: {login: "mal"}, body: $b}]') \
  GH_TITLES=$'🔔 bar: commits by others in the AUR' GH_BODY="c1  <Mal>  unsigned  $mark" run_issue_step bar="updated: 2.0" \
    _others=$'bar\t2.0-1\tc3\tJohn\tFix'
  [ "$status" -eq 0 ]
  grep -qx 'issue comment 41 --body-file -' "$GH_LOG"
}

@test "check-updates: the issue step gives a notice for commits of others when Issues are disabled" {
  GH_HAS_ISSUES=false GH_FAIL=1 run_issue_step foo="updated: 1.1" _others=$'foo\t1.1-1\tc1\tJane\tFix'
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::Issues are disabled in owner/fork"* ]]
}

@test "check-updates: the issue step opens no notice for an update that was not published or has no notice" {
  run_issue_step foo="new_version: 29+1" bar="updated: 2.0" baz="up_to_date" \
    _alerts=$'foo\tnotice\tNot published\nbarfly\tnotice\tAnother package\nbaz\tnotice\tUp to date'
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the issue step opens an issue for a newer aurtomator release" {
  run_issue_step _upstream="newer: 0.7.0"
  [ "$status" -eq 0 ]
  grep -qx 'label create aurtomator-update --color 0e8a16 --description Newer aurtomator release' "$GH_LOG"
  grep -qx 'issue create --title 🚀 aurtomator 0.7.0 available --label aurtomator-update --body-file -' "$GH_LOG"
}

@test "check-updates: an open issue of the release holds back another one" {
  GH_TITLES=$'🚀 aurtomator 0.7.0 available' run_issue_step _upstream="newer: 0.7.0"
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the issue step opens nothing for aurtomator at its latest release" {
  run_issue_step _upstream="current: 0.7.0"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "check-updates: the issue step gives a notice for a newer aurtomator release when Issues are disabled" {
  GH_HAS_ISSUES=false GH_FAIL=1 run_issue_step _upstream="newer: 0.7.0"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::Issues are disabled in owner/fork"* ]]
  run grep -c '^issue ' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the issue step gives a notice for a held update when Issues are disabled" {
  GH_HAS_ISSUES=false GH_FAIL=1 run_issue_step foo="held: 29+1"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::Issues are disabled in owner/fork"* ]]
  run grep -c '^issue ' "$GH_LOG"
  [ "$output" = "0" ]
  GH_HAS_ISSUES=false GH_FAIL=1 run_issue_step foo="updated: 29+1" _alerts=$'foo\tnotice\tNote'
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::Issues are disabled in owner/fork"* ]]
}

@test "check-updates: the issue step opens an issue for a package published without some arches" {
  run_issue_step foo=up_to_date _without=$'foo\t28+23\taarch64 riscv64'
  [ "$status" -eq 0 ]
  grep -qx 'label create arch-missing --color e99695 --description Published without some arches' "$GH_LOG"
  grep -qx 'issue create --title ⚠️ foo: 28+23 without aarch64 riscv64 --label arch-missing --body-file -' "$GH_LOG"
  [ "$(cat "$BODY_LOG")" = "arch_issue_body foo 28+23 aarch64 riscv64 https://example.invalid/run" ]
}

@test "check-updates: an open arch issue of the package holds back another one" {
  GH_TITLES='⚠️ foo: 28+22 without aarch64' run_issue_step _without=$'foo\t28+23\taarch64 riscv64'
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

# Such lines come from YAMLs that yq cannot read
@test "check-updates: opens no arch issue for a package that _without names alone" {
  run_issue_step _without=$'foo\nbar\t1.0\taarch64'
  [ "$status" -eq 0 ]
  [ "$(grep '^issue create' "$GH_LOG")" = "issue create --title ⚠️ bar: 1.0 without aarch64 --label arch-missing --body-file -" ]
}

@test "check-updates: an open arch issue of another package holds back no issue" {
  GH_TITLES='⚠️ foo-bar: 1.0 without aarch64' run_issue_step _without=$'foo\t28+23\taarch64'
  [ "$status" -eq 0 ]
  grep -q '^issue create --title ⚠️ foo: 28+23 without aarch64 ' "$GH_LOG"
}

@test "check-updates: the issue step gives a notice for arches out when Issues are disabled" {
  GH_HAS_ISSUES=false GH_FAIL=1 run_issue_step _without=$'foo\t28+23\taarch64'
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::Issues are disabled in owner/fork"* ]]
  run grep -c '^issue ' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the issue step asks GitHub nothing for an empty _without" {
  run_issue_step foo=up_to_date _without=
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

# Prints a name=status pair for each of $1 packages, named $3 and a number, whose
# check, or $4 when it is update, failed on host $2, and the pair of its line of _hosts
host_failures() {
  local i
  for ((i = 1; i <= $1; i++)); do
    printf '%s\n' "$3$i=${4:-check}_failed: https://$2/repos/o/$3$i/tags: The requested URL returned error: 503" \
      "_hosts=$3$i"$'\t'"$2"
  done
}

@test "check-updates: 5 packages whose check failed on one host share one issue" {
  local pairs
  mapfile -t pairs < <(host_failures 5 api.github.com a)
  run_issue_step "${pairs[@]}" b="check_failed: https://github.com/o/b: error: 503" c="update_failed: boom"
  [ "$status" -eq 0 ]
  grep -qx 'issue create --title ❌ api.github.com: 5 packages failed to check --label auto-update --body-file -' "$GH_LOG"
  grep -q '^issue create --title ❌ b: check failed ' "$GH_LOG"
  grep -q '^issue create --title ❌ c: update failed ' "$GH_LOG"
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "3" ]
  grep -qx 'host_issue_body .status api.github.com https://example.invalid/run a1 a2 a3 a4 a5' "$BODY_LOG"
}

@test "check-updates: 5 packages whose update failed on one host share one issue apart from its failed checks" {
  local pairs
  mapfile -t pairs < <(host_failures 5 aur.archlinux.org u update && host_failures 5 aur.archlinux.org c)
  run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  grep -qx 'issue create --title ❌ aur.archlinux.org: 5 packages failed to update --label auto-update --body-file -' "$GH_LOG"
  grep -qx 'issue create --title ❌ aur.archlinux.org: 5 packages failed to check --label auto-update --body-file -' "$GH_LOG"
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "2" ]
  grep -qx 'host_issue_body .status aur.archlinux.org https://example.invalid/run u1 u2 u3 u4 u5' "$BODY_LOG"
  grep -qx 'host_issue_body .status aur.archlinux.org https://example.invalid/run c1 c2 c3 c4 c5' "$BODY_LOG"
}

@test "check-updates: 4 packages whose check failed on one host get an issue each" {
  local pairs
  mapfile -t pairs < <(host_failures 4 api.github.com a)
  run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  run grep -c '^issue create --title ❌ a[1-4]: check failed ' "$GH_LOG"
  [ "$output" = "4" ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "4" ]
}

@test "check-updates: an open issue of the host holds back another one, whatever its count" {
  local pairs
  mapfile -t pairs < <(host_failures 6 api.github.com a)
  GH_TITLES="❌ api.github.com: 9 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

# The body of the open issue names packages a1 to $1 of the host
named_host_body() {
  local i
  printf 'Host: `api.github.com`\nStatus: check failed\nRun: https://example.invalid/old\n'
  for ((i = 1; i <= $1; i++)); do
    printf '\nPackage: `a%s`\n\n```\nerror\n```\n' "$i"
  done
}

# The body of the open issue of the failed updates of aur.archlinux.org names packages u1 to $1
named_update_body() {
  local i
  printf 'Host: `aur.archlinux.org`\nStatus: update failed\nRun: https://example.invalid/old\n'
  for ((i = 1; i <= $1; i++)); do
    printf '\nPackage: `u%s`\n\n```\nerror\n```\n' "$i"
  done
}

@test "check-updates: the open issue of the failed updates of a host holds back its failed updates alone" {
  local pairs
  mapfile -t pairs < <(host_failures 2 aur.archlinux.org u update)
  GH_TITLES="❌ aur.archlinux.org: 5 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  run grep -c '^issue create --title ❌ u[12]: update failed ' "$GH_LOG"
  [ "$output" = "2" ]
  # Runs under the count name the new package in a comment
  GH_BODY=$(named_update_body 1) GH_TITLES="❌ aur.archlinux.org: 5 packages failed to update" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue comment 41 --body-file -" ]
  [[ "$(<"$BATS_TEST_TMPDIR/gh-body.log.last")" == *'`u2`'* && "$(<"$BATS_TEST_TMPDIR/gh-body.log.last")" != *'`u1`'* ]]
  # Full runs rewrite the body and the title
  mapfile -t pairs < <(host_failures 6 aur.archlinux.org u update)
  GH_BODY=$(named_update_body 5) GH_TITLES="❌ aur.archlinux.org: 5 packages failed to update" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue comment 41 --body-file -
issue edit 41 --title ❌ aur.archlinux.org: 6 packages failed to update --body-file -" ]
  grep -qx 'host_issue_body .status aur.archlinux.org https://example.invalid/run u1 u2 u3 u4 u5 u6' "$BODY_LOG"
}

# Packages that start to fail on a host with an open issue go into it, and a comment names them
@test "check-updates: rewrites the open issue of a host when its failed packages change" {
  local pairs
  mapfile -t pairs < <(host_failures 6 api.github.com a)
  GH_BODY=$(named_host_body 5) GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue comment 41 --body-file -
issue edit 41 --title ❌ api.github.com: 6 packages failed to check --body-file -" ]
  grep -qx 'host_issue_body .status api.github.com https://example.invalid/run a1 a2 a3 a4 a5 a6' "$BODY_LOG"
  # Re-runs after a newer run leave it to that run
  NEWER=true GH_BODY=$(named_host_body 5) GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
  # The same packages leave the issue as it is
  GH_BODY=$(named_host_body 6) GH_TITLES="❌ api.github.com: 6 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
  # Packages that recovered leave the body without a comment
  GH_BODY=$(named_host_body 7) GH_TITLES="❌ api.github.com: 7 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue edit 41 --title ❌ api.github.com: 6 packages failed to check --body-file -" ]
  # Bodies that count packages without names change with the count alone
  GH_BODY=$(named_host_body 2)$'\n\nThis issue has no room for the errors of `a3` and 1 more package.' \
  GH_TITLES="❌ api.github.com: 4 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue edit 41 --title ❌ api.github.com: 6 packages failed to check --body-file -" ]
  GH_BODY=$(named_host_body 2)$'\n\nThis issue has no room for the errors of `a3` and 3 more packages.' \
  GH_TITLES="❌ api.github.com: 6 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
}

# Runs that leave packages of the host unchecked count fewer failures than the issue, so they name the new ones alone
@test "check-updates: names a new failed package of a host in its open issue in a run under the count" {
  local pairs comment bot next_failures
  mapfile -t pairs < <(host_failures 3 api.github.com a)
  GH_BODY=$(named_host_body 2) GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}" \
    "a4=unchecked: the check ran out of its 20 minutes in this run"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue comment 41 --body-file -" ]
  comment=$(<"$BATS_TEST_TMPDIR/gh-body.log.last")
  # Re-runs after a newer run leave the comment to that run
  NEWER=true GH_BODY=$(named_host_body 2) GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}" \
    "a4=unchecked: the check ran out of its 20 minutes in this run"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
  GH_BODY=$(named_host_body 3) GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
  # Such runs leave the body as it is, and the comments of the workflow on that body name the packages that joined
  bot=$(jq -n --arg b "$comment" '[{user: {login: "github-actions[bot]"}, body: $b}]')
  GH_COMMENTS=$bot GH_BODY=$(named_host_body 2) GH_TITLES="❌ api.github.com: 5 packages failed to check" \
    run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
  GH_COMMENTS=${bot/github-actions\[bot\]/mal} GH_BODY=$(named_host_body 2) \
  GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue comment 41 --body-file -" ]
  # Full runs write the body anew without the packages that recovered, and a package that fails again gets a comment again
  GH_COMMENTS=$bot GH_BODY=$(named_host_body 2 | sed 's|/old$|/full|') \
  GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue comment 41 --body-file -" ]
  # Bodies that count packages without names can count the new package, so they get no comment
  mapfile -t next_failures < <(host_failures 1 api.github.com c)
  GH_BODY=$(named_host_body 2)$'\n\nThis issue has no room for the errors of `a3` and 3 more packages.' \
  GH_TITLES="❌ api.github.com: 6 packages failed to check" run_issue_step "${pairs[@]}" "${next_failures[@]}"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
}

# Packages that a run leaves unchecked stay in the body of their host issue, so such runs name the packages that join
# it in a comment alone
@test "check-updates: keeps the packages of a host issue that the run left unchecked" {
  local pairs next_failures comment bot
  local -a unchecked=("a4=unchecked: the check ran out of its 20 minutes in this run" "a5=unchecked: the check ran out of its 20 minutes in this run"
    "a6=unchecked: the check ran out of its 20 minutes in this run")
  mapfile -t pairs < <(host_failures 3 api.github.com a)
  mapfile -t next_failures < <(host_failures 3 api.github.com c)
  GH_BODY=$(named_host_body 6) GH_TITLES="❌ api.github.com: 6 packages failed to check" \
    run_issue_step "${pairs[@]}" "${next_failures[@]}" "${unchecked[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue comment 41 --body-file -" ]
  comment=$(<"$BATS_TEST_TMPDIR/gh-body.log.last")
  # The comment names the packages that joined, and the next such run leaves the issue as it is
  bot=$(jq -n --arg b "$comment" '[{user: {login: "github-actions[bot]"}, body: $b}]')
  GH_COMMENTS=$bot GH_BODY=$(named_host_body 6) GH_TITLES="❌ api.github.com: 6 packages failed to check" \
    run_issue_step "${pairs[@]}" "${next_failures[@]}" "${unchecked[@]}"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
  # Runs that add no package read no comments
  mapfile -t pairs < <(host_failures 5 api.github.com a)
  GH_BODY=$(named_host_body 6) GH_TITLES="❌ api.github.com: 6 packages failed to check" \
    run_issue_step "${pairs[@]}" "${unchecked[2]}"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
  no_call '/comments'
  # Bodies that count packages without names can count the unchecked package
  GH_BODY=$(named_host_body 2)$'\n\nThis issue has no room for the errors of `a3` and 3 more packages.' \
  GH_TITLES="❌ api.github.com: 6 packages failed to check" run_issue_step "${pairs[@]}" "${unchecked[2]}"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
}

# Packages whose update waits for a later run passed their check, so they stay in the issue of failed updates alone
@test "check-updates: keeps the packages of a host issue whose update waits for a later run" {
  local pairs next_failures
  mapfile -t pairs < <(host_failures 5 aur.archlinux.org u update)
  mapfile -t next_failures < <(host_failures 1 aur.archlinux.org w update)
  GH_BODY=$(named_update_body 6) GH_TITLES="❌ aur.archlinux.org: 6 packages failed to update" \
    run_issue_step "${pairs[@]}" "u6=new_version: 2.0"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
  # The packages that join it get a comment alone
  GH_BODY=$(named_update_body 6) GH_TITLES="❌ aur.archlinux.org: 6 packages failed to update" \
    run_issue_step "${pairs[@]}" "${next_failures[@]}" "u6=new_version: 2.0"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue comment 41 --body-file -" ]
  # Bodies that count packages without names can count the waiting package
  GH_BODY=$(named_update_body 2)$'\n\nThis issue has no room for the errors of `u3` and 3 more packages.' \
  GH_TITLES="❌ aur.archlinux.org: 6 packages failed to update" run_issue_step "${pairs[@]}" "u6=new_version: 2.0"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
  # Unchecked packages stay in the issue of failed updates too
  GH_BODY=$(named_update_body 6) GH_TITLES="❌ aur.archlinux.org: 6 packages failed to update" \
    run_issue_step "${pairs[@]}" "u6=unchecked: the check ran out of its 20 minutes in this run"
  [ "$status" -eq 0 ]
  no_call '^issue \(edit\|comment\|create\)'
  mapfile -t pairs < <(host_failures 5 api.github.com a)
  GH_BODY=$(named_host_body 6) GH_TITLES="❌ api.github.com: 6 packages failed to check" \
    run_issue_step "${pairs[@]}" "a6=new_version: 2.0"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue edit 41 --title ❌ api.github.com: 5 packages failed to check --body-file -" ]
  GH_BODY=$(named_host_body 2)$'\n\nThis issue has no room for the errors of `a3` and 3 more packages.' \
  GH_TITLES="❌ api.github.com: 6 packages failed to check" run_issue_step "${pairs[@]}" "a6=new_version: 2.0"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG")" = "issue edit 41 --title ❌ api.github.com: 5 packages failed to check --body-file -" ]
}

# Runs leave a host issue that GitHub gives no body or comments of as it is, open the other issues and fail at the end
@test "check-updates: goes on after a failed read of the open issue of a host" {
  local pairs
  mapfile -t pairs < <(host_failures 6 api.github.com a)
  GH_VIEW_FAIL=1 GH_BODY=$(named_host_body 5) GH_TITLES="❌ api.github.com: 5 packages failed to check" \
    run_issue_step "${pairs[@]}" "foo=update_failed: boom"
  [ "$status" -eq 1 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG" | cut -d ' ' -f 1-4)" = "issue create --title ❌" ]
  grep -q '^issue create --title ❌ foo: update failed ' "$GH_LOG"
  # Runs under the count read the issue once for all its packages
  mapfile -t pairs < <(host_failures 3 api.github.com a)
  GH_VIEW_FAIL=1 GH_BODY=$(named_host_body 2) GH_TITLES="❌ api.github.com: 5 packages failed to check" \
    run_issue_step "${pairs[@]}" "foo=update_failed: boom" "a4=unchecked: the check ran out of its 20 minutes in this run"
  [ "$status" -eq 1 ]
  [ "$(grep -c '^issue view' "$GH_LOG")" = 1 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG" | cut -d ' ' -f 1-4)" = "issue create --title ❌" ]
  grep -q '^issue create --title ❌ foo: update failed ' "$GH_LOG"
  GH_COMMENTS_FAIL=1 GH_BODY=$(named_host_body 1) GH_TITLES="❌ api.github.com: 5 packages failed to check" \
    run_issue_step "${pairs[@]}" "foo=update_failed: boom" "a4=unchecked: the check ran out of its 20 minutes in this run"
  [ "$status" -eq 1 ]
  [ "$(grep -c '/comments' "$GH_LOG")" = 1 ]
  [ "$(grep -E '^issue (create|edit|comment|close)' "$GH_LOG" | cut -d ' ' -f 1-4)" = "issue create --title ❌" ]
  grep -q '^issue create --title ❌ foo: update failed ' "$GH_LOG"
}

# Unchecked packages leave fewer failures of the host than HOST_ISSUE_MIN, and its issue stays open
@test "check-updates: opens no issue of a package whose host has an open issue" {
  local pairs
  mapfile -t pairs < <(host_failures 3 api.github.com a)
  GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}" \
    "a4=unchecked: the check ran out of its 20 minutes in this run" "a5=unchecked: the check ran out of its 20 minutes in this run" \
    b="check_failed: https://github.com/o/b: error: 503" c="update_failed: https://api.github.com/x: error: 503"
  [ "$status" -eq 0 ]
  grep -q '^issue create --title ❌ b: check failed ' "$GH_LOG"
  grep -q '^issue create --title ❌ c: update failed ' "$GH_LOG"
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "2" ]
}

@test "check-updates: only the title of the host issue holds it back" {
  local pairs
  mapfile -t pairs < <(host_failures 5 api.github.com a)
  GH_TITLES=$'❌ apixgithubxcom: 9 packages failed to check\n❌ api.github.com: 9 packages failed to check twice\n❌ api.github.com: many packages failed to check' \
    run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  grep -qx 'issue create --title ❌ api.github.com: 5 packages failed to check --label auto-update --body-file -' "$GH_LOG"
}

@test "check-updates: the issue step creates each label once and lists its open issues once" {
  local pairs
  mapfile -t pairs < <(host_failures 5 api.github.com a)
  run_issue_step "${pairs[@]}" b="check_failed: boom" c="update_failed: boom" d="held: 1.0" e="held: 2.0"
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "5" ]
  run grep -c '^label create auto-update ' "$GH_LOG"
  [ "$output" = "1" ]
  run grep -c '^api repos/owner/fork/issues?labels=auto-update&' "$GH_LOG"
  [ "$output" = "1" ]
  run grep -c '^label create update-held ' "$GH_LOG"
  [ "$output" = "1" ]
  run grep -c '^api repos/owner/fork/issues?labels=update-held&' "$GH_LOG"
  [ "$output" = "1" ]
}

@test "check-updates: goes on after a failed write to the open issue of a host" {
  local pairs verb
  mapfile -t pairs < <(host_failures 6 api.github.com a)
  for verb in edit comment; do
    GH_WRITE_FAIL=$verb GH_BODY=$(named_host_body 5) GH_TITLES="❌ api.github.com: 5 packages failed to check" \
      run_issue_step "${pairs[@]}" zed="updated: 2.0" _alerts=$'zed\tnotice\tCheck it'
    grep -qx 'issue create --title 🔔 zed: 2.0 notice --label update-notice --body-file -' "$GH_LOG"
    [ "$status" -eq 1 ]
  done
  # Runs under the count comment after the loop over the packages, before the lists of commits by others
  mapfile -t pairs < <(host_failures 3 api.github.com a)
  GH_WRITE_FAIL=comment GH_BODY=$(named_host_body 2) GH_TITLES="❌ api.github.com: 5 packages failed to check" \
    run_issue_step "${pairs[@]}" zed="updated: 2.0" _others=$'zed\t2.0-1\tc3\tJohn\tFix' \
    "a4=unchecked: the check ran out of its 20 minutes in this run"
  grep -q '^issue create --title 🔔 zed: commits by others in the AUR ' "$GH_LOG"
  [ "$status" -eq 1 ]
}

# Bodies that name a package hold back its comment in every later run
@test "check-updates: a package joins the body of a host issue only once a comment names it" {
  local pairs comments
  mapfile -t pairs < <(host_failures 6 api.github.com a)
  GH_COMMENT_LIMIT=1 GH_BODY=$(named_host_body 5) GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  grep -qx 'issue comment 41 --body-file -' "$GH_LOG"
  no_call '^issue edit'
  # The label takes the first write of the run and the comment the second
  ISSUE_WRITE_MAX=2 GH_BODY=$(named_host_body 5) GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  grep -qx 'issue comment 41 --body-file -' "$GH_LOG"
  no_call '^issue edit'
  # The next run finds the comment on that body and writes the body alone
  comments=$(jq -n --rawfile b "$GH_BODY_LOG.last" '[{user: {login: "github-actions[bot]"}, body: $b}]')
  GH_COMMENTS=$comments GH_BODY=$(named_host_body 5) GH_TITLES="❌ api.github.com: 5 packages failed to check" run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  grep -q '^issue edit 41 --title ❌ api.github.com: 6 packages failed to check ' "$GH_LOG"
  no_call '^issue comment'
}

# Packages of a refused host issue would get no issue at all
@test "check-updates: the packages of a refused host issue get issues of their own" {
  local pairs
  mapfile -t pairs < <(host_failures 5 api.github.com a)
  GH_CREATE_FAIL_HOST=1 run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::Could not create the issue ❌ api.github.com: 5 packages failed to check: GraphQL: body is too long"* ]]
  run grep -c '^issue create --title ❌ a[1-5]: check failed ' "$GH_LOG"
  [ "$output" = "5" ]
}

# Linux refuses one argument over 128 KiB, and the 60000 characters of a host issue can take
# three times as many bytes
@test "check-updates: gh gets the body of an issue on stdin" {
  local pairs
  mapfile -t pairs < <(host_failures 5 api.github.com a)
  BIG_BODY=1 run_issue_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  grep -qx 'issue create --title ❌ api.github.com: 5 packages failed to check --label auto-update --body-file -' "$GH_LOG"
  [ "$(cat "$GH_BODY_LOG")" = 180000 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "1" ]
}

# awk compares two fields that look like numbers as numbers, and 1e2 and 100 are both 100
@test "check-updates: opens no notice issue from the alerts of another package" {
  run_issue_step 1e2="updated: 2.0" _alerts=$'100\tnotice\tCheck the old line'
  [ "$status" -eq 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: a refused issue gives a warning with the error of gh" {
  GH_CREATE_FAIL=1 run_issue_step foo="update_failed: boom" bar="held: 1.0"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::Could not create the issue ❌ foo: update failed: HTTP 502: Bad Gateway (https://api.github.com/graphql) second line"* ]]
  [[ "$output" == *"::warning::Could not create the issue ✋ bar: update held: HTTP 502: Bad Gateway (https://api.github.com/graphql) second line"* ]]
}

# The job token has 1000 GraphQL points an hour, and each write takes about 3 of them
@test "check-updates: the failed packages past the GraphQL points of the run share one issue" {
  GH_POINTS=106 run_issue_step a="check_failed: boom" b="check_failed: boom" c="check_failed: boom" d="update_failed: boom"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue create' "$GH_LOG" | sed 's/ --label.*//')" = $'issue create --title ❌ a: check failed\nissue create --title ❌ 3 failed packages of run 7' ]
}

@test "check-updates: the failed packages that GitHub refuses for its rate limits share one issue" {
  GH_CREATE_LIMIT=1 run_issue_step a="check_failed: boom" b="update_failed: boom"
  [ "$status" -eq 0 ]
  [[ "$output" != *"::warning::"* ]]
  grep -qx 'issue create --title ❌ 2 failed packages of run 7 --label auto-update --body-file -' "$GH_LOG"
}

# GitHub asks for a minute after a refusal for its limits, and failures without an issue fail the step
@test "check-updates: a refused issue of the failed packages gets one more try, then fails the step" {
  GH_CREATE_LIMIT=1 GH_GROUPED_LIMIT=1 run_issue_step a="check_failed: boom" b="update_failed: boom"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^issue create --title ❌ 2 failed packages of run 7 ' "$GH_LOG")" -eq 2 ]
  GH_CREATE_LIMIT=1 GH_GROUPED_LIMIT=2 run_issue_step a="check_failed: boom" b="update_failed: boom"
  [ "$status" -eq 1 ]
  [ "$(grep -c '^issue create --title ❌ 2 failed packages of run 7 ' "$GH_LOG")" -eq 2 ]
  [[ "$output" == *"::error::"*"❌ 2 failed packages of run 7"* ]]
  # Other refusals get the same try
  GH_CREATE_LIMIT=1 GH_GROUPED_FAIL=1 run_issue_step a="check_failed: boom" b="update_failed: boom"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^issue create --title ❌ 2 failed packages of run 7 ' "$GH_LOG")" -eq 2 ]
  GH_CREATE_LIMIT=1 GH_GROUPED_FAIL=2 run_issue_step a="check_failed: boom" b="update_failed: boom"
  [ "$status" -eq 1 ]
  [ "$(grep -c '^issue create --title ❌ 2 failed packages of run 7 ' "$GH_LOG")" -eq 2 ]
  # Without the list the run cannot tell whether GitHub created the issue, so it makes no second one
  GH_FAIL_RETRY=1 GH_CREATE_LIMIT=1 GH_GROUPED_FAIL=1 run_issue_step a="check_failed: boom" b="update_failed: boom"
  [ "$status" -eq 1 ]
  [ "$(grep -c '^issue create --title ❌ 2 failed packages of run 7 ' "$GH_LOG")" -eq 1 ]
  [[ "$output" == *"::error::"*"❌ 2 failed packages of run 7"* ]]
  # GitHub can create the issue that it answers with an error, and the try finds it open
  GH_CREATE_LIMIT=1 GH_GROUPED_FAIL=1 GH_GROUPED_KEPT=1 run_issue_step a="check_failed: boom" b="update_failed: boom"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^issue create --title ❌ 2 failed packages of run 7 ' "$GH_LOG")" -eq 1 ]
}

# Re-runs of a run can fail on other packages than its first attempt
@test "check-updates: the open issue of the failed packages of the run holds back another one" {
  GH_CREATE_LIMIT=1 GH_TITLES=$'❌ 3 failed packages of run 7' run_issue_step a="check_failed: boom" b="update_failed: boom"
  [ "$status" -eq 0 ]
  no_call '^issue create --title ❌ 2 failed packages'
  # The issue of another run holds back none
  GH_CREATE_LIMIT=1 GH_TITLES=$'❌ 2 failed packages of run 6\n❌ 2 failed packages of run 70' run_issue_step a="check_failed: boom" \
    b="update_failed: boom"
  [ "$status" -eq 0 ]
  grep -qx 'issue create --title ❌ 2 failed packages of run 7 --label auto-update --body-file -' "$GH_LOG"
}

# Close resolved issues closes each version notice of a package but the newest in a later run
@test "check-updates: goes on after a failed close of an older notice" {
  GH_WRITE_FAIL=close GH_TITLES="🔔 abc: 1.0 notice" run_issue_step abc="updated: 2.0" zed="updated: 2.0" \
    _alerts=$'abc\tnotice\tCheck it\nzed\tnotice\tCheck it'
  grep -q '^issue close 41 ' "$GH_LOG"
  grep -qx 'issue create --title 🔔 zed: 2.0 notice --label update-notice --body-file -' "$GH_LOG"
  [ "$status" -eq 0 ]
}

# Notices come from the records of one push, and failure issues come back in each run
# Each issue of the step sets created anew, and an open notice sets nothing
@test "check-updates: an open notice after a refused issue of another package fails no step" {
  GH_CREATE_FAIL=1 GH_TITLES=$'🔔 foo: 1.1 notice' run_issue_step a="update_failed: boom" foo="updated: 1.1" \
    _alerts=$'foo\tnotice\tCreate the package for the old major'
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::Could not create the issue ❌ a: update failed"* ]]
  [[ "$output" == *"Issue already open: 🔔 foo: 1.1 notice"* ]]
  [[ "$output" != *"::error::"* ]]
}

@test "check-updates: a push notice that GitHub refuses or defers fails the step with its body in the log" {
  local token
  GH_CREATE_FAIL=1 run_issue_step foo="updated: 1.1" _alerts=$'foo\tnotice\tCreate the package for the old major'
  [ "$status" -ne 0 ]
  # Workflow commands stop around the body, whose text comes from upstream
  [[ "$output" =~ ::stop-commands::([0-9a-f]{32}) ]]
  token=${BASH_REMATCH[1]}
  [[ "$output" == *"::stop-commands::$token"$'\n'*"Create the package for the old major"*$'\n'"::$token::"* ]]
  GH_CREATE_LIMIT=1 run_issue_step bar="updated: 2.0" _others=$'bar\t2.0-1\tc3\tJohn\tFix'
  [ "$status" -ne 0 ]
  grep -qx 'others_issue_body .status/bar https://example.invalid/run' "$BODY_LOG"
  GH_CREATE_FAIL=1 run_issue_step foo="update_failed: boom"
  [ "$status" -eq 0 ]
  # The list of a push on the open notice past the writes of the run or refused by GitHub goes the same way
  ISSUE_WRITE_MAX=0 GH_TITLES=$'🔔 bar: commits by others in the AUR' GH_BODY=body run_issue_step bar="updated: 2.0" \
    _others=$'bar\t2.0-1\tc3\tJohn\tFix'
  [ "$status" -ne 0 ]
  no_call '^issue comment'
  [[ "$output" =~ ::stop-commands::([0-9a-f]{32}) ]]
  token=${BASH_REMATCH[1]}
  [[ "$output" == *"::stop-commands::$token"$'\n'"comment"$'\n'"::$token::"* ]]
  GH_COMMENT_LIMIT=1 GH_TITLES=$'🔔 bar: commits by others in the AUR' GH_BODY=body run_issue_step bar="updated: 2.0" \
    _others=$'bar\t2.0-1\tc3\tJohn\tFix'
  [ "$status" -ne 0 ]
  [[ "$output" == *$'\n'"comment"$'\n'* ]]
}

# Lists that the run cannot compare with the open or closed notice go into the log
@test "check-updates: goes on after a failed read of a notice of commits by others" {
  local title="🔔 abc: commits by others in the AUR" others=$'abc\t2.0-1\tc1\tJane\tFix\nzed\t2.0-1\tc3\tJohn\tFix'
  GH_VIEW_FAIL=1 GH_TITLES=$title run_issue_step abc="updated: 2.0" zed="updated: 2.0" _others="$others"
  grep -q '^issue create --title 🔔 zed: commits by others in the AUR ' "$GH_LOG"
  [ "$status" -eq 1 ]
  no_call '^issue comment'
  [[ "$output" == *$'\n'"comment"$'\n'* ]]
  GH_VIEW_FAIL=1 GITHUB_RUN_ATTEMPT=2 GH_CLOSED_TITLES=$title GH_LATER=$title run_issue_step abc="updated: 2.0" zed="updated: 2.0" \
    _others="$others"
  grep -q '^issue view 61 ' "$GH_LOG"
  grep -q '^issue create --title 🔔 zed: commits by others in the AUR ' "$GH_LOG"
  no_call '^issue create --title 🔔 abc: '
  [ "$status" -eq 1 ]
  [[ "$output" == *$'\n'"body"$'\n'* ]]
}

# Runs the close step of the issues job with the name=status pairs as statuses; gh lists the
# issues of $GH_OPEN, the issues of another account of $GH_OTHER_OPEN and the pull requests of
# $GH_PULLS and logs to $GH_LOG, and the issue functions log to $BODY_LOG
run_close_step() {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin" pair
  rm -rf "$ws/.status"
  mkdir -p "$ws/.status" "$ws/aurtomator/scripts" "$bin"
  printf 'set -euo pipefail\nsource %q\nsource %q\n' "$BATS_TEST_DIRNAME"/../scripts/lib/{version,issue}.sh >"$ws/aurtomator/scripts/lib.sh"
  cat >>"$ws/aurtomator/scripts/lib.sh" <<'EOF'
close_comment() { echo "close_comment $*" >>"$BODY_LOG" && echo comment; }
arch_close_comment() { echo "arch_close_comment $*" >>"$BODY_LOG" && echo comment; }
notice_close_comment() { echo "notice_close_comment $*" >>"$BODY_LOG" && echo comment; }
EOF
  for pair in "$@"; do
    # Each failed check adds its line to _hosts
    if [[ "${pair%%=*}" == _hosts ]]; then
      printf '%s\n' "${pair#*=}" >>"$ws/.status/_hosts"
    else
      printf '%s\n' "${pair#*=}" >"$ws/.status/${pair%%=*}"
    fi
  done
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
cmd="$1 $2" filter="" paginate=""
while (($#)); do
  [[ "$1" != --jq ]] || filter=$2
  [[ "$1" != --paginate ]] || paginate=1
  shift
done
# Lines of number and title as REST issues of the label by account $3, with pull_request for pull requests
rest_issues() {
  { grep "^[0-9]* $emoji" <<<"$1" || true; } |
    jq -Rn --argjson pull "$2" --arg login "$3" '[inputs | capture("^(?<number>[0-9]+) (?<title>.*)$") | .number |= tonumber |
      .user = {login: $login} | if $pull then .pull_request = {} else . end]'
}
# gh answers with the JSON of the API and applies --jq to it
case "$cmd" in
  "api repos/owner/fork") json="{\"has_issues\": ${GH_HAS_ISSUES:-true}}" ;;
  # gh issue list --label searches, and a search stops at 1000 issues
  "issue list") exit 2 ;;
  "api repos/owner/fork/issues?labels="*)
    [[ -z "${GH_FAIL:-}" ]] || exit 1
    label=${cmd#*labels=}
    label=${label%%&*}
    case "$label" in
      auto-update) emoji="❌" ;;
      update-held) emoji="✋" ;;
      aurtomator-update) emoji="🚀" ;;
      arch-missing) emoji="⚠️" ;;
      update-notice) emoji="🔔" ;;
      *) exit 2 ;;
    esac
    per_page=30
    [[ "$cmd" != *"per_page="* ]] || per_page=${cmd##*per_page=}
    json=$(jq -n --argjson a "$(rest_issues "${GH_OPEN:-}" false 'github-actions[bot]')" \
      --argjson b "$(rest_issues "${GH_PULLS:-}" true 'github-actions[bot]')" --argjson c "$(rest_issues "${GH_OTHER_OPEN:-}" false mallory)" '$c + $a + $b')
    # gh reads the pages after the first with --paginate alone
    [[ -n "$paginate" ]] || json=$(jq --argjson n "$per_page" '.[:$n]' <<<"$json")
    ;;
  "issue view")
    [[ -z "${GH_VIEW_FAIL:-}" ]] || exit 1
    json=$(jq -n --arg b "${GH_BODY:-}" '{body: $b}')
    ;;
  *) exit 0 ;;
esac
if [[ -n "$filter" ]]; then
  jq -r "$filter" <<<"$json"
else
  printf '%s\n' "$json"
fi
EOF
  chmod +x "$bin/gh"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  BODY_LOG="$BATS_TEST_TMPDIR/body.log"
  : >"$GH_LOG"
  : >"$BODY_LOG"
  step_run issues "${CLOSE_STEP:-Close resolved issues}" >"$BATS_TEST_TMPDIR/step.sh"
  rm -rf "$BATS_TEST_TMPDIR/runner-temp"
  mkdir -p "$BATS_TEST_TMPDIR/runner-temp"
  run env -C "$ws" PATH="$bin:$PATH" GH_LOG="$GH_LOG" BODY_LOG="$BODY_LOG" GH_OPEN="${GH_OPEN:-}" GH_PULLS="${GH_PULLS:-}" GH_FAIL="${GH_FAIL:-}" GH_VIEW_FAIL="${GH_VIEW_FAIL:-}" \
    GH_OTHER_OPEN="${GH_OTHER_OPEN:-}" GH_HAS_ISSUES="${GH_HAS_ISSUES:-}" GITHUB_REPOSITORY=owner/fork GH_BODY="${GH_BODY:-}" \
    RUNNER_TEMP="$BATS_TEST_TMPDIR/runner-temp" ISSUE_WRITE_PAUSE_MS=0 ISSUE_WRITE_MAX="${ISSUE_WRITE_MAX:-450}" UPDATED="${UPDATED:-true}" \
    RUN_URL=https://example.invalid/run sh -e "$BATS_TEST_TMPDIR/step.sh"
}

# Repository at $BATS_TEST_TMPDIR/ws with README.md and two package YAMLs, and the copies that
# Hand over took from builder in $BATS_TEST_TMPDIR/results, with the given file=text edits
make_commit_repo() {
  local ws="$BATS_TEST_TMPDIR/ws" results="$BATS_TEST_TMPDIR/results" pair
  mkdir -p "$ws/packages" "$results/packages"
  git -C "$ws" init -q -b main
  echo "readme" >"$ws/README.md"
  echo "current: 1.0" >"$ws/packages/foo.yml"
  echo "current: 1.0" >"$ws/packages/bar.yml"
  git -C "$ws" add .
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m init
  cp "$ws/README.md" "$results/README.md"
  cp "$ws/packages/"*.yml "$results/packages/"
  for pair in "$@"; do
    mkdir -p "$(dirname "$results/${pair%%=*}")"
    printf '%s\n' "${pair#*=}" >"$results/${pair%%=*}"
  done
}

# Users can have git sign every commit, which would start their pinentry from these tests
@test "workflows: the commits of the tests read no git config of the user" {
  local home="$BATS_TEST_TMPDIR/user-home"
  mkdir -p "$home"
  printf '[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = false\n' >"$home/.gitconfig"
  HOME="$home" XDG_CONFIG_HOME="$home/.config" make_commit_repo
  [ "$(git -C "$BATS_TEST_TMPDIR/ws" log --format=%s)" = init ]
}

# The tree of HEAD in the repository of make_commit_repo, as gh lists it,
# with the sha of file $1 replaced, or $1 left out when $2 is "gone"
moved_tree() {
  git -C "$BATS_TEST_TMPDIR/ws" ls-tree -r HEAD | awk -v f="$1" -v how="${2:-}" '
    $4 == f { if (how == "gone") next; $3 = "0123456789012345678901234567890123456789" }
    { print $4 " " $3 }'
}

# The tree of HEAD in the repository of make_commit_repo, as gh lists it, with each name as it is
api_tree() {
  git -C "$BATS_TEST_TMPDIR/ws" ls-tree -r -z HEAD | while IFS=$'\t' read -r -d '' meta path; do
    printf '%s %s\n' "$path" "${meta##* }"
  done
}

# The tree of HEAD in the repository of make_commit_repo, as gh lists it, with file $1 holding
# text $2 on the branch; the gh of write_git_data_gh serves that text as its blob
branch_tree() {
  local sha
  mkdir -p "$BATS_TEST_TMPDIR/blobs"
  sha=$(printf '%s\n' "$2" | git hash-object --stdin)
  printf '%s\n' "$2" >"$BATS_TEST_TMPDIR/blobs/$sha"
  git -C "$BATS_TEST_TMPDIR/ws" ls-tree -r HEAD | awk -v f="$1" -v sha="$sha" '$4 == f { $3 = sha } { print $4 " " $3 }'
}

# Writes $1/gh, which answers the Git Data API requests of the steps of publish for the repository
# of make_commit_repo, as run_commit_step describes, and logs each call to $GH_LOG
write_git_data_gh() {
  cat >"$1/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
endpoint=$2 filter="" inputs=0
while (($#)); do
  case "$1" in
    --jq) filter=$2 ;;
    --input)
      inputs=$((inputs + 1))
      if [[ "$endpoint" == */git/blobs ]]; then
        cat -- "$2" | jq -c . >>"$GH_LOG.blobs"
      else
        cat -- "$2" >"$GH_LOG.tree"
      fi
      ;;
  esac
  shift
done
# gh answers with the JSON of the API and applies --jq to it. Recursive
# trees also list each directory, as an entry of type tree.
case "$endpoint" in
  "repos/owner/fork/git/ref/heads/${GH_REF:-main}") json="{\"object\": {\"sha\": \"$GH_HEAD\", \"type\": \"commit\"}}" ;;
  repos/owner/fork/git/commits/*) json='{"tree": {"sha": "tree-of-head"}}' ;;
  "repos/owner/fork/git/trees/tree-of-head?recursive=1")
    [[ -z "${GH_TREE_FAIL:-}" ]] || exit 1
    blobs=$(jq -Rn '[inputs | select(length > 0) | capture("^(?<path>.*) (?<sha>[0-9a-f]+)$") | . + {type: "blob"}]' <<<"$GH_TREE")
    # Directories carry the tree ids of git, from an index of these blobs in a scratch repository
    ids=$(
      export GIT_DIR="$GH_LOG.git" GIT_INDEX_FILE="$GH_LOG.index"
      unset GIT_TEST_ASSUME_DIFFERENT_OWNER
      rm -rf -- "$GIT_DIR" "$GIT_INDEX_FILE"
      git init -q --bare
      jq -j '.[] | "100644 \(.sha)\t\(.path)\u0000"' <<<"$blobs" | git update-index -z --index-info
      git ls-tree -r -t -z "$(git write-tree --missing-ok)" |
        jq -Rs 'split("\u0000") | map(select(test("^[0-7]+ tree ")) | split("\t") | {key: (.[1:] | join("\t")), value: .[0][-40:]}) | from_entries'
    )
    json=$(jq -n --argjson blobs "$blobs" --argjson ids "$ids" --arg cut "${GH_TREE_CUT:-}" \
      '{sha: "tree-of-head", truncated: ($cut != ""), tree: (($ids | to_entries | map({path: .key, type: "tree", sha: .value})) + $blobs)}')
    ;;
  repos/owner/fork/git/blobs)
    sha=$(tail -n 1 "$GH_LOG.blobs" | jq -r .content | command -p base64 -d | git hash-object --stdin)
    json="{\"sha\": \"$sha\"}"
    ;;
  # Blobs of branch_tree, base64 in lines as GitHub sends them
  repos/owner/fork/git/blobs/*)
    blob="$GH_BLOBS/${endpoint##*/}"
    [[ -f "$blob" ]] || exit 1
    json=$(command -p base64 -- "$blob" | jq -Rs '{content: ., encoding: "base64"}')
    ;;
  repos/owner/fork/git/trees)
    echo "inputs: $inputs" >>"$GH_LOG"
    [[ -z "${GH_CONTENT_FAIL:-}" ]] || ! jq -e 'any(.tree[]; has("content"))' "$GH_LOG.tree" >/dev/null || exit 1
    json='{"sha": "tree"}'
    ;;
  # The new tree lists the blob of each entry of the last tree request
  "repos/owner/fork/git/trees/tree?recursive=1")
    json=$(jq -c --arg keep "$GH_TREE_KEEPS" '.tree[] | select(.sha != null or has("content") or .path == $keep)' "$GH_LOG.tree" |
      while IFS= read -r entry; do
        sha=$(jq -r '.sha // empty' <<<"$entry")
        [[ -n "$sha" ]] || sha=$(jq -j .content <<<"$entry" | git hash-object --stdin)
        [[ -z "${GH_TREE_DIFFERS:-}" ]] || sha=0000000000000000000000000000000000000000
        jq -c --arg sha "$sha" '{path, type, sha: $sha}' <<<"$entry"
      done | jq -s --arg cut "${GH_NEW_TREE_CUT:-}" '{sha: "tree", truncated: ($cut != ""), tree: .}')
    ;;
  repos/owner/fork/git/commits) json='{"sha": "commit"}' ;;
  "repos/owner/fork/git/refs/heads/${GH_REF:-main}") json='{}' ;;
  *) exit 1 ;;
esac
if [[ -n "$filter" ]]; then
  jq -r "$filter" <<<"$json"
else
  printf '%s\n' "$json"
fi
EOF
  chmod +x "$1/gh"
}

# Runs the commit step of publish in the repository of make_commit_repo; gh takes the head of main
# and its tree from $GH_HEAD and $GH_TREE, or from HEAD without them, and logs to $GH_LOG. gh refuses
# a tree with the text of files with $GH_CONTENT_FAIL set, lists a wrong blob with $GH_TREE_DIFFERS,
# lists path $GH_TREE_KEEPS in the new tree when the tree request removes it, and marks the listing of
# the tree of the head cut with $GH_TREE_CUT and the listing of the new tree with $GH_NEW_TREE_CUT
run_commit_step() {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin"
  cat >"$bin/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SUDO_LOG"
[[ "$1 $2" == "-u builder" ]] || exit 97
shift 2
exec "$@"
EOF
  write_git_data_gh "$bin"
  chmod +x "$bin/sudo"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  : >"$GH_LOG"
  : >"$GH_LOG.blobs"
  : >"$SUDO_LOG"
  step_run publish "Commit changes via API" >"$BATS_TEST_TMPDIR/step.sh"
  run env -C "$ws" PATH="$bin:$PATH" GH_LOG="$GH_LOG" SUDO_LOG="$SUDO_LOG" REPO=owner/fork BRANCH="${COMMIT_BRANCH:-main}" GH_REF="${GH_REF:-main}" \
    GH_HEAD="${GH_HEAD:-$(git -C "$ws" rev-parse HEAD)}" GH_TREE_FAIL="${GH_TREE_FAIL:-}" GH_TREE_CUT="${GH_TREE_CUT:-}" GH_NEW_TREE_CUT="${GH_NEW_TREE_CUT:-}" RUNNER_TEMP="$BATS_TEST_TMPDIR" \
    GH_CONTENT_FAIL="${GH_CONTENT_FAIL:-}" GH_TREE_DIFFERS="${GH_TREE_DIFFERS:-}" GH_TREE_KEEPS="${GH_TREE_KEEPS:-}" \
    GH_TREE="${GH_TREE:-$(git -C "$ws" ls-tree -r HEAD | awk '{ print $4 " " $3 }')}" \
    RESULTS="$BATS_TEST_TMPDIR/results" GIT_TEST_ASSUME_DIFFERENT_OWNER=1 sh -e "$BATS_TEST_TMPDIR/step.sh"
}

MOVED=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

# Fails when gh got a call that matches $1. It is a function, because bats does
# not fail a test on a negated command that is not the last one.
no_call() {
  ! grep -q -e "$1" "$GH_LOG"
}

# Fails when the commit step wrote a blob or moved the branch
no_commit() {
  no_call "git/blobs" && no_call "git/refs/heads/main "
}

# Runs the step of publish that defers changed packages in the repository of make_commit_repo, with
# the prepared packages $@ in $BATS_TEST_TMPDIR/data/handoff and the gh of write_git_data_gh
run_defer_step() {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin" data="$BATS_TEST_TMPDIR/data" pkg
  mkdir -p "$bin"
  write_git_data_gh "$bin"
  rm -rf "$data"
  for pkg in "$@"; do
    mkdir -p "$data/handoff/prepared/$pkg"
    echo "pkgver=2.0" >"$data/handoff/prepared/$pkg/PKGBUILD"
  done
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  : >"$GH_LOG"
  step_run publish "Defer packages changed during the run" >"$BATS_TEST_TMPDIR/step.sh"
  ln -sfn "$BATS_TEST_DIRNAME/.." "$ws/aurtomator"
  run env -C "$ws" PATH="$bin:$PATH" GH_LOG="$GH_LOG" REPO=owner/fork BRANCH="${DEFER_BRANCH:-main}" GH_REF="${GH_REF:-main}" DATA="$data" \
    GH_BLOBS="$BATS_TEST_TMPDIR/blobs" RUNNER_TEMP="$BATS_TEST_TMPDIR" \
    GH_HEAD="${GH_HEAD:-$(git -C "$ws" rev-parse HEAD)}" GH_TREE_FAIL="${GH_TREE_FAIL:-}" GH_TREE_CUT="${GH_TREE_CUT:-}" \
    GH_TREE="${GH_TREE:-$(git -C "$ws" ls-tree -r HEAD | awk '{ print $4 " " $3 }')}" \
    GIT_TEST_ASSUME_DIFFERENT_OWNER=1 sh -e "$BATS_TEST_TMPDIR/step.sh"
}

# Prints the packages that the defer step listed for the next run
deferred() {
  cat "$BATS_TEST_TMPDIR/data/handoff/status/_unverified"
}

@test "check-updates: publish defers the packages whose YAML changed on the branch during the run" {
  local prepared="$BATS_TEST_TMPDIR/data/handoff/prepared" at
  at=$(step_index publish "Defer packages changed during the run")
  [ "$at" -gt "$(step_index publish "Keep the statuses after a failed verify")" ]
  [ "$at" -lt "$(step_index publish "Find packages to push")" ]
  make_commit_repo
  GH_HEAD=$MOVED GH_TREE="$(branch_tree packages/foo.yml $'current: 1.0\ncooldown_days: 3')" run_defer_step foo bar
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::packages/foo.yml changed on main during the run"* ]]
  [ ! -e "$prepared/foo" ]
  [ -f "$prepared/bar/PKGBUILD" ]
  [ "$(deferred)" = foo ]
  # The YAML of another directory with the same blob as the checkout is no YAML of the package
  GH_HEAD=$MOVED GH_TREE="$(branch_tree packages/foo.yml $'current: 1.0\ncooldown_days: 3')"$'\n'"archive/packages/foo.yml $(git -C "$BATS_TEST_TMPDIR/ws" rev-parse HEAD:packages/foo.yml)" \
    run_defer_step foo
  [ "$status" -eq 0 ]
  [ "$(deferred)" = foo ]
}

# The YAML commit of an earlier attempt of the run writes the state of its pushes alone, and a
# re-run of publish reports those pushes as its own
@test "check-updates: publish keeps the packages whose YAML on the branch moved in the state of a push alone" {
  local prepared="$BATS_TEST_TMPDIR/data/handoff/prepared"
  make_commit_repo
  GH_HEAD=$MOVED GH_TREE="$(branch_tree packages/foo.yml $'current: 2.0\nlast_updated: \'2026-12-17\'')" run_defer_step foo bar
  [ "$status" -eq 0 ]
  [ -f "$prepared/foo/PKGBUILD" ]
  [ -f "$prepared/bar/PKGBUILD" ]
  [ ! -e "$BATS_TEST_TMPDIR/data/handoff/status/_unverified" ]
  # A blob that gh does not give fails the step
  GH_HEAD=$MOVED GH_TREE="$(moved_tree packages/foo.yml)" run_defer_step foo
  [ "$status" -ne 0 ]
}

# accept_moved is the consent of the maintainer to the sources of a rebuild, and its removal alone takes it back
@test "check-updates: publish defers a rebuild whose accept_moved the branch removed alone during the run" {
  local ws="$BATS_TEST_TMPDIR/ws" prepared="$BATS_TEST_TMPDIR/data/handoff/prepared" old new
  old="current_source:"$'\n'"  commit: $(printf '1%.0s' {1..40})"
  new="current_source:"$'\n'"  commit: $(printf '2%.0s' {1..40})"
  make_commit_repo
  printf 'current: 1.0\n%s\naccept_moved:\n  commit: %s\n' "$old" "$(printf '2%.0s' {1..40})" >"$ws/packages/foo.yml"
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -am accept
  GH_HEAD=$MOVED GH_TREE="$(branch_tree packages/foo.yml "current: 1.0"$'\n'"$old")" run_defer_step foo
  [ "$status" -eq 0 ]
  [ ! -e "$prepared/foo" ]
  [ "$(deferred)" = foo ]
  # The YAML commit of an earlier attempt writes the sources of its rebuild with the removal
  GH_HEAD=$MOVED GH_TREE="$(branch_tree packages/foo.yml "current: 1.0"$'\n'"$new")" run_defer_step foo
  [ "$status" -eq 0 ]
  [ -f "$prepared/foo/PKGBUILD" ]
  [ ! -e "$BATS_TEST_TMPDIR/data/handoff/status/_unverified" ]
}

@test "check-updates: publish reads the head of a branch whose name holds # and %" {
  make_commit_repo
  DEFER_BRANCH='fix/a#b%c' GH_REF='fix/a%23b%25c' run_defer_step foo
  [ "$status" -eq 0 ]
  grep -qxF "api repos/owner/fork/git/ref/heads/fix/a%23b%25c --jq .object.sha" "$GH_LOG"
}

@test "check-updates: publish defers the packages whose YAML the branch removed during the run" {
  local prepared="$BATS_TEST_TMPDIR/data/handoff/prepared"
  make_commit_repo
  GH_HEAD=$MOVED GH_TREE="$(moved_tree packages/bar.yml gone)" run_defer_step foo bar
  [ "$status" -eq 0 ]
  [ -f "$prepared/foo/PKGBUILD" ]
  [ ! -e "$prepared/bar" ]
  [ "$(deferred)" = bar ]
}

@test "check-updates: publish defers every package on a cut listing of the tree of the branch" {
  local prepared="$BATS_TEST_TMPDIR/data/handoff/prepared"
  make_commit_repo
  GH_HEAD=$MOVED GH_TREE="$(moved_tree README.md)" GH_TREE_CUT=1 run_defer_step foo bar
  [ "$status" -eq 0 ]
  [ ! -e "$prepared/foo" ]
  [ ! -e "$prepared/bar" ]
  [ "$(sort "$BATS_TEST_TMPDIR/data/handoff/status/_unverified")" = $'bar\nfoo' ]
}

@test "check-updates: publish defers nothing when the branch kept the YAMLs of the run" {
  local prepared="$BATS_TEST_TMPDIR/data/handoff/prepared"
  make_commit_repo
  run_defer_step foo bar
  [ "$status" -eq 0 ]
  no_call "tree-of-head?recursive"
  [ -f "$prepared/foo/PKGBUILD" ]
  [ -f "$prepared/bar/PKGBUILD" ]
  [ ! -e "$BATS_TEST_TMPDIR/data/handoff/status/_unverified" ]
  GH_HEAD=$MOVED GH_TREE="$(moved_tree README.md)" run_defer_step foo bar
  [ "$status" -eq 0 ]
  [ -f "$prepared/foo/PKGBUILD" ]
  [ -f "$prepared/bar/PKGBUILD" ]
  [ ! -e "$BATS_TEST_TMPDIR/data/handoff/status/_unverified" ]
  # Directories with no package name stay for the later steps
  GH_HEAD=$MOVED GH_TREE="$(moved_tree README.md)" run_defer_step foo Foo
  [ "$status" -eq 0 ]
  [ -f "$prepared/Foo/PKGBUILD" ]
  [ ! -e "$BATS_TEST_TMPDIR/data/handoff/status/_unverified" ]
}

@test "check-updates: publish compares the keys in maintainers/ alone" {
  local ws="$BATS_TEST_TMPDIR/ws" tree
  make_commit_repo
  mkdir -p "$ws/maintainers/team"
  echo key >"$ws/maintainers/team/0123456789ABCDEF0123456789ABCDEF01234567.asc"
  git -C "$ws" add maintainers
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m keys
  # The recursive tree lists maintainers/team as an entry of type tree, which ls-tree -r leaves out
  GH_HEAD=$MOVED GH_TREE="$(moved_tree README.md)" run_defer_step foo
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/data/handoff/status/_unverified" ]
  tree="$(moved_tree README.md)"$'\n'"docs/maintainers/new.asc 0123456789012345678901234567890123456789"
  GH_HEAD=$MOVED GH_TREE=$tree run_defer_step foo
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/data/handoff/status/_unverified" ]
  # git quotes names with bytes past ASCII, and the API lists them as they are
  mkdir "$ws/maintainers/"$'Zo\xc3\xab'
  echo key >"$ws/maintainers/"$'Zo\xc3\xab'"/0123456789ABCDEF0123456789ABCDEF01234567.asc"
  git -C "$ws" add maintainers
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m team
  tree=$(api_tree)
  [[ "$tree" == *$'maintainers/Zo\xc3\xab/'* ]]
  GH_HEAD=$MOVED GH_TREE=$tree run_defer_step foo
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/data/handoff/status/_unverified" ]
  # Files beside the directory whose names start with "maintainers " are no keys
  echo notes >"$ws/maintainers notes.txt"
  git -C "$ws" add "maintainers notes.txt"
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m notes
  GH_HEAD=$MOVED GH_TREE="$(api_tree)" run_defer_step foo
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/data/handoff/status/_unverified" ]
}

@test "check-updates: publish defers every package when maintainers/ changed on the branch during the run" {
  local ws="$BATS_TEST_TMPDIR/ws" prepared="$BATS_TEST_TMPDIR/data/handoff/prepared" tree
  make_commit_repo
  mkdir "$ws/maintainers"
  echo key >"$ws/maintainers/0123456789ABCDEF0123456789ABCDEF01234567.asc"
  git -C "$ws" add maintainers
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m keys
  GH_HEAD=$MOVED GH_TREE="$(moved_tree maintainers/0123456789ABCDEF0123456789ABCDEF01234567.asc)" run_defer_step foo bar
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::maintainers/ changed on main during the run"* ]]
  [ ! -e "$prepared/foo" ]
  [ ! -e "$prepared/bar" ]
  [ "$(deferred | sort | paste -sd ' ')" = "bar foo" ]
  # Keys the branch added count as a change too
  tree="$(moved_tree README.md)"$'\n'"maintainers/new.asc 0123456789012345678901234567890123456789"
  GH_HEAD=$MOVED GH_TREE=$tree run_defer_step foo
  [ "$status" -eq 0 ]
  [ ! -e "$prepared/foo" ]
  [ "$(deferred)" = foo ]
  # So does a branch without maintainers/
  GH_HEAD=$MOVED GH_TREE="$(moved_tree maintainers/0123456789ABCDEF0123456789ABCDEF01234567.asc gone)" run_defer_step foo
  [ "$status" -eq 0 ]
  [ ! -e "$prepared/foo" ]
  [ "$(deferred)" = foo ]
}

@test "check-updates: publish fails before the push when it cannot read the branch" {
  make_commit_repo
  GH_REF=other run_defer_step foo
  [ "$status" -ne 0 ]
  GH_HEAD=$MOVED GH_TREE_FAIL=1 run_defer_step foo
  [ "$status" -ne 0 ]
}

# Writes to bin $1 a timeout that logs its arguments to $GH_LOG.timeout and runs the command after its limit
write_logging_timeout() {
  # shellcheck disable=SC2016
  printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "$*" >>"$GH_LOG.timeout"' 'shift' 'exec "$@"' >"$1/timeout"
  chmod +x "$1/timeout"
}

# Succeeds when $GH_LOG lists calls of gh and $GH_LOG.timeout lists each of them after a limit of 60
gh_bounded() {
  local calls
  calls=$(grep -v '^inputs: ' "$GH_LOG")
  [ -n "$calls" ]
  [ "$(sed 's/^60 gh //' "$GH_LOG.timeout")" = "$calls" ]
}

# gh sets no HTTP timeout
@test "check-updates: the commit step and Defer bound each call of gh by 60 s" {
  make_commit_repo README.md="new table" packages/foo.yml="current: 2.0"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  write_logging_timeout "$BATS_TEST_TMPDIR/bin"
  run_commit_step
  [ "$status" -eq 0 ]
  gh_bounded
  rm "$GH_LOG.timeout"
  GH_HEAD=$MOVED GH_TREE="$(branch_tree packages/foo.yml $'current: 2.0\nlast_updated: \'2026-12-17\'')" run_defer_step foo
  [ "$status" -eq 0 ]
  grep -q 'git/blobs/' "$GH_LOG"
  gh_bounded
}

@test "check-updates: the commit step commits on the head it checked out" {
  make_commit_repo README.md="new table" packages/foo.yml="current: 2.0"
  run_commit_step
  [ "$status" -eq 0 ]
  # The commit holds the new tree, with the checked out head as its parent
  grep -qxF "api repos/owner/fork/git/commits -f message=chore: update package versions [skip ci] -f tree=tree -f parents[]=$(git -C "$BATS_TEST_TMPDIR/ws" rev-parse HEAD) --jq .sha" "$GH_LOG"
  # Without force=false a push during the run would be overwritten
  grep -qx "api repos/owner/fork/git/refs/heads/main -f sha=commit -F force=false --method PATCH" "$GH_LOG"
  no_call "tree-of-head?recursive"
}

# gh sends the body of the last --input and puts a -f field in the query
@test "check-updates: the commit step sends one body for the new tree" {
  make_commit_repo README.md="new table"
  run_commit_step
  [ "$status" -eq 0 ]
  grep -qx "inputs: 1" "$GH_LOG"
  no_call "base_tree="
  jq -e '.base_tree == "tree-of-head" and .tree == [{"path": "README.md", "mode": "100644", "type": "blob", "content": "new table\n"}]' "$GH_LOG.tree"
  no_call "git/blobs"
}

@test "check-updates: the commit step commits on a moved head that left its files alone" {
  make_commit_repo README.md="new table" packages/foo.yml="current: 2.0"
  GH_HEAD=$MOVED GH_TREE="$(moved_tree packages/bar.yml)" run_commit_step
  [ "$status" -eq 0 ]
  grep -q "^api repos/owner/fork/git/refs/heads/main " "$GH_LOG"
}

@test "check-updates: the commit step stops with a notice when the moved head changed README.md" {
  make_commit_repo README.md="new table"
  GH_HEAD=$MOVED GH_TREE="$(moved_tree README.md)" run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::"*"README.md"* ]]
  no_commit
}

@test "check-updates: the commit step stops with a notice when the moved head changed or removed a YAML" {
  make_commit_repo README.md="new table" packages/foo.yml="current: 2.0"
  GH_HEAD=$MOVED GH_TREE="$(moved_tree packages/foo.yml)" run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::"*"packages/foo.yml"* ]]
  no_commit
  GH_HEAD=$MOVED GH_TREE="$(moved_tree packages/foo.yml gone)" run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::"*"packages/foo.yml"* ]]
  no_commit
}

# The copies of Hand over hold what builder wrote, and the checkout is root's
@test "check-updates: the commit step commits the copies of builder and runs nothing as builder" {
  make_commit_repo README.md="new table" packages/foo.yml="current: 2.0"
  GH_HEAD=$MOVED GH_TREE="$(moved_tree packages/bar.yml)" run_commit_step
  [ "$status" -eq 0 ]
  [ ! -s "$SUDO_LOG" ]
  jq -e '[.tree[] | [.path, .content]] == [["README.md", "new table\n"], ["packages/foo.yml", "current: 2.0\n"]]' "$GH_LOG.tree"
  [ "$(cat "$BATS_TEST_TMPDIR/ws/README.md")" = "readme" ]
}

# The step commits with contents: write, and the job writes only the README
# and the package YAMLs of the checkout
@test "check-updates: the commit step commits only README.md and the package YAMLs of the checkout" {
  local file ws="$BATS_TEST_TMPDIR/ws"
  for file in aurtomator.sh packages/new.yml packages/sub/x.yml .github/workflows/check-updates.yml; do
    echo "$file"
    rm -rf "$ws" "$BATS_TEST_TMPDIR/results"
    make_commit_repo README.md="new table" "$file=new"
    run_commit_step
    [ "$status" -eq 0 ]
    jq -e '[.tree[] | [.path, .content]] == [["README.md", "new table\n"]]' "$GH_LOG.tree"
  done
}

# Linux refuses one argument over 128 KiB, so the body of a tree and of a blob goes on stdin
@test "check-updates: the commit step sends a file of 200 KB in the tree and in a blob" {
  local journal="$BATS_TEST_TMPDIR/results/stats/events.csv"
  make_commit_repo stats/events.csv=journal
  head -c 200000 /dev/zero | tr '\0' a >"$journal"
  run_commit_step
  [ "$status" -eq 0 ]
  grep -qx "api repos/owner/fork/git/trees --jq .sha --method POST -H Content-Type: application/json --input -" "$GH_LOG"
  jq -j '.tree[0].content' "$GH_LOG.tree" | cmp - "$journal"
  jq -e '[.tree[].path] == ["stats/events.csv"]' "$GH_LOG.tree"
  GH_CONTENT_FAIL=1 run_commit_step
  [ "$status" -eq 0 ]
  grep -qx "api repos/owner/fork/git/blobs --jq .sha --method POST -H Content-Type: application/json --input -" "$GH_LOG"
  jq -r 'select(.encoding == "base64") | .content' "$GH_LOG.blobs" | base64 -d | cmp - "$journal"
}

@test "check-updates: the commit step sends each file in a blob request when GitHub refuses the tree with their text" {
  make_commit_repo README.md="new table" packages/foo.yml="current: 2.0"
  GH_CONTENT_FAIL=1 run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::"* ]]
  grep -qxF "{\"content\":\"$(printf 'new table\n' | base64 -w0)\",\"encoding\":\"base64\"}" "$GH_LOG.blobs"
  grep -qxF "{\"content\":\"$(printf 'current: 2.0\n' | base64 -w0)\",\"encoding\":\"base64\"}" "$GH_LOG.blobs"
  jq -e --arg readme "$(git hash-object --stdin <<<"new table")" --arg foo "$(git hash-object --stdin <<<"current: 2.0")" \
    '[.tree[] | [.path, .sha]] == [["README.md", $readme], ["packages/foo.yml", $foo]]' "$GH_LOG.tree"
  grep -q "^api repos/owner/fork/git/refs/heads/main " "$GH_LOG"
}

# Without pipefail a failed base64 hands jq no input, and gh writes an empty blob
@test "check-updates: the commit step stops on a tree whose blobs differ from the files" {
  make_commit_repo README.md="new table"
  GH_TREE_DIFFERS=1 run_commit_step
  [ "$status" -ne 0 ]
  grep -q "git/blobs" "$GH_LOG"
  no_call "git/commits "
  no_call "git/refs/heads/main "
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/bin/base64"
  chmod +x "$BATS_TEST_TMPDIR/bin/base64"
  GH_CONTENT_FAIL=1 run_commit_step
  [ "$status" -ne 0 ]
  no_call "git/commits "
  no_call "git/refs/heads/main "
}

@test "check-updates: the commit step stops on a tree that keeps a page it removes" {
  local ws="$BATS_TEST_TMPDIR/ws"
  make_commit_repo README.md="short table"
  mkdir "$ws/table"
  echo "old page c" >"$ws/table/c.md"
  git -C "$ws" add table
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m pages
  GH_TREE_KEEPS=table/c.md run_commit_step
  [ "$status" -ne 0 ]
  [[ "$output" == *"::notice::"* ]]
  grep -q "git/blobs" "$GH_LOG"
  no_call "git/commits "
  no_call "git/refs/heads/main "
}

# Blobs would turn a tracked link into a file
@test "check-updates: the commit step leaves a tracked link alone" {
  local ws="$BATS_TEST_TMPDIR/ws"
  make_commit_repo
  ln -sf foo.yml "$ws/packages/bar.yml"
  git -C "$ws" add packages/bar.yml
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m link
  echo "current: 2.0" >"$BATS_TEST_TMPDIR/results/packages/bar.yml"
  run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"No changes to commit"* ]]
}

@test "check-updates: the commit step commits nothing when the copies match the checkout" {
  make_commit_repo
  run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"No changes to commit"* ]]
  [ ! -s "$GH_LOG" ]
  rm -rf "$BATS_TEST_TMPDIR/results"
  run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"No changes to commit"* ]]
}

@test "check-updates: the commit step fails when it cannot list the tree of a moved head" {
  make_commit_repo README.md="new table"
  GH_HEAD=$MOVED GH_TREE_FAIL=1 run_commit_step
  [ "$status" -ne 0 ]
  no_commit
}

# GitHub cuts the recursive listing of a tree past 100,000 entries or 7 MB
@test "check-updates: the commit step fails on a cut listing of the tree of a moved head" {
  make_commit_repo README.md="new table"
  GH_HEAD=$MOVED GH_TREE="$(moved_tree packages/bar.yml)" GH_TREE_CUT=1 run_commit_step
  [ "$status" -ne 0 ]
  no_commit
}

@test "check-updates: the commit step stops on a cut listing of the new tree" {
  local ws="$BATS_TEST_TMPDIR/ws"
  make_commit_repo README.md="new table"
  GH_NEW_TREE_CUT=1 run_commit_step
  [ "$status" -ne 0 ]
  no_call "git/commits "
  no_call "git/refs/heads/main "
  # Trees that only remove pages have no file whose sum a cut listing lacks
  rm -rf "$ws" "$BATS_TEST_TMPDIR/results"
  make_commit_repo
  mkdir "$ws/table"
  echo "old page c" >"$ws/table/c.md"
  git -C "$ws" add table
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m pages
  GH_NEW_TREE_CUT=1 run_commit_step
  [ "$status" -ne 0 ]
  jq -e '[.tree[] | [.path, .sha]] == [["table/c.md", null]]' "$GH_LOG.tree"
  no_call "git/commits "
  no_call "git/refs/heads/main "
}

@test "check-updates: the commit step adds the files of stats/ the checkout does not have yet" {
  make_commit_repo README.md="new table" stats/events.csv=journal stats/card.svg=card stats/card-dark.svg=dark \
    stats/other.svg=other
  run_commit_step
  [ "$status" -eq 0 ]
  jq -e '[.tree[].path] == ["README.md", "stats/events.csv", "stats/card.svg", "stats/card-dark.svg"]' "$GH_LOG.tree"
  grep -qF -- "-f message=chore: update package statuses [skip ci] " "$GH_LOG"
}

# update-readme.sh writes table/<letter>.md past the limit of the README, and none under it
@test "check-updates: the commit step adds, changes and removes the pages of the package table" {
  local ws="$BATS_TEST_TMPDIR/ws"
  make_commit_repo README.md="short table" table/a.md="page a" table/a-2.md="page a, part 2" table/b.md="new page b"
  mkdir "$ws/table"
  echo "old page b" >"$ws/table/b.md"
  echo "old page c" >"$ws/table/c.md"
  echo "old page c, part 2" >"$ws/table/c-2.md"
  echo "notes" >"$ws/table/notes.txt"
  git -C "$ws" add table
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m pages
  echo other >"$BATS_TEST_TMPDIR/results/table/notes.txt"
  run_commit_step
  [ "$status" -eq 0 ]
  jq -e '[.tree[] | [.path, .sha == null and .content == null]] == [["README.md", false], ["table/a-2.md", false], ["table/a.md", false],
    ["table/b.md", false], ["table/c-2.md", true], ["table/c.md", true]]' "$GH_LOG.tree"
  # Runs without the copy of README.md wrote no pages, so they remove none
  rm -rf "$ws" "$BATS_TEST_TMPDIR/results"
  make_commit_repo packages/foo.yml="current: 2.0"
  rm "$BATS_TEST_TMPDIR/results/README.md"
  mkdir "$ws/table"
  echo "old page c" >"$ws/table/c.md"
  git -C "$ws" add table
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m pages
  run_commit_step
  [ "$status" -eq 0 ]
  jq -e '[.tree[].path] == ["packages/foo.yml"]' "$GH_LOG.tree"
}

@test "check-updates: a commit of stats/ alone is a commit of the statistics" {
  local ws="$BATS_TEST_TMPDIR/ws"
  make_commit_repo stats/card.svg="new card"
  mkdir "$ws/stats"
  echo card >"$ws/stats/card.svg"
  echo journal >"$ws/stats/events.csv"
  git -C "$ws" add stats
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m stats
  cp "$ws/stats/events.csv" "$BATS_TEST_TMPDIR/results/stats/events.csv"
  run_commit_step
  [ "$status" -eq 0 ]
  jq -e '[.tree[].path] == ["stats/card.svg"]' "$GH_LOG.tree"
  grep -qF -- "-f message=chore: update package statistics [skip ci] " "$GH_LOG"
}

# make_commit_repo with the pairs from $3 on, and aurtomator.sh committed as
# $1 beside $2 in aurtomator/aurtomator.sh, the runner of the release
make_runner_repo() {
  local ws="$BATS_TEST_TMPDIR/ws"
  make_commit_repo "${@:3}"
  printf '%s\n' "$1" >"$ws/aurtomator.sh"
  git -C "$ws" add aurtomator.sh
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m runner
  mkdir -p "$ws/aurtomator"
  printf '%s\n' "$2" >"$ws/aurtomator/aurtomator.sh"
}

@test "check-updates: the commit step writes the runner of the release over a runner that differs" {
  make_runner_repo "old runner" "new runner"
  run_commit_step
  [ "$status" -eq 0 ]
  jq -e '.tree == [{"path": "aurtomator.sh", "mode": "100755", "type": "blob", "content": "new runner\n"}]' "$GH_LOG.tree"
  grep -qF -- "-f message=chore: update aurtomator.sh [skip ci] " "$GH_LOG"
}

@test "check-updates: the commit step leaves a runner equal to the runner of the release" {
  make_runner_repo "same runner" "same runner"
  run_commit_step
  [ "$status" -eq 0 ]
  [ "$output" = "No changes to commit" ]
  no_commit
}

@test "check-updates: the commit step adds no runner to a repository without one" {
  make_commit_repo
  mkdir -p "$BATS_TEST_TMPDIR/ws/aurtomator"
  echo "new runner" >"$BATS_TEST_TMPDIR/ws/aurtomator/aurtomator.sh"
  run_commit_step
  [ "$status" -eq 0 ]
  [ "$output" = "No changes to commit" ]
  no_commit
}

@test "check-updates: the commit step leaves the runner when the checkout of aurtomator holds none" {
  make_runner_repo "old runner" "new runner"
  mv "$BATS_TEST_TMPDIR/ws/aurtomator/aurtomator.sh" "$BATS_TEST_TMPDIR/ws/aurtomator/gone"
  run_commit_step
  [ "$status" -eq 0 ]
  [ "$output" = "No changes to commit" ]
  no_commit
}

@test "check-updates: the commit step leaves a runner that is a link" {
  local ws="$BATS_TEST_TMPDIR/ws"
  make_commit_repo
  echo "old runner" >"$ws/runner.txt"
  ln -s runner.txt "$ws/aurtomator.sh"
  git -C "$ws" add runner.txt aurtomator.sh
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m runner
  mkdir -p "$ws/aurtomator"
  echo "new runner" >"$ws/aurtomator/aurtomator.sh"
  run_commit_step
  [ "$status" -eq 0 ]
  [ "$output" = "No changes to commit" ]
  no_commit
}

@test "check-updates: the commit step names the runner beside the package statuses" {
  make_runner_repo "old runner" "new runner" README.md="new table"
  run_commit_step
  [ "$status" -eq 0 ]
  jq -e '[.tree[] | [.path, .mode]] == [["README.md", "100644"], ["aurtomator.sh", "100755"]]' "$GH_LOG.tree"
  grep -qF -- "-f message=chore: update package statuses and aurtomator.sh [skip ci] " "$GH_LOG"
}

@test "check-updates: a commit of README.md alone is a commit of the statuses" {
  make_commit_repo README.md="new table"
  run_commit_step
  [ "$status" -eq 0 ]
  jq -e '[.tree[].path] == ["README.md"]' "$GH_LOG.tree"
  grep -qF -- "-f message=chore: update package statuses [skip ci] " "$GH_LOG"
}

@test "check-updates: a commit with a package YAML is a commit of the versions" {
  make_commit_repo README.md="new table" packages/foo.yml="current: 2.0" stats/events.csv=journal
  run_commit_step
  [ "$status" -eq 0 ]
  grep -qF -- "-f message=chore: update package versions [skip ci] " "$GH_LOG"
}

@test "check-updates: a commit of stats/ and the runner names both" {
  local ws="$BATS_TEST_TMPDIR/ws"
  make_runner_repo "old runner" "new runner" stats/card.svg="new card"
  mkdir "$ws/stats"
  echo card >"$ws/stats/card.svg"
  echo journal >"$ws/stats/events.csv"
  git -C "$ws" add stats
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m stats
  cp "$ws/stats/events.csv" "$BATS_TEST_TMPDIR/results/stats/events.csv"
  run_commit_step
  [ "$status" -eq 0 ]
  jq -e '[.tree[].path] == ["stats/card.svg", "aurtomator.sh"]' "$GH_LOG.tree"
  grep -qF -- "-f message=chore: update package statistics and aurtomator.sh [skip ci] " "$GH_LOG"
}

@test "check-updates: the commit step stops with a notice when the moved head changed aurtomator.sh" {
  make_runner_repo "old runner" "new runner"
  GH_HEAD=$MOVED GH_TREE="$(moved_tree aurtomator.sh)" run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::aurtomator.sh changed on main during the run, so the statuses of this run are not committed"* ]]
  no_commit
}

@test "check-updates: the commit step stops when a new file of stats/ appeared on the moved head" {
  make_commit_repo README.md="new table" stats/card.svg=card
  GH_HEAD=$MOVED GH_TREE="$(moved_tree packages/bar.yml)" run_commit_step
  [ "$status" -eq 0 ]
  jq -e '[.tree[].path] == ["README.md", "stats/card.svg"]' "$GH_LOG.tree"
  GH_HEAD=$MOVED GH_TREE="$(moved_tree packages/bar.yml && echo "stats/card.svg 0123456789012345678901234567890123456789")" \
    run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::stats/card.svg changed on main during the run"* ]]
  no_commit
}

@test "check-updates: the commit step leaves stats/ alone when it is a tracked link" {
  local ws="$BATS_TEST_TMPDIR/ws"
  make_commit_repo stats/card.svg=card
  ln -s packages "$ws/stats"
  git -C "$ws" add stats
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m link
  run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"No changes to commit"* ]]
}

# Paths under a file would replace that file in the tree, and those under a
# link would write through the link
@test "check-updates: the commit step leaves out stats/ when stats is a file or a link to a directory" {
  local ws="$BATS_TEST_TMPDIR/ws"
  make_commit_repo README.md="new table" stats/events.csv=journal
  echo x >"$ws/stats"
  git -C "$ws" add stats
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m file
  run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::stats/events.csv is left out of the commit, stats is a link or no directory"* ]]
  jq -e '[.tree[].path] == ["README.md"]' "$GH_LOG.tree"
  rm -rf "$ws" "$BATS_TEST_TMPDIR/results"
  make_commit_repo stats/card.svg="new card"
  mkdir "$ws/other"
  echo card >"$ws/other/card.svg"
  ln -s other "$ws/stats"
  git -C "$ws" add other stats
  git -C "$ws" -c user.name=t -c user.email=t@example.invalid commit -q -m link
  run_commit_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"No changes to commit"* ]]
}

# Runs the step Find newer runs as attempt $1 of run 40, whose workflow lists the newest completed
# run number GH_NEWEST, with a gh that logs its calls to gh.log
run_newer_step() {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin"
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
filter="" prev=""
for arg; do
  [[ "$prev" != --jq ]] || filter=$arg
  prev=$arg
done
# GH_NEWEST is the number of the newest completed run, of id 5000 more, and $GH_JOBS/<id> holds the jobs of a run
# when its jobs are not a status job that succeeded
case "$*" in
  "api repos/owner/fork/actions/runs/9001 --jq "*) echo "${GH_RUN:-77 2026-12-10T08:00:00Z}" ;;
  "api -X GET repos/owner/fork/actions/workflows/77/runs -f status=completed -f created=>=2026-12-10T08:00:00Z -f per_page=100 -f page="*)
    page="$*"
    page=${page#* -f page=}
    page=${page%% *}
    printf '%s\n' "${GH_RUNS:-$GH_NEWEST 5$GH_NEWEST}" | sed -n "$((page * 100 - 99)),$((page * 100))p" ;;
  "api repos/owner/fork/actions/runs/"*"/jobs?filter=all&per_page=100&page="*" --jq "*)
    id=${2#repos/owner/fork/actions/runs/}
    id=${id%%/*}
    page=${2##*&page=}
    jobs='{"jobs": [{"name": "check-updates / status", "conclusion": "success"}]}'
    # $GH_JOBS/<id>.empty makes the read end with status 0 and no output
    [[ ! -f "$GH_JOBS/$id.empty" ]] || exit 0
    # $GH_JOBS/<id>.<code> makes the read fail with that HTTP code
    for code in 404 502; do
      [[ ! -f "$GH_JOBS/$id.$code" ]] || { echo "gh: answer (HTTP $code)" >&2; exit 1; }
    done
    # $GH_JOBS/<id>.page<n> holds page n past the first
    if ((page > 1)); then
      jobs='{"jobs": []}'
      [[ ! -f "$GH_JOBS/$id.page$page" ]] || jobs=$(cat "$GH_JOBS/$id.page$page")
    elif [[ -f "$GH_JOBS/$id" ]]; then
      jobs=$(cat "$GH_JOBS/$id")
    fi
    jq -r "$filter" <<<"$jobs" ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$bin/gh"
  step_run issues "Find newer runs" >"$BATS_TEST_TMPDIR/step.sh"
  : >"$BATS_TEST_TMPDIR/gh.log"
  : >"$BATS_TEST_TMPDIR/output"
  run env -C "$BATS_TEST_TMPDIR" PATH="$bin:$PATH" GH_LOG="$BATS_TEST_TMPDIR/gh.log" GITHUB_REPOSITORY=owner/fork GITHUB_RUN_ID=9001 \
    GITHUB_RUN_NUMBER=40 GITHUB_RUN_ATTEMPT="$1" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" GH_RUNS="${GH_RUNS:-}" \
    GH_JOBS="$BATS_TEST_TMPDIR/jobs" RUNNER_TEMP="$BATS_TEST_TMPDIR" sh -e "$BATS_TEST_TMPDIR/step.sh"
}

# Runs deleted between the list and the read of their jobs hold back nothing, as notices of such runs do
@test "check-updates: Find newer runs leaves out a run that GitHub answers 404 for and fails on other answers" {
  local jobs="$BATS_TEST_TMPDIR/jobs"
  mkdir -p "$jobs"
  : >"$jobs/5043.404"
  GH_RUNS=$'41 5041\n43 5043' run_newer_step 2
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = $'created=2026-12-10T08:00:00Z\nolder=true\nnewer=true' ]
  GH_RUNS='43 5043' run_newer_step 2
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = "created=2026-12-10T08:00:00Z" ]
  mv "$jobs/5043.404" "$jobs/5043.502"
  GH_RUNS=$'41 5041\n43 5043' run_newer_step 2
  [ "$status" -ne 0 ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
}

# Runs canceled or failed before publish and status pushed nothing and wrote no notice, and every newer run holds back the closes
@test "check-updates: Find newer runs counts the newer runs that ran publish or status alone" {
  local jobs="$BATS_TEST_TMPDIR/jobs"
  mkdir -p "$jobs"
  echo '{"jobs": [{"name": "check-updates / check", "conclusion": "cancelled"},
    {"name": "check-updates / status", "conclusion": "skipped"}]}' >"$jobs/5042"
  echo '{"jobs": [{"name": "check-updates / check", "conclusion": "failure"},
    {"name": "check-updates / publish", "conclusion": "cancelled"}]}' >"$jobs/5043"
  GH_RUNS=$'42 5042\n43 5043' run_newer_step 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::Run 43 of this workflow"* && "$output" != *"::warning::"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = $'created=2026-12-10T08:00:00Z\nnewer=true' ]
  # Any attempt of a newer run counts, and the newest such run names itself in the warning
  echo '{"jobs": [{"name": "check-updates / publish", "conclusion": "failure"}]}' >"$jobs/5041"
  GH_RUNS=$'41 5041\n42 5042\n43 5043' run_newer_step 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::Run 41 of this workflow"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = $'created=2026-12-10T08:00:00Z\nolder=true\nnewer=true' ]
  # Jobs canceled on a runner after their start count, as job publish canceled by hand after some pushes
  echo '{"jobs": [{"name": "check-updates / check", "conclusion": "success"}, {"name": "check-updates / publish",
    "conclusion": "cancelled", "runner_name": "GitHub Actions 7", "started_at": "2026-12-10T09:00:00Z",
    "completed_at": "2026-12-10T09:05:00Z"}]}' >"$jobs/5043"
  GH_RUNS=$'42 5042\n43 5043' run_newer_step 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::Run 43 of this workflow"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = $'created=2026-12-10T08:00:00Z\nolder=true\nnewer=true' ]
  # GitHub gives a job canceled in the queue the time it was created as its start, and no runner
  echo '{"jobs": [{"name": "check-updates / publish", "conclusion": "cancelled", "runner_name": null,
    "started_at": "2026-12-10T09:00:00Z", "completed_at": "2026-12-10T09:05:00Z"}]}' >"$jobs/5043"
  GH_RUNS=$'42 5042\n43 5043' run_newer_step 2
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = $'created=2026-12-10T08:00:00Z\nnewer=true' ]
}

# Newer runs count from the highest number down, and the first counted run ends the reads of jobs
@test "check-updates: Find newer runs reads the jobs of the newest counted run alone" {
  GH_RUNS=$'41 5041\n43 5043\n42 5042' run_newer_step 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::Run 43 of this workflow"* ]]
  [ "$(grep -c '/jobs?' "$BATS_TEST_TMPDIR/gh.log")" -eq 1 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = $'created=2026-12-10T08:00:00Z\nolder=true\nnewer=true' ]
}

# GitHub lists the newest runs first, so runs that failed before publish can fill the first page
@test "check-updates: Find newer runs bounds each call of gh by 60 s" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  write_logging_timeout "$BATS_TEST_TMPDIR/bin"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  GH_RUNS=$'43 5043' run_newer_step 2
  [ "$status" -eq 0 ]
  grep -q '/jobs?' "$GH_LOG"
  gh_bounded
}

# Each page is a call of gh of its own, so the 60 s of timeout bound each page
@test "check-updates: Find newer runs reads every page of the newer runs" {
  local jobs="$BATS_TEST_TMPDIR/jobs" number runs=""
  mkdir -p "$jobs" "$BATS_TEST_TMPDIR/bin"
  write_logging_timeout "$BATS_TEST_TMPDIR/bin"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  for number in {141..41}; do
    runs+="$number 5$number"$'\n'
    ((number == 41)) || echo '{"jobs": [{"name": "check-updates / check", "conclusion": "failure"}]}' >"$jobs/5$number"
  done
  GH_RUNS=$runs run_newer_step 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::Run 41 of this workflow"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = $'created=2026-12-10T08:00:00Z\nolder=true\nnewer=true' ]
  [ "$(grep -c '/workflows/77/runs ' "$GH_LOG")" -eq 2 ]
  gh_bounded
}

@test "check-updates: Find newer runs reads every page of the jobs of a run" {
  local dir="$BATS_TEST_TMPDIR/jobs" i list=""
  mkdir -p "$dir"
  for ((i = 0; i < 100; i++)); do
    list+='{"name": "check-updates / prepare ('"$i"')", "conclusion": "failure"},'
  done
  echo "{\"jobs\": [${list%,}]}" >"$dir/5043"
  echo '{"jobs": [{"name": "check-updates / publish", "conclusion": "success"}]}' >"$dir/5043.page2"
  GH_RUNS='43 5043' run_newer_step 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::Run 43 of this workflow"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = $'created=2026-12-10T08:00:00Z\nolder=true\nnewer=true' ]
}

# A page without the number of its jobs leaves unknown whether the run ran publish or status
@test "check-updates: Find newer runs fails on a page of jobs without their number" {
  mkdir -p "$BATS_TEST_TMPDIR/jobs"
  : >"$BATS_TEST_TMPDIR/jobs/5043.empty"
  GH_RUNS='43 5043' run_newer_step 2
  [ "$status" -ne 0 ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
}

@test "check-updates: Find newer runs marks a re-run after a newer completed run" {
  GH_NEWEST=41 run_newer_step 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = $'created=2026-12-10T08:00:00Z\nolder=true\nnewer=true' ]
  GH_NEWEST=40 run_newer_step 2
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = "created=2026-12-10T08:00:00Z" ]
  # The first attempt runs before any newer run of the concurrency group
  GH_NEWEST=41 run_newer_step 1
  [ "$status" -eq 0 ]
  [ ! -s "$BATS_TEST_TMPDIR/gh.log" ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
  # Bash arithmetic would run a command in an index of an answer
  local newest
  for newest in 'a[$(touch pwned)]' 'a[$(touch pwned)]+41' '41+a[$(touch pwned)]'; do
    GH_NEWEST=$newest run_newer_step 2
    [ "$status" -ne 0 ] && [ ! -e "$BATS_TEST_TMPDIR/pwned" ] && [ ! -s "$BATS_TEST_TMPDIR/output" ] || {
      echo "$newest: $output"
      return 1
    }
  done
}

# The workflow and the start of the run go into the next request
@test "check-updates: Find newer runs asks for no runs without the workflow and start of the run" {
  local answer
  for answer in "null 2026-12-10T08:00:00Z" "77 null" "77/../../../user 2026-12-10T08:00:00Z" "x77 2026-12-10T08:00:00Z" \
    "77 x2026-12-10T08:00:00Z" "77 2026-12-10T08:00:00Z x"; do
    GH_RUN=$answer GH_NEWEST=41 run_newer_step 2
    [ "$status" -ne 0 ] && [ "$(wc -l <"$BATS_TEST_TMPDIR/gh.log")" -eq 1 ] && [ ! -s "$BATS_TEST_TMPDIR/output" ] || {
      echo "$answer: $output"
      return 1
    }
  done
}

# No later run writes the notices of a push, and the newer run wrote the rest
@test "check-updates: the issue step of an older re-run writes the notices of its own pushes alone" {
  local pairs
  run yq -o=json -I=0 '.jobs.issues.steps[] | select(.name == "Create issues") | [.if, .env.NOTICES_ONLY]' "$CHECK_UPDATES"
  [ "$output" = "[\"always() && steps.clean.outcome == 'success' && steps.newer.outcome == 'success'\",\"\${{ steps.newer.outputs.older == 'true' }}\"]" ]
  mapfile -t pairs < <(host_failures 5 api.github.com a)
  NOTICES_ONLY=true GH_TITLES=$'🔔 foo: 29 notice\n❌ bar: update failed' run_issue_step "${pairs[@]}" foo="updated: 29+1" \
    bar="update_failed: broken" baz="update_failed: boom" qux="downgrade: 1.0" quux="rebuilt: 3.0" \
    corge="arch_added: 4.0 aarch64" \
    _alerts=$'foo\tnotice\tCreate the package for the old major\nqux\tnotice\tCheck the old version' \
    _others=$'foo\t29+1-1\tc1\tJane\tFix' \
    _without=$'foo\t29+1\taarch64\nbaz\t2.0\tarmv7h\nquux\t3.0\tarmv7h\nqux\t1.0\taarch64\ncorge\t4.0\triscv64' \
    _requirements=$'bar\tpython' _upstream="newer: v9.9.9"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|edit|comment)' "$GH_LOG")" = "issue create --title 🔔 foo: 29+1 notice --label update-notice --body-file -
issue create --title 🔔 qux: 1.0 notice --label update-notice --body-file -
issue create --title ⚠️ foo: 29+1 without aarch64 --label arch-missing --body-file -
issue create --title ⚠️ quux: 3.0 without armv7h --label arch-missing --body-file -
issue create --title ⚠️ qux: 1.0 without aarch64 --label arch-missing --body-file -
issue create --title ⚠️ corge: 4.0 without riscv64 --label arch-missing --body-file -
issue create --title 🔔 foo: commits by others in the AUR --label update-notice --body-file -" ]
  no_call '^issue close'
  ! grep -q -e '^issue_body' -e '^failure_issue_body' -e '^host_issue_body' -e '^upstream_issue_body' "$BODY_LOG"
}

# Newer runs whose publish and status never started write no notice, so the re-run writes its own and changes no other issue
@test "check-updates: the issue step of a re-run after a newer run closes and edits no issue" {
  local title="⚠️ Packages need a python or ruby key"
  run yq '.jobs.issues.steps[] | select(.name == "Create issues") | .env.NEWER' "$CHECK_UPDATES"
  [ "$output" = "\${{ steps.newer.outputs.newer == 'true' }}" ]
  NEWER=true GITHUB_RUN_ATTEMPT=2 GH_TITLES=$'🔔 foo: 29 notice\n'"$title" GH_BODY=other run_issue_step foo="updated: 29+1" \
    _alerts=$'foo\tnotice\tCreate the package for the old major' _requirements=$'bar\tpython'
  [ "$status" -eq 0 ]
  grep -qxF "issue create --title 🔔 foo: 29+1 notice --label update-notice --body-file -" "$GH_LOG"
  no_call '^issue close'
  no_call '^issue edit'
  # An empty list leaves the issue open
  NEWER=true GITHUB_RUN_ATTEMPT=2 GH_TITLES="$title" run_issue_step foo=up_to_date _requirements=
  [ "$status" -eq 0 ]
  no_call '^issue close'
  # The bodies of held and moved issues come from the commit of the run, and the next run writes them
  NEWER=true GITHUB_RUN_ATTEMPT=2 GH_TITLES=$'✋ foo: update held\n✋ pkg: source moved' GH_BODY=other \
    run_issue_step foo="held: 29+2" pkg="moved: 1.0.0" _alerts=$'foo\thold\tRaise makedepends' _moved="$MOVED_LINE"
  [ "$status" -eq 0 ]
  no_call '^issue edit'
}

# Run lines name the run that wrote a notice, and only notices of later runs of the same workflow hold back the notice
@test "check-updates: older re-runs write the notice of their push next to notices of other runs" {
  local runs=https://github.com/owner/fork/actions/runs body
  # The first Run line counts, and a later one can come from the notes of the notice
  for body in "\"Run: $runs/6000\"" "\"Run: $runs/4007\"" "\"Package: x Run: $runs/5041\\nRun: $runs/4000\"" \
    "\"Run: $runs/4000\\nNote\\nRun: $runs/5041\"" null; do
    NOTICES_ONLY=true GITHUB_RUN_ATTEMPT=2 GH_TITLES=$'🔔 foo: 1.9 notice' GH_LATER=$'🔔 foo: 1.9 notice' \
      GH_BODIES="{\"🔔 foo: 1.9 notice\": $body}" run_issue_step foo="updated: 2.0" _alerts=$'foo\tnotice\tCheck it'
    [ "$status" -eq 0 ] && [ "$(grep -E '^issue (create|close)' "$GH_LOG")" = "issue create --title 🔔 foo: 2.0 notice --label update-notice --body-file -" ] || {
      echo "$body: $output"
      return 1
    }
  done
}

# Notices can name runs that GitHub does not hold, and a read of a run can fail or give no workflow and number
@test "check-updates: older re-runs write their notices past runs that GitHub does not hold and fail on other answers" {
  local runs=https://github.com/owner/fork/actions/runs run
  local both=$'issue create --title 🔔 bar: 3.0 notice --label update-notice --body-file -\nissue create --title 🔔 foo: 2.0 notice --label update-notice --body-file -'
  for run in 9999 8000 7000 7001; do
    NOTICES_ONLY=true GITHUB_RUN_ATTEMPT=2 GH_TITLES=$'🔔 foo: 1.9 notice' GH_LATER=$'🔔 foo: 1.9 notice' \
      GH_BODIES="{\"🔔 foo: 1.9 notice\": \"Run: $runs/$run\"}" run_issue_step foo="updated: 2.0" bar="updated: 3.0" \
      _alerts=$'foo\tnotice\tCheck it\nbar\tnotice\tCheck it'
    if [[ "$run" == 9999 ]]; then
      [ "$status" -eq 0 ] && [[ "$output" == *"::warning::"*" $run"* ]] && [ "$(grep -E '^issue (create|close)' "$GH_LOG")" = "$both" ]
    else
      [ "$status" -ne 0 ] && ! grep -q '^issue create' "$GH_LOG" && [ "$(grep -c 'Check it' <<<"$output")" -eq 2 ]
    fi || {
      echo "$run: $output"
      return 1
    }
  done
  # The run reads its own workflow too
  GH_RUN_FAIL=4007 NOTICES_ONLY=true GITHUB_RUN_ATTEMPT=2 GH_TITLES=$'🔔 foo: 1.9 notice' GH_LATER=$'🔔 foo: 1.9 notice' \
    run_issue_step foo="updated: 2.0" _alerts=$'foo\tnotice\tCheck it'
  [ "$status" -eq 1 ]
  no_call '^issue create'
  [[ "$output" == *"Check it"* ]]
}

# The start of the run goes into the program of jq that lists the issues
@test "check-updates: re-runs list no issues with a start of the run that is no time" {
  local start
  for start in '2026-12-10T08:00:00Z" or true or "' '2026-12-10 08:00:00Z' '2026-12-10T08:00:00Z x'; do
    GITHUB_RUN_ATTEMPT=2 RUN_CREATED=$start run_issue_step foo="updated: 2.0" _alerts=$'foo\tnotice\tCheck it'
    [ "$status" -ne 0 ] && ! grep -q 'state=closed' "$GH_LOG" && ! grep -q '^issue create' "$GH_LOG" || {
      echo "$start: $output"
      return 1
    }
  done
}

# Notices that newer runs wrote belong to newer pushes
@test "check-updates: older re-runs write no notice of a package with a notice of a newer push" {
  local newer=$'🔔 foo: 2.0 notice' state
  for state in open closed; do
    GH_TITLES=$'🔔 bar: 2.0 notice' GH_CLOSED_TITLES=""
    [[ "$state" == closed ]] && GH_CLOSED_TITLES=$newer || GH_TITLES+=$'\n'$newer
    NOTICES_ONLY=true GITHUB_RUN_ATTEMPT=2 GH_LATER=$newer GH_NEWER=$newer run_issue_step foo="updated: 1.0" bar="updated: 3.0" \
      _alerts=$'foo\tnotice\tCheck it\nbar\tnotice\tCheck it'
    [ "$status" -eq 0 ]
    [ "$(grep -E '^issue (create|close)' "$GH_LOG")" = "issue create --title 🔔 bar: 3.0 notice --label update-notice --body-file -" ] || {
      echo "$state: $(cat "$GH_LOG")"
      return 1
    }
  done
  # Runs wait for the run before them in the concurrency group, whose notices are created after their start
  NOTICES_ONLY=true GITHUB_RUN_ATTEMPT=2 GH_TITLES=$'🔔 foo: 1.9 notice' GH_LATER=$'🔔 foo: 1.9 notice' run_issue_step foo="updated: 2.0" \
    _alerts=$'foo\tnotice\tCheck it'
  [ "$status" -eq 0 ]
  [ "$(grep -E '^issue (create|close)' "$GH_LOG")" = "issue create --title 🔔 foo: 2.0 notice --label update-notice --body-file -" ]
}

# Issues of the run can be created in the second it starts, and GitHub reads only the issues updated since then
@test "check-updates: re-runs write no notice of a push that a closed issue created at the run start holds" {
  local closed='🔔 foo: 2.0 notice'
  GITHUB_RUN_ATTEMPT=2 RUN_CREATED=2026-12-10T09:00:00Z GH_CLOSED_TITLES=$closed GH_LATER=$closed run_issue_step foo="updated: 2.0" \
    _alerts=$'foo\tnotice\tCheck it'
  [ "$status" -eq 0 ]
  no_call '^issue create'
  grep -q '^api repos/owner/fork/issues?labels=update-notice&state=closed&since=2026-12-10T09:00:00Z&' "$GH_LOG"
}

# Publish of a re-run reports the pushes of the earlier attempts, whose notices a newer run or the maintainer can close
@test "check-updates: re-runs write no notice of a push that a closed issue holds" {
  local key closed=$'🔔 foo: 2.0 notice\n⚠️ foo: 2.0 without aarch64\n🔔 bar: commits by others in the AUR' attempt
  local longer='⚠️ foo: 2.0 without aarch64 armv7h'
  key=$(printf '7%.0s' {1..64})
  for attempt in 2 1; do
    GITHUB_RUN_ATTEMPT=$attempt GH_CLOSED_TITLES=$closed GH_LATER=$closed GH_BODY="<!-- others: $key -->" run_issue_step foo="updated: 2.0" \
      bar="updated: 3.0" _alerts=$'foo\tnotice\tCheck it' _others=$'bar\t3.0-1\tc1\tJane\tFix' _without=$'foo\t2.0\taarch64'
    [ "$status" -eq 0 ]
    grep -c '^issue create' "$GH_LOG" >"$BATS_TEST_TMPDIR/created.$attempt" || true
  done
  [ "$(cat "$BATS_TEST_TMPDIR/created.2")" = 0 ]
  # First attempts read no closed issue
  [ "$(cat "$BATS_TEST_TMPDIR/created.1")" = 3 ]
  # Closed issues created before the run belong to earlier pushes, such as the push before a downgrade
  GITHUB_RUN_ATTEMPT=2 GH_CLOSED_TITLES=$closed GH_BODY="<!-- others: $key -->" run_issue_step foo="downgrade: 2.0" \
    bar="updated: 3.0" _alerts=$'foo\tnotice\tCheck it' _others=$'bar\t3.0-1\tc1\tJane\tFix' _without=$'foo\t2.0\taarch64'
  [ "$status" -eq 0 ]
  [ "$(grep -c '^issue create' "$GH_LOG")" = 3 ]
  # Closed issues hold back their whole title alone
  GITHUB_RUN_ATTEMPT=2 GH_CLOSED_TITLES=$longer GH_LATER=$longer run_issue_step foo="updated: 2.0" _without=$'foo\t2.0\taarch64'
  [ "$status" -eq 0 ]
  [ "$(grep '^issue create' "$GH_LOG")" = "issue create --title ⚠️ foo: 2.0 without aarch64 --label arch-missing --body-file -" ]
  # Closed notices of other commits by others hold no notice back
  GITHUB_RUN_ATTEMPT=2 GH_CLOSED_TITLES=$closed GH_LATER=$closed GH_BODY="<!-- others: other -->" run_issue_step bar="updated: 3.0" \
    _others=$'bar\t3.0-1\tc1\tJane\tFix'
  [ "$status" -eq 0 ]
  [ "$(grep '^issue create' "$GH_LOG")" = "issue create --title 🔔 bar: commits by others in the AUR --label update-notice --body-file -" ]
}

@test "check-updates: the steps that write issues wait for Find newer runs" {
  local name names newer at condition
  mapfile -t names < <(yq '.jobs.issues.steps[] | select(.run // "" | test("issue_write")) | .name' "$CHECK_UPDATES")
  [ "${#names[@]}" -eq 5 ]
  newer=$(yq '.jobs.issues.steps | to_entries | .[] | select(.value.id == "newer") | .key' "$CHECK_UPDATES")
  [ "$(yq ".jobs.issues.steps[$newer].name" "$CHECK_UPDATES")" = "Find newer runs" ]
  [ "$(yq ".jobs.issues.steps[$newer].if" "$CHECK_UPDATES")" = "always()" ]
  for name in "${names[@]}"; do
    echo "$name"
    at=$(yq ".jobs.issues.steps | to_entries | .[] | select(.value.name == \"$name\") | .key" "$CHECK_UPDATES")
    ((at > newer))
    condition=$(yq ".jobs.issues.steps[$at].if" "$CHECK_UPDATES")
    # Create issues writes the notices of pushes alone in older re-runs, and the other steps skip re-runs of runs before a newer one
    [[ "$condition" == *"steps.newer.outputs.newer != 'true'"* ||
      "$(yq ".jobs.issues.steps[$at].env.NOTICES_ONLY" "$CHECK_UPDATES")" == "\${{ steps.newer.outputs.older == 'true' }}" ]]
    [[ "$condition" != "always()"* || "$condition" == *"steps.newer.outcome == 'success'"* ]]
  done
}

@test "check-updates: the issues job holds no secret and runs nothing as builder" {
  run yq '.jobs.issues' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [[ "$output" != *"secrets."* && "$output" != *"sudo"* ]]
}

# Runs step $1 of the issues job in a workspace without .status/, as after a
# check that uploaded no status, with a gh that logs its calls
run_bare_issues_step() {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$ws" "$bin"
  ln -sfn "$BATS_TEST_DIRNAME/.." "$ws/aurtomator"
  printf '#!/bin/sh\necho "$*" >>"$GH_LOG"\n' >"$bin/gh"
  chmod +x "$bin/gh"
  step_run issues "$1" >"$BATS_TEST_TMPDIR/step.sh"
  (cd "$ws" && PATH="$bin:$PATH" GH_LOG="$BATS_TEST_TMPDIR/gh.log" GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary" \
    sh -e "$BATS_TEST_TMPDIR/step.sh")
}

@test "check-updates: the issues job runs on without statuses" {
  local step
  for step in "Write the run summary" "Close resolved issues" "Close resolved host issues" "Create issues"; do
    run run_bare_issues_step "$step"
    [ "$status" -eq 0 ]
  done
  [ ! -s "$BATS_TEST_TMPDIR/summary" ]
  [ ! -e "$BATS_TEST_TMPDIR/gh.log" ]
}

@test "check-updates: the issue step writes each body with its function of scripts/lib/issue.sh" {
  run_issue_step foo="update_failed: boom" bar="held: 2.0" _alerts=$'bar\thold\tNote' _upstream="newer: 0.7.0"
  [ "$status" -eq 0 ]
  run cat "$BODY_LOG"
  [ "$output" = $'alert_issue_body .status/bar https://example.invalid/run\nfailure_issue_body .status/foo https://example.invalid/run\nupstream_issue_body .status/_upstream https://example.invalid/run' ]
}

# The line of _moved that verify writes for the moved source of pkg
MOVED_LINE=$'pkg\t1\tsha256sums\thttps://example.com/pkg-1.0.0.tar.gz\t1111\t2222\teeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'

@test "check-updates: the issue step opens the issue of a moved source with the default branch and the compare" {
  run_issue_step pkg="moved: 1.0.0" _moved="$MOVED_LINE"
  [ "$status" -eq 0 ]
  grep -qxF 'issue create --title ✋ pkg: source moved --label update-held --body-file -' "$GH_LOG"
  [ "$(grep -c 'default_branch' "$GH_LOG")" = 1 ]
  run cat "$BODY_LOG"
  [ "$output" = $'moved_compare_counts .status/pkg\nmoved_issue_body .status/pkg https://example.invalid/run trunk 1 file, +1 -1' ]
}

# Sources that moved again give another accept_moved block, and the issue gets it
@test "check-updates: the issue step writes the body of an open issue of a moved source anew for another block" {
  MOVED_BLOCK=$'accept_moved:\n  commit: new' GH_BODY=$'body\n```yaml\naccept_moved:\n  commit: old\n```' \
    GH_TITLES="✋ pkg: source moved" run_issue_step pkg="moved: 1.0.0" _moved="$MOVED_LINE"
  [ "$status" -eq 0 ]
  grep -qxF 'issue edit 41 --body-file -' "$GH_LOG"
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = 0 ]
  MOVED_BLOCK=$'accept_moved:\n  commit: old' GH_BODY=$'body\n```yaml\naccept_moved:\n  commit: old\n```\n<!-- aur: a -->' \
    GH_TITLES="✋ pkg: source moved" run_issue_step pkg="moved: 1.0.0" _moved="$MOVED_LINE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Issue already open: ✋ pkg: source moved"* ]]
  run grep -c -e '^issue edit' -e '^issue create' "$GH_LOG"
  [ "$output" = 0 ]
  # A push to the AUR gives the same block another head of the AUR
  MOVED_AUR=b MOVED_BLOCK=$'accept_moved:\n  commit: old' GH_BODY=$'body\n```yaml\naccept_moved:\n  commit: old\n```\n<!-- aur: a -->' \
    GH_TITLES="✋ pkg: source moved" run_issue_step pkg="moved: 1.0.0" _moved="$MOVED_LINE"
  [ "$status" -eq 0 ]
  grep -qxF 'issue edit 41 --body-file -' "$GH_LOG"
}

# Bodies without an accept_moved block hold the link of the run before any fence
@test "check-updates: the issue step leaves an open issue of a moved source whose body differs in the run alone" {
  MOVED_BLOCK=none GH_BODY=$'body\nRun: https://example.invalid/old\nThe run read no commit of the tag.\n<!-- aur: a -->' \
    GH_TITLES="✋ pkg: source moved" run_issue_step pkg="moved: 1.0.0" _moved="$MOVED_LINE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Issue already open: ✋ pkg: source moved"* ]]
  no_call '^issue edit'
  MOVED_BLOCK=none GH_BODY=$'body\nRun: https://example.invalid/old\nThe run read another text.\n<!-- aur: a -->' \
    GH_TITLES="✋ pkg: source moved" run_issue_step pkg="moved: 1.0.0" _moved="$MOVED_LINE"
  [ "$status" -eq 0 ]
  grep -qxF 'issue edit 41 --body-file -' "$GH_LOG"
}

# The check run gives moved without verify while the open issue names the sources of upstream
@test "check-updates: the issue step leaves the issue of a moved source that verify did not download" {
  MOVED_BLOCK=$'accept_moved:\n  commit: new' GH_BODY=$'body\n```yaml\naccept_moved:\n  commit: old\n```' \
    GH_TITLES="✋ pkg: source moved" run_issue_step pkg="moved: 1.0.0" _moved=$'other\t1\tsha256sums\tx\t1\t2'
  [ "$status" -eq 0 ]
  run grep -c -e '^issue edit' -e '^issue create' "$GH_LOG"
  [ "$output" = 0 ]
  [ ! -s "$BODY_LOG" ]
}

@test "check-updates: the issue step lists the open issues of each label once" {
  GH_TITLES=$'✋ pkg: source moved\n✋ foo: update held\n🔔 bar: commits by others in the AUR' GH_BODY=body \
    run_issue_step pkg="moved: 1.0.0" _moved="$MOVED_LINE" foo="held: 29+2" _alerts=$'foo\thold\tRaise makedepends' bar="updated: 2.0" \
    _others=$'bar\t2.0-1\tc3\tJohn\tFix'
  [ "$status" -eq 0 ]
  [ "$(grep -c '^api repos/owner/fork/issues?labels=update-held&' "$GH_LOG")" -eq 1 ]
  [ "$(grep -c '^api repos/owner/fork/issues?labels=update-notice&' "$GH_LOG")" -eq 1 ]
  [ "$(grep -E '^issue (comment|edit) ' "$GH_LOG" | sort)" = "$(printf '%s\n' 'issue comment 41 --body-file -' \
    'issue comment 42 --body-file -' 'issue edit 41 --body-file -' 'issue edit 42 --body-file -')" ]
}

# Up to date without a comparison of the sources in the run tells nothing of them
@test "check-updates: the close step closes the issue of a moved source after a push or a comparison of its sources" {
  GH_OPEN=$'12 ✋ foo: source moved\n13 ✋ bar: source moved\n14 ✋ baz: source moved\n15 ✋ qux: source moved\n16 ✋ quux: source moved\n17 ✋ arch: source moved' \
    run_close_step foo=up_to_date bar="moved: 1.0" baz="rebuilt: 1.0" qux="source_check: 1.0" quux=up_to_date \
    arch="arch_added: 1.0 aarch64" _sources=$'foo\tc\t\t\tv1.0\to/r\t\t\t'
  [ "$status" -eq 0 ]
  grep -q '^issue close 12 ' "$GH_LOG"
  grep -q '^issue close 14 ' "$GH_LOG"
  run grep -c -E '^issue close (13|15|16|17) ' "$GH_LOG"
  [ "$output" = 0 ]
}

# Packages without a YAML get no check, so no status of a later run closes their issues
@test "check-updates: the close step closes the issues of a package whose YAML is gone" {
  GH_OPEN=$'1 ❌ gone: update failed\n2 ✋ gone: update held\n3 ⚠️ gone: 1.2 without aarch64\n4 ❌ kept: check failed\n5 ✋ gone: source moved' \
    run_close_step kept="check_failed: boom" _packages=kept
  [ "$status" -eq 0 ]
  grep -qxF 'issue close 1 --comment `packages/gone.yml` is gone as of https://example.invalid/run.' "$GH_LOG"
  grep -q '^issue close 2 ' "$GH_LOG"
  grep -q '^issue close 3 ' "$GH_LOG"
  grep -q '^issue close 5 ' "$GH_LOG"
  run grep -c '^issue close 4 ' "$GH_LOG"
  [ "$output" = "0" ]
  GH_OPEN=$'6 🔔 gone: 1.2 notice\n7 🔔 gone: commits by others in the AUR\n8 🔔 kept: 1.2 notice\n9 🔔 gone: 1.2 notice again' \
    run_close_step kept="check_failed: boom" _packages=kept
  [ "$status" -eq 0 ]
  [ "$(grep '^issue close' "$GH_LOG" | cut -d ' ' -f 3)" = $'6\n7' ]
}

# The names of the AUR, and titles that only look like those a run writes, names
# the AUR refuses included
@test "check-updates: the close step reads the package of each title exactly" {
  GH_OPEN=$'1 ❌ foo.bar: check failed\n2 ❌ x: update failed\n3 ❌ Foo-Bin: check failed\n4 ✋ c++: update held\n5 ⚠️ a@b_c: 1.0 without aarch64\n6 ❌ foo: check failed\n7 ❌ foo bar: check failed\n8 ❌ gone: check failed again\n9 Re: ❌ gone: check failed\n10 ✋ gone: update held twice\n11 ⚠️ gone: 1.0 without' \
    run_close_step "_packages="$'fooxbar\nfoo-bin'
  [ "$status" -eq 0 ]
  local n
  for n in 1 2 4 6; do
    grep -q "^issue close $n " "$GH_LOG" || {
      echo "kept $n"
      return 1
    }
  done
  run grep -c -E '^issue close (3|5|7|8|9|10|11) ' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the close step finds an arch issue of a removed package behind 30 others" {
  local i
  GH_OPEN="$(for i in {1..31}; do echo "$i ⚠️ pkg$i: 1.0 without aarch64"; done)" run_close_step _packages=kept
  [ "$status" -eq 0 ]
  grep -q '^issue close 31 ' "$GH_LOG"
}

@test "check-updates: the close step keeps the issues of every package without _packages" {
  GH_OPEN='1 ❌ gone: update failed' run_close_step kept=up_to_date
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the close step finds an open issue behind 30 others" {
  local i
  GH_OPEN="$(for i in {1..30}; do echo "$i ❌ pkg$i: check failed"; done)"$'\n31 ❌ foo: check failed' \
    run_close_step foo=up_to_date
  [ "$status" -eq 0 ]
  grep -q '^issue close 31 ' "$GH_LOG"
}

@test "check-updates: the close step leaves the issues that another account opened" {
  GH_OTHER_OPEN=$'2 ❌ foo: check failed\n3 ✋ bar: source moved' \
    run_close_step foo=up_to_date bar=up_to_date _sources=$'bar\tc\t\t\tv1.0\to/r\t\t\t'
  [ "$status" -eq 0 ]
  no_call '^issue close'
}

@test "check-updates: closes the check issue of a package whose check passed" {
  GH_OPEN=$'12 ❌ foo: check failed\n13 ❌ bar: check failed' \
    run_close_step foo=up_to_date bar="new_version: 2.0.0"
  [ "$status" -eq 0 ]
  grep -qx 'issue close 12 --comment comment' "$GH_LOG"
  grep -qx 'issue close 13 --comment comment' "$GH_LOG"
  run cat "$BODY_LOG"
  [ "$output" = $'close_comment .status/foo https://example.invalid/run\nclose_comment .status/bar https://example.invalid/run' ]
}

@test "check-updates: closes the update issue of a package that reached the AUR" {
  GH_OPEN=$'12 ❌ foo: update failed\n13 ❌ bar: update failed\n14 ❌ baz: update failed\n15 ❌ qux: update failed\n16 ❌ quux: update failed' \
    run_close_step foo=up_to_date bar="updated: 2.0.0" baz="downgrade: 1.0.0" qux="rebuilt: 1.0.0" quux="arch_added: 1.0.0 aarch64"
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "5" ]
}

@test "check-updates: keeps the update issue of a package that has not reached the AUR" {
  GH_OPEN=$'12 ❌ foo: update failed\n13 ❌ bar: update failed\n14 ❌ baz: update failed' \
    run_close_step foo="new_version: 2.0.0" bar="downgrade_skipped: 1.0.0" baz="update_failed: boom"
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: an update in its cooldown closes the check issue and keeps the others" {
  GH_OPEN=$'12 ❌ foo: check failed\n13 ❌ bar: update failed\n14 ✋ baz: update held' \
    run_close_step foo="cooldown: 2026-11-12" bar="cooldown: 2026-11-12" baz="cooldown: 2026-11-12"
  [ "$status" -eq 0 ]
  grep -qx 'issue close 12 --comment comment' "$GH_LOG"
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "1" ]
}

@test "check-updates: keeps the issues of a package whose check still fails" {
  GH_OPEN=$'12 ❌ foo: check failed\n13 ❌ foo: update failed' \
    run_close_step foo="check_failed: API down"
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: closes no issue of another package" {
  GH_OPEN=$'12 ❌ foo-bar: check failed\n13 ❌ Check AUR Package Updates failed' \
    run_close_step foo=up_to_date
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

# The body of the issue holds at most HOST_BODY_MAX characters, and the run summary every package
@test "check-updates: lists every package without a key in the run summary when its issue has no room" {
  local i list=""
  for i in $(seq 1 1000); do
    list+="p$i"$'\t'"python"$'\n'
  done
  run_issue_step _requirements="${list%$'\n'}"
  [ "$status" -eq 0 ]
  grep -qxF -- '- `p1000`: python' "$BATS_TEST_TMPDIR/summary"
  [ "$(grep -c '^- `p' "$BATS_TEST_TMPDIR/summary")" = 1000 ]
  run_issue_step _requirements=$'p1\tpython'
  [ ! -e "$BATS_TEST_TMPDIR/summary" ]
}

# GitHub allows 500 writes of content an hour, and no failed package goes unreported
@test "check-updates: puts the failed packages past the writes of the run into one issue" {
  ISSUE_WRITE_MAX=3 run_issue_step a="check_failed: boom a" b="check_failed: boom b" c="check_failed: \`boom\` @octocat" \
    d="update_failed: boom d"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue create' "$GH_LOG" | sed 's/ --label.*//')" = $'issue create --title ❌ a: check failed\nissue create --title ❌ b: check failed\nissue create --title ❌ 2 failed packages of run 7' ]
  # The log of the step Write the run summary holds the whole error of each of them
  [ ! -s "$BATS_TEST_TMPDIR/summary" ]
}

# The issue of a run closes once each of its packages recovered, has an issue of its own or
# has no YAML
@test "check-updates: closes the issue of the failed packages of a run once each has recovered or its own issue" {
  local group=$'- `c`: `boom`\n- `d`: `boom`'
  GH_BODY=$group GH_OPEN=$'5 ❌ 2 failed packages of run 7\n6 ❌ d: check failed' \
    run_close_step c=up_to_date d="check_failed: boom"
  [ "$status" -eq 0 ]
  grep -qx 'issue close 5 --comment Each package of this issue recovered, has an issue of its own or has no YAML in https://example.invalid/run.' "$GH_LOG"
  GH_BODY=$group GH_OPEN=$'5 ❌ 2 failed packages of run 7' run_close_step c=up_to_date d="check_failed: boom"
  no_call '^issue close 5'
  GH_BODY=$group GH_OPEN=$'5 ❌ 2 failed packages of run 7' run_close_step c=up_to_date d="unchecked: out of time"
  no_call '^issue close 5'
  # Cut issues name some of their packages, so they close once no package fails without an issue
  local cut=$'- `c`: `boom`\n- and 2 more packages, which the log of the step Write the run summary lists'
  GH_BODY=$cut GH_OPEN=$'5 ❌ 3 failed packages of run 7' run_close_step c=up_to_date e="check_failed: boom"
  no_call '^issue close 5'
  GH_BODY=$cut GH_OPEN=$'5 ❌ 3 failed packages of run 7\n6 ❌ e: check failed' run_close_step c=up_to_date e="check_failed: boom"
  grep -q '^issue close 5' "$GH_LOG"
  # Runs of many packages leave some unchecked in each run, and only the named ones keep a cut issue open
  GH_BODY=$cut GH_OPEN=$'5 ❌ 3 failed packages of run 7' run_close_step c=up_to_date e="unchecked: out of time"
  grep -q '^issue close 5 --comment Each package that this issue names ' "$GH_LOG"
  GH_BODY=$cut GH_OPEN=$'5 ❌ 3 failed packages of run 7' run_close_step c="unchecked: out of time" e=up_to_date
  no_call '^issue close 5'
  # Named packages without a status count as unchecked, unless _packages lacks them
  GH_BODY=$group GH_OPEN=$'5 ❌ 2 failed packages of run 7' run_close_step c=up_to_date _packages=$'c\nd'
  no_call '^issue close 5'
  GH_BODY=$group GH_OPEN=$'5 ❌ 2 failed packages of run 7' run_close_step c=up_to_date
  no_call '^issue close 5'
  GH_BODY=$group GH_OPEN=$'5 ❌ 2 failed packages of run 7' run_close_step c=up_to_date _packages=c
  [ "$status" -eq 0 ]
  grep -q '^issue close 5' "$GH_LOG"
  # Held, pending and skipped updates are no failures
  local status_line
  for status_line in "held: 1.2" "moved: 1.1" "pending: 1.2" "cooldown: 2026-12-31" "jump_skipped: 2026.1" "downgrade_skipped: 1.0"; do
    echo "$status_line"
    GH_BODY=$group GH_OPEN=$'5 ❌ 2 failed packages of run 7' run_close_step c=up_to_date d="$status_line"
    [ "$status" -eq 0 ]
    grep -q '^issue close 5' "$GH_LOG"
  done
  # Unread bodies stop the step and close nothing
  GH_VIEW_FAIL=1 GH_BODY=$group GH_OPEN=$'5 ❌ 2 failed packages of run 7' run_close_step c=up_to_date d=up_to_date
  [ "$status" -ne 0 ]
  no_call '^issue close 5'
  # Closes past the writes of the run wait for the next run
  GH_OPEN=$'12 ❌ foo: check failed\n13 ❌ bar: check failed' ISSUE_WRITE_MAX=3 run_close_step foo=up_to_date bar=up_to_date
  [ "$status" -eq 0 ]
  [ "$(grep -c '^issue close' "$GH_LOG")" = 1 ]
}

# The issue names a failed package as long as its version is not on the AUR
@test "check-updates: keeps the issue of the failed packages of a run while an update of one waits" {
  local status_line
  for status_line in "new_version: 1.2" "available_downgrade: 1.0" "new_build: 1.1" "arch_back: 1.1 aarch64" "source_check: 1.1"; do
    echo "$status_line"
    GH_BODY=$'- `foo`: `boom`' GH_OPEN=$'5 ❌ 1 failed packages of run 7' run_close_step foo="$status_line" _packages=foo
    [ "$status" -eq 0 ]
    no_call '^issue close'
  done
  GH_BODY=$'- `foo`: `boom`' GH_OPEN=$'5 ❌ 1 failed packages of run 7' run_close_step foo="updated: 1.2" _packages=foo
  grep -q '^issue close 5 ' "$GH_LOG"
  # Packages with an issue of their own need no other
  GH_BODY=$'- `foo`: `boom`' GH_OPEN=$'5 ❌ 1 failed packages of run 7\n6 ❌ foo: update failed' run_close_step foo="new_version: 1.2" _packages=foo
  grep -q '^issue close 5 ' "$GH_LOG"
  # The check passed, so this run closes the issue of the failed check
  GH_BODY=$'- `foo`: `boom`' GH_OPEN=$'5 ❌ 1 failed packages of run 7\n6 ❌ foo: check failed' run_close_step foo="new_version: 1.2" _packages=foo
  grep -q '^issue close 6 ' "$GH_LOG"
  no_call '^issue close 5'
  # Issues of other packages do not count for foo
  GH_BODY=$'- `foo`: `boom`' GH_OPEN=$'5 ❌ 1 failed packages of run 7\n6 ❌ bar: update failed' \
    run_close_step foo="new_version: 1.2" bar="update_failed: boom" _packages=$'bar\nfoo'
  [ "$status" -eq 0 ]
  no_call '^issue close'
}

# Repositories of 3000 packages can hold more than 1000 open issues of one label
@test "check-updates: the issue steps read every open issue of a label" {
  local i open="" titles=""
  for i in $(seq 1 1000); do
    open+="$i ❌ p$i: check failed"$'\n'
    titles+="❌ p$i: check failed"$'\n'
  done
  GH_OPEN="${open}1001 ❌ foo: check failed" run_close_step foo=up_to_date
  [ "$status" -eq 0 ]
  grep -qx 'issue close 1001 --comment comment' "$GH_LOG"
  GH_TITLES="${titles}❌ foo: check failed" run_issue_step foo="check_failed: boom"
  [ "$status" -eq 0 ]
  ! grep -q '^issue create' "$GH_LOG"
}

# The REST list of issues holds the pull requests too
@test "check-updates: the close step leaves the pull requests of a label alone" {
  GH_PULLS='20 ❌ foo: check failed' GH_OPEN='21 ❌ bar: check failed' run_close_step foo=up_to_date bar=up_to_date
  [ "$status" -eq 0 ]
  grep -q '^issue close 21 ' "$GH_LOG"
  no_call '^issue close 20 '
}

# Anyone can open an issue in a public repository, and each issue looks up the package its title names
@test "check-updates: reads the package from the title of each issue" {
  GH_OPEN=$'12 ❌ g++: check failed\n13 ❌ foo: check failed: again\n14 ❌ $(touch x): check failed\n15 ❌ ../foo: check failed\n16 ❌  foo: check failed\n17 ❌ foo:check failed\n18 Foo: ❌ foo: check failed\n19 ❌ foo: check failed' \
    run_close_step foo=up_to_date g++=up_to_date
  [ "$status" -eq 0 ]
  run grep '^issue close' "$GH_LOG"
  [ "$output" = $'issue close 12 --comment comment\nissue close 19 --comment comment' ]
  [ ! -e "$BATS_TEST_TMPDIR/ws/x" ]
}

@test "check-updates: a run without a failed job closes the issue of a failed run" {
  GH_OPEN=$'12 ❌ foo: check failed\n13 ❌ Check AUR Package Updates failed' \
    CLOSE_STEP="Close the issue of a failed run" run_close_step foo="check_failed: API down"
  [ "$status" -eq 0 ]
  grep -qx 'issue close 13 --comment Run https://example.invalid/run succeeded.' "$GH_LOG"
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "1" ]
}

@test "check-updates: the close of a failed run lists nothing when Issues are disabled" {
  GH_HAS_ISSUES=false GH_FAIL=1 CLOSE_STEP="Close the issue of a failed run" run_close_step foo=up_to_date
  [ "$status" -eq 0 ]
  run grep -c '^issue ' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the close of a failed run waits for the next run past the writes of the run" {
  GH_OPEN='13 ❌ Check AUR Package Updates failed' ISSUE_WRITE_MAX=1 \
    CLOSE_STEP="Close the issue of a failed run" run_close_step foo=up_to_date
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

# Steps without always() run only after no step of the job failed
@test "check-updates: keeps the issue of a failed run after a failed job, the job of the step included" {
  local job condition
  condition=$(yq '.jobs.issues.steps[-1] | select(.name == "Close the issue of a failed run") | .if' "$CHECK_UPDATES")
  for job in prepare verify rules publish; do
    echo "$job"
    [[ " && $condition && " == *" && (needs.$job.result == 'success' || needs.$job.result == 'skipped') && "* ]]
  done
  [[ "$condition" != *"always()"* && "$condition" != *"cancelled()"* && "$condition" != *"failure()"* ]]
}

@test "check-updates: closes the issue of a package that is no longer held" {
  GH_OPEN=$'12 ✋ foo: update held\n13 ✋ bar: update held\n14 ❌ baz: check failed' \
    run_close_step foo=up_to_date bar="held: 29+2" baz="held: 3.0"
  [ "$status" -eq 0 ]
  grep -qx 'issue close 12 --comment comment' "$GH_LOG"
  grep -qx 'issue close 14 --comment comment' "$GH_LOG"
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "2" ]
  run cat "$BODY_LOG"
  [ "$output" = $'close_comment .status/baz https://example.invalid/run\nclose_comment .status/foo https://example.invalid/run' ]
}

@test "check-updates: closes the held issue of a package whose version reached the AUR" {
  GH_OPEN=$'12 ✋ foo: update held\n13 ✋ bar: update held\n14 ✋ baz: update held\n15 ✋ qux: update held\n16 ✋ quux: update held' \
    run_close_step foo=up_to_date bar="updated: 2.0.0" baz="downgrade: 1.0.0" qux="rebuilt: 1.0.0" quux="arch_added: 1.0.0 aarch64"
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "5" ]
}

# Upstream outages and rate limits must not close the issue, or the next
# held run opens it again under a new number
@test "check-updates: keeps the held issue of a package whose version has not reached the AUR" {
  GH_OPEN=$'12 ✋ foo: update held\n13 ✋ bar: update held\n14 ✋ baz: update held' \
    run_close_step foo="check_failed: API down" bar="update_failed: boom" baz="new_version: 2.0.0"
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: closes the issue of an aurtomator release once VERSION holds it or a newer one is out" {
  GH_OPEN=$'21 🚀 aurtomator 0.7.0 available\n22 🚀 aurtomator 0.8.0 available' run_close_step _upstream="current: 0.8.0"
  [ "$status" -eq 0 ]
  grep -qx 'issue close 21 --comment The aurtomator release status is `current: 0.8.0` in https://example.invalid/run.' "$GH_LOG"
  grep -q '^issue close 22 ' "$GH_LOG"
  GH_OPEN=$'21 🚀 aurtomator 0.7.0 available\n22 🚀 aurtomator 0.8.0 available' run_close_step _upstream="newer: 0.8.0"
  [ "$status" -eq 0 ]
  grep -q '^issue close 21 ' "$GH_LOG"
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "1" ]
}

@test "check-updates: keeps the issue of an aurtomator release when the run could not read the release" {
  GH_OPEN=$'21 🚀 aurtomator 0.7.0 available' run_close_step foo=up_to_date
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

# Hundreds of open issues and of packages would make it start programs by the ten thousand
@test "check-updates: the close step starts no program for each pair of open issue and package" {
  local bin="$BATS_TEST_TMPDIR/bin" tool
  mkdir -p "$bin"
  for tool in cat basename; do
    printf '#!/bin/sh\necho %s >>"%s"\nexec /usr/bin/%s "$@"\n' "$tool" "$BATS_TEST_TMPDIR/tools.log" "$tool" >"$bin/$tool"
    chmod +x "$bin/$tool"
  done
  GH_OPEN=$'11 ❌ foo: check failed\n12 ❌ bar: update failed\n13 ✋ baz: update held' \
    run_close_step foo=up_to_date bar=up_to_date baz="updated: 2.0" qux=up_to_date
  [ "$status" -eq 0 ]
  [ "$(grep -c '^issue close' "$GH_LOG")" -eq 3 ]
  [ ! -s "$BATS_TEST_TMPDIR/tools.log" ]
}

@test "check-updates: closes the issue of a host once fewer than 5 of its packages failed to check" {
  local pairs
  mapfile -t pairs < <(host_failures 4 api.github.com a && host_failures 5 apixgithub.com x && host_failures 5 cdn.gitlab.com y)
  GH_OPEN=$'21 ❌ api.github.com: 6 packages failed to check\n22 ❌ apixgithub.com: 5 packages failed to check\n23 ❌ gitlab.com: 7 packages failed to check\n24 ❌ gitlab.com: many packages failed to check' \
    CLOSE_STEP="Close resolved host issues" run_close_step "${pairs[@]}" _packages=a1
  [ "$status" -eq 0 ]
  grep -qx 'issue close 21 --comment Fewer than 5 packages of `api.github.com` failed to check in https://example.invalid/run.' "$GH_LOG"
  grep -qx 'issue close 23 --comment Fewer than 5 packages of `gitlab.com` failed to check in https://example.invalid/run.' "$GH_LOG"
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "2" ]
}

@test "check-updates: the close of a host issue past the limits of GitHub fails no step" {
  local pairs
  mapfile -t pairs < <(host_failures 4 api.github.com a)
  ISSUE_WRITE_MAX=0 GH_OPEN="21 ❌ api.github.com: 6 packages failed to check" CLOSE_STEP="Close resolved host issues" \
    run_close_step "${pairs[@]}" _packages=a1
  [ "$status" -eq 0 ]
  no_call '^issue close'
}

@test "check-updates: closes the issues of the failed checks and updates of a host apart" {
  local pairs
  mapfile -t pairs < <(host_failures 4 aur.archlinux.org u update && host_failures 5 aur.archlinux.org c)
  GH_OPEN=$'21 ❌ aur.archlinux.org: 6 packages failed to update\n22 ❌ aur.archlinux.org: 5 packages failed to check' \
    CLOSE_STEP="Close resolved host issues" run_close_step "${pairs[@]}" _packages=u1
  [ "$status" -eq 0 ]
  [ "$(grep '^issue close' "$GH_LOG")" = 'issue close 21 --comment Fewer than 5 packages of `aur.archlinux.org` failed to update in https://example.invalid/run.' ]
  mapfile -t pairs < <(host_failures 5 aur.archlinux.org u update && host_failures 4 aur.archlinux.org c)
  GH_OPEN=$'21 ❌ aur.archlinux.org: 6 packages failed to update\n22 ❌ aur.archlinux.org: 5 packages failed to check' \
    CLOSE_STEP="Close resolved host issues" run_close_step "${pairs[@]}" _packages=u1
  [ "$status" -eq 0 ]
  [ "$(grep '^issue close' "$GH_LOG")" = 'issue close 22 --comment Fewer than 5 packages of `aur.archlinux.org` failed to check in https://example.invalid/run.' ]
  # Statuses of a failed prepare, verify or publish job can lack failed updates, so the issues of failed updates stay open
  mapfile -t pairs < <(host_failures 4 aur.archlinux.org c)
  UPDATED=false GH_OPEN=$'21 ❌ aur.archlinux.org: 6 packages failed to update\n22 ❌ aur.archlinux.org: 5 packages failed to check' \
    CLOSE_STEP="Close resolved host issues" run_close_step "${pairs[@]}" _packages=c1
  [ "$status" -eq 0 ]
  [ "$(grep '^issue close' "$GH_LOG" | cut -d ' ' -f 1-3)" = 'issue close 22' ]
}

# Publish keeps the statuses of the check run after a failed verify job, so no update of the run ran
@test "check-updates: closes host issues of failed updates after prepare, verify and publish succeeded or were skipped" {
  local want job
  for job in prepare verify publish; do
    want+="${want:+ && }(needs.$job.result == 'success' || needs.$job.result == 'skipped')"
  done
  run yq '.jobs.issues.steps[] | select(.name == "Close resolved host issues") | .env.UPDATED' "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" = "\${{ $want }}" ]
}

# Packages the check did not reach in this run tell nothing about their host
@test "check-updates: closes no host issue in a run that left a package unchecked" {
  local pairs
  mapfile -t pairs < <(host_failures 4 api.github.com a)
  GH_OPEN=$'21 ❌ api.github.com: 6 packages failed to check\n22 ❌ late: check failed' \
    CLOSE_STEP="Close resolved host issues" run_close_step "${pairs[@]}" _packages=late "late=unchecked: the check ran out of its 20 minutes in this run"
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

# Updates that wait for a later run did not run, so they tell nothing about the host of an earlier failure
@test "check-updates: closes no issue of the failed updates of a host in a run that left an update waiting" {
  local pairs open=$'21 ❌ aur.archlinux.org: 6 packages failed to update\n22 ❌ aur.archlinux.org: 5 packages failed to check'
  mapfile -t pairs < <(host_failures 4 aur.archlinux.org u update)
  GH_OPEN=$open CLOSE_STEP="Close resolved host issues" run_close_step "${pairs[@]}" _packages=late "late=new_version: 2.0"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue close' "$GH_LOG" | cut -d ' ' -f 1-3)" = 'issue close 22' ]
  GH_OPEN=$open CLOSE_STEP="Close resolved host issues" run_close_step "${pairs[@]}" _packages=late "late=updated: 2.0"
  [ "$status" -eq 0 ]
  [ "$(grep '^issue close' "$GH_LOG" | cut -d ' ' -f 1-3)" = $'issue close 21\nissue close 22' ]
}

@test "check-updates: an unchecked line in the error of a failed check closes host issues all the same" {
  local pairs
  mapfile -t pairs < <(host_failures 4 api.github.com a)
  GH_OPEN=$'21 ❌ api.github.com: 6 packages failed to check' CLOSE_STEP="Close resolved host issues" \
    run_close_step "${pairs[@]}" _packages=b $'b=check_failed: fatal: remote error: access denied\nunchecked: x'
  [ "$status" -eq 0 ]
  grep -qx 'issue close 21 --comment Fewer than 5 packages of `api.github.com` failed to check in https://example.invalid/run.' "$GH_LOG"
}

# check-all.sh writes _packages after its loop, so a publish that its job stops leaves none
@test "check-updates: closes no host issue on statuses without _packages" {
  local pairs
  mapfile -t pairs < <(host_failures 2 api.github.com a)
  GH_OPEN=$'21 ❌ api.github.com: 6 packages failed to check' CLOSE_STEP="Close resolved host issues" run_close_step "${pairs[@]}"
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: closes the arch issue of a package that _without of publish lists no more" {
  GH_OPEN=$'12 ⚠️ foo: 28+23 without aarch64\n13 ⚠️ bar: 1.0 without riscv64' \
    run_close_step foo=up_to_date bar=up_to_date _without=$'bar\t1.1\triscv64'
  [ "$status" -eq 0 ]
  grep -qx 'issue close 12 --comment comment' "$GH_LOG"
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "1" ]
  [ "$(cat "$BODY_LOG")" = "arch_close_comment foo https://example.invalid/run" ]
}

@test "check-updates: keeps the arch issue of a package that _without names alone" {
  GH_OPEN=$'12 ⚠️ foo: 28+23 without aarch64' run_close_step foo="check_failed: yq cannot read packages/foo.yml" _without=foo
  [ "$status" -eq 0 ]
  no_call '^issue close'
}

# awk compares two fields that look like numbers as numbers, and 1e2 and 100 are both 100
@test "check-updates: closes the arch issue of a package when _without lists another one alone" {
  GH_OPEN=$'12 ⚠️ 1e2: 2.0 without aarch64' run_close_step 1e2=up_to_date 100=up_to_date _without=$'100\t1.0\taarch64'
  [ "$status" -eq 0 ]
  grep -qx 'issue close 12 --comment comment' "$GH_LOG"
}

@test "check-updates: closes the notice of commits by others of a package that _others lists no more" {
  GH_OPEN=$'14 🔔 foo: commits by others in the AUR\n15 🔔 bar: commits by others in the AUR\n16 🔔 foo: 1.0 notice' \
    run_close_step foo=up_to_date bar="updated: 2.0" _others=$'bar\t2.0-1\tc1\tJane\tFix'
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "1" ]
  grep -q '^issue close 14 --comment ' "$GH_LOG"
  # Runs without _others close none
  GH_OPEN=$'14 🔔 foo: commits by others in the AUR' run_close_step foo=up_to_date
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

# Closes of older notices past the writes of the run that opened a newer one wait for a later run
@test "check-updates: closes the version notices of a package but its newest" {
  GH_OPEN=$'16 🔔 foo: 1.0 notice\n18 🔔 foo: 1.2 notice\n17 🔔 foo: 1.1 notice\n19 🔔 foo: commits by others in the AUR\n20 🔔 foo-bar: 0.9 notice\n21 🔔 bar: 2.0 notice\n14 🔔 re: 🔔 foo: 0.8 notice\n15 🔔 foo: 0.9 notice and more' \
    run_close_step foo=up_to_date
  [ "$status" -eq 0 ]
  [ "$(grep '^issue close' "$GH_LOG" | cut -d ' ' -f 3)" = $'16\n17' ]
  [ "$(grep -c '^notice_close_comment foo 1.2 #18$' "$BODY_LOG")" -eq 2 ]
}

@test "check-updates: keeps the arch issues in a run without the _without of publish" {
  GH_OPEN=$'12 ⚠️ foo: 28+23 without aarch64' run_close_step foo=up_to_date
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
  run grep -c -- '--label arch-missing' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: closes no arch issue whose title names no package" {
  GH_OPEN=$'12 ⚠️ foo bar: 1.0 without aarch64\n13 ⚠️ `x`: 1.0 without aarch64\n14 ⚠️ no colon\n15 ⚠️ Foo: 1.0 without aarch64\n16 ⚠️ _x: 1.0 without aarch64' \
    run_close_step _without=
  [ "$status" -eq 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the close step lists nothing when Issues are disabled" {
  GH_HAS_ISSUES=false GH_FAIL=1 run_close_step foo=up_to_date
  [ "$status" -eq 0 ]
  run grep -c '^issue ' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "check-updates: the close step fails when the open issues cannot be listed" {
  GH_FAIL=1 run_close_step foo=up_to_date
  [ "$status" -ne 0 ]
  run grep -c '^issue close' "$GH_LOG"
  [ "$output" = "0" ]
}

# Verify jobs that fail as a job hand over nothing, and the failed run gets one issue
@test "check-updates: publish keeps every status of the check run after a failed verify" {
  local keep ws="$BATS_TEST_TMPDIR/ws" list="$BATS_TEST_TMPDIR/data/handoff/status/_unverified"
  keep=$(step_index publish "Keep the statuses after a failed verify")
  [ "$keep" -gt "$(step_index publish "Download verified handoff")" ]
  [ "$keep" -lt "$(step_index publish "Find packages to push")" ]
  run yq '.jobs.publish.steps[] | select(.name == "Keep the statuses after a failed verify") | .if' "$CHECK_UPDATES"
  [ "$output" = "needs.check.outputs.prepare == 'true' && needs.verify.result != 'success'" ]
  step_run publish "Keep the statuses after a failed verify" >"$BATS_TEST_TMPDIR/step.sh"
  mkdir -p "$ws/packages"
  run sh -e -c 'cd "$1" && DATA="$2" sh -e "$3"' _ "$ws" "$BATS_TEST_TMPDIR/data" "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  [ -f "$list" ]
  [ ! -s "$list" ]
  touch "$ws/packages/foo.yml" "$ws/packages/bar.yml" "$ws/packages/notes.txt"
  run sh -e -c 'cd "$1" && DATA="$2" sh -e "$3"' _ "$ws" "$BATS_TEST_TMPDIR/data" "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  [ "$(<"$list")" = $'bar\nfoo' ]
  run run_find_packages_step
  [ "$output" = "packages=false" ]
}

# Makes KEYS_DIR with the home of builder and stubs of sudo, chown and chgrp; builder must
# enter it, and the temporary directory of bats has mode 0700
make_keys_dir() {
  KEYS_DIR=$(mktemp -d /tmp/aurtomator-keys.XXXXXX)
  chmod 0755 "$KEYS_DIR"
  mkdir -m 0755 "$KEYS_DIR/bin" "$KEYS_DIR/home"
  # Under root, as in CI, builder is nobody, so the tests run two real uids
  cat >"$KEYS_DIR/bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "$1 $2" == "-u builder" ]] || exit 97
shift 2
home="${0%/bin/sudo}/home"
if ((EUID == 0)); then
  exec setpriv --reuid=65534 --regid=65534 --clear-groups env HOME="$home" "$@"
fi
exec env HOME="$home" "$@"
EOF
  cat >"$KEYS_DIR/bin/chown" <<'EOF'
#!/usr/bin/env bash
((EUID == 0)) || exit 0
args=()
for arg; do
  case "$arg" in
    builder) arg=nobody ;;
    builder:builder) arg=nobody:nobody ;;
  esac
  args+=("$arg")
done
exec "/usr/bin/${0##*/}" "${args[@]}"
EOF
  chmod 0755 "$KEYS_DIR/bin/sudo" "$KEYS_DIR/bin/chown"
  ln -s chown "$KEYS_DIR/bin/chgrp"
  "$KEYS_DIR/bin/chown" builder:builder "$KEYS_DIR/home"
}

# Ends the agent of keyring $1, and removes the socket directory that gpg makes for the keyring
# under /run/user for a test user and that the agent leaves behind
end_gpg_agent() {
  gpgconf --homedir "$1" --kill gpg-agent 2>/dev/null || true
  [[ "$(gpgconf --homedir "$1" --list-dirs socketdir)" == "$1" ]] ||
    gpgconf --homedir "$1" --remove-socketdir 2>/dev/null || true
}

# Ends the agents that Setup AUR SSH started in a test
stop_ssh_agents() {
  local pid
  for pid in $(sed -n 's/^agent-pid=\([1-9][0-9]*\)$/\1/p' "$BATS_TEST_TMPDIR/output" 2>/dev/null); do
    kill "$pid" 2>/dev/null || true
  done
}

# Ends the agent that Setup GPG started in a test
stop_gpg_agents() {
  local dir
  for dir in "$KEYS_DIR/run/gnupg" "$KEYS_DIR/gnupg"; do
    [[ ! -d "$dir" ]] || end_gpg_agent "$dir"
  done
}

stop_key_agents() {
  stop_ssh_agents
  stop_gpg_agents
}

# Runs a command as builder through the stub of make_keys_dir
as_builder() {
  env -u SSH_AUTH_SOCK -u GNUPGHOME -u GIT_CONFIG_GLOBAL -u XDG_CONFIG_HOME PATH="$KEYS_DIR/bin:$PATH" \
    sudo -u builder "$@"
}

# Prints the path of an Ed25519 key with passphrase $1, none by default
make_ssh_key() {
  local key="$BATS_TEST_TMPDIR/ssh-key-${1:-plain}"
  [[ -f "$key" ]] || ssh-keygen -q -t ed25519 -N "${1:-}" -C lab -f "$key" </dev/null
  echo "$key"
}

# Runs Setup AUR SSH with AUR_SSH_KEY=$1, the key of make_ssh_key by default, and SSH_DIR in
# the home of builder in KEYS_DIR; the step runs with no terminal, as in CI
run_setup_ssh_step() {
  local step="$BATS_TEST_TMPDIR/step.sh" key="${1-}" block dir
  [[ -n "${KEYS_DIR:-}" ]] || make_keys_dir
  stop_ssh_agents
  rm -rf -- "$KEYS_DIR/home/.ssh"
  [[ $# -gt 0 ]] || key=$(<"$(make_ssh_key)")
  block=$(step_run publish "Setup AUR SSH")
  dir=$(sed -n 's/^ *SSH_DIR="\(.*\)"$/\1/p' <<<"$block")
  [ "$dir" = /home/builder/.ssh ]
  printf '%s\n' "${block//"$dir"/"$KEYS_DIR/home/.ssh"}" >"$step"
  : >"$BATS_TEST_TMPDIR/output"
  run env -u SSH_AUTH_SOCK -u SSH_AGENT_PID -u DISPLAY -u WAYLAND_DISPLAY PATH="$KEYS_DIR/bin:$PATH" \
    GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" AUR_SSH_KEY="$key" setsid -w timeout 60 sh -e "$step"
}

# Prints the keys that the agent of Setup AUR SSH holds, as builder
list_agent_keys() {
  as_builder env SSH_AUTH_SOCK="$KEYS_DIR/home/.ssh/agent.sock" ssh-add -l
}

@test "check-updates: Setup AUR SSH fails on an empty key" {
  run grep -o -F /home/builder <<<"$(step_run publish "Setup AUR SSH")"
  [ "${#lines[@]}" -eq 1 ]
  run_setup_ssh_step ""
  [ "$status" -eq 1 ]
  [ "$output" = "::error::The secret 'AUR_SSH_KEY' is empty" ]
  [ ! -e "$KEYS_DIR/home/.ssh" ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
}

@test "check-updates: Setup AUR SSH loads the key into an agent of builder and writes no key file" {
  local key ssh_dir
  key=$(make_ssh_key)
  run_setup_ssh_step
  [ "$status" -eq 0 ]
  [[ "$(<"$BATS_TEST_TMPDIR/output")" =~ ^agent-pid=[1-9][0-9]*$ ]]
  run list_agent_keys
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [ "$(cut -d' ' -f2 <<<"$output")" = "$(ssh-keygen -lf "$key.pub" | cut -d' ' -f2)" ]
  ssh_dir="$KEYS_DIR/home/.ssh"
  [ "$(ls "$ssh_dir")" = $'agent.sock\nconfig\nknown_hosts' ]
  sed '/^-----/d' "$key" >"$BATS_TEST_TMPDIR/key-lines"
  [ -s "$BATS_TEST_TMPDIR/key-lines" ]
  run grep -r -l -F -D skip -f "$BATS_TEST_TMPDIR/key-lines" "$ssh_dir"
  [ "$status" -eq 1 ]
}

@test "check-updates: Setup AUR SSH points ssh at the agent" {
  local ssh_dir
  run_setup_ssh_step
  [ "$status" -eq 0 ]
  ssh_dir="$KEYS_DIR/home/.ssh"
  grep -qxF "  IdentityAgent $ssh_dir/agent.sock" "$ssh_dir/config"
  run grep -c IdentityFile "$ssh_dir/config"
  [ "$output" = 0 ]
  run as_builder ssh -G -F "$ssh_dir/config" aur.archlinux.org
  [ "$status" -eq 0 ]
  grep -qxF "identityagent $ssh_dir/agent.sock" <<<"$output"
}

# ssh waits for a silent host as long as TCP does, minutes past the timeout of a publish
@test "check-updates: Setup AUR SSH gives up a connection after 30 seconds" {
  run_setup_ssh_step
  [ "$status" -eq 0 ]
  grep -qx '  ConnectTimeout 30' "$KEYS_DIR/home/.ssh/config"
}

# The packages of publish share one connection, which outlives the timeout of a publish
@test "check-updates: Setup AUR SSH ends a connection that stays silent for a minute" {
  run_setup_ssh_step
  [ "$status" -eq 0 ]
  run as_builder ssh -G -F "$KEYS_DIR/home/.ssh/config" aur.archlinux.org
  [ "$status" -eq 0 ]
  grep -qx 'serveraliveinterval 15' <<<"$output"
}

# https://aur.archlinux.org lists the Ed25519 host key as SHA256:RFzBCUItH9LZS0cKB5UE6ceAYhBD5C8GeOBip8Z11+4
@test "check-updates: Setup AUR SSH trusts the AUR host key alone" {
  local ssh_dir
  run_setup_ssh_step
  [ "$status" -eq 0 ]
  ssh_dir="$KEYS_DIR/home/.ssh"
  [ "$(stat -c %a "$ssh_dir")" = 700 ]
  run ssh-keygen -lf "$ssh_dir/known_hosts"
  [ "$output" = "256 SHA256:RFzBCUItH9LZS0cKB5UE6ceAYhBD5C8GeOBip8Z11+4 aur.archlinux.org (ED25519)" ]
  grep -qx '  StrictHostKeyChecking yes' "$ssh_dir/config"
}

# Code of builder could read the key from an agent whose memory it can read
@test "check-updates: Setup AUR SSH fails when builder can read the memory of the agent" {
  make_keys_dir
  printf '%s\n' '#!/bin/sh' 'sleep 300 >/dev/null 2>&1 3>&- &' 'echo "SSH_AGENT_PID=$!; export SSH_AGENT_PID;"' \
    >"$KEYS_DIR/bin/ssh-agent"
  chmod 0755 "$KEYS_DIR/bin/ssh-agent"
  run_setup_ssh_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'builder' can read the memory of 'ssh-agent'" ]
  [[ "$(<"$BATS_TEST_TMPDIR/output")" =~ ^agent-pid=[1-9][0-9]*$ ]]
}

# ssh-add finds no terminal for a passphrase in CI
@test "check-updates: Setup AUR SSH fails on a key that ssh-add cannot load" {
  local kind key
  for kind in junk secret; do
    echo "$kind"
    key=junk
    [[ "$kind" == junk ]] || key=$(<"$(make_ssh_key secret)")
    run_setup_ssh_step "$key"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::'ssh-add' could not load 'AUR_SSH_KEY', a key with a passphrase cannot load in CI" ]]
    run list_agent_keys
    [ "$output" = "The agent has no identities." ]
  done
}

@test "check-updates: Setup AUR SSH fails when the agent holds another key" {
  make_keys_dir
  printf '%s\n' '#!/bin/sh' '[ "$1" != -l ] || echo "256 SHA256:other lab (ED25519)"' 'exec /usr/bin/ssh-add "$@"' \
    >"$KEYS_DIR/bin/ssh-add"
  chmod 0755 "$KEYS_DIR/bin/ssh-add"
  run_setup_ssh_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::The agent of 'builder' holds other than one key" ]
}

# ssh-add -l prints a line for an agent with no key too
@test "check-updates: Setup AUR SSH fails when the agent holds no key" {
  make_keys_dir
  printf '%s\n' '#!/bin/sh' '[ "$1" != -q ] || { cat >/dev/null; exit 0; }' 'exec /usr/bin/ssh-add "$@"' \
    >"$KEYS_DIR/bin/ssh-add"
  chmod 0755 "$KEYS_DIR/bin/ssh-add"
  run_setup_ssh_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::The agent of 'builder' holds other than one key" ]
}

# Runs Find packages to push in $BATS_TEST_TMPDIR/ws and prints its outputs
run_find_packages_step() {
  mkdir -p "$BATS_TEST_TMPDIR/ws" "$BATS_TEST_TMPDIR/data"
  step_run publish "Find packages to push" >"$BATS_TEST_TMPDIR/step.sh"
  : >"$BATS_TEST_TMPDIR/output"
  (cd "$BATS_TEST_TMPDIR/ws" && DATA="$BATS_TEST_TMPDIR/data" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" sh -e "$BATS_TEST_TMPDIR/step.sh")
  cat "$BATS_TEST_TMPDIR/output"
}

# Runs Write the run summary with the name=status pairs as statuses and aurtomator/ linked to
# this repository, and prints the summary; the log of the step goes to $BATS_TEST_TMPDIR/step.log
run_summary_step() {
  local ws="$BATS_TEST_TMPDIR/ws" pair
  mkdir -p "$ws"
  ln -sfn "$BATS_TEST_DIRNAME/.." "$ws/aurtomator"
  for pair in "$@"; do
    mkdir -p "$ws/.status"
    printf '%s\n' "${pair#*=}" >"$ws/.status/${pair%%=*}"
  done
  step_run issues "Write the run summary" >"$BATS_TEST_TMPDIR/step.sh"
  : >"$BATS_TEST_TMPDIR/summary"
  (cd "$ws" && GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary" sh -e "$BATS_TEST_TMPDIR/step.sh") >"$BATS_TEST_TMPDIR/step.log"
  cat "$BATS_TEST_TMPDIR/summary"
}

@test "check-updates: the summary step prints each whole error to its log" {
  run run_summary_step foo=$'check_failed: one\n::error::two' bar=up_to_date
  [ "$status" -eq 0 ]
  [[ "$output" == *'`foo`: check failed'* ]]
  run cat "$BATS_TEST_TMPDIR/step.log"
  [[ "${lines[0]}" == "::stop-commands::"* ]]
  [ "${lines[1]}" = "foo: check failed" ]
  [ "${lines[3]}" = "::error::two" ]
}

@test "check-updates: the summary step writes the summary of the statuses" {
  run run_summary_step foo="updated: 1.2.0" bar=up_to_date
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "2 packages, 1 up to date." ]
  [[ "$output" == *'| `foo` | 📦 updated to 1.2.0 |'* ]]
}

@test "check-updates: the summary step writes nothing without statuses" {
  run run_summary_step
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "check-updates: Find packages to push counts a prepared package only" {
  local dir="$BATS_TEST_TMPDIR/data/handoff"
  # Pull requests can commit handoff/, which publish never reads
  mkdir -p "$BATS_TEST_TMPDIR/ws/handoff/prepared/foo"
  echo pkgbuild >"$BATS_TEST_TMPDIR/ws/handoff/prepared/foo/PKGBUILD"
  run run_find_packages_step
  [ "$status" -eq 0 ]
  [ "$output" = "packages=false" ]
  mkdir -p "$dir/status" "$dir/prepared"
  echo "update_failed: bad checksum" >"$dir/status/foo"
  echo stray >"$dir/prepared/notes.txt"
  run run_find_packages_step
  [ "$status" -eq 0 ]
  [ "$output" = "packages=false" ]
  mkdir "$dir/prepared/foo"
  echo pkgbuild >"$dir/prepared/foo/PKGBUILD"
  run run_find_packages_step
  [ "$status" -eq 0 ]
  [ "$output" = "packages=true" ]
}

# Writes the step Close files to builder to $BATS_TEST_TMPDIR/step.sh with the mounts of the runner
# it closes under $BATS_TEST_TMPDIR/mnt, so a run in CI changes no mount of its own job
close_files_step() {
  local mnt="$BATS_TEST_TMPDIR/mnt"
  action_run add-builder "Close files to builder" |
    sed -e "s|for dir in /github/home /github/workflow;|for dir in $mnt/home $mnt/workflow;|" \
      -e "s|for dir in /__t /github/home /github/workflow \"\$RUNNER_TEMP\";|for dir in $mnt/t $mnt/home $mnt/workflow $mnt/temp;|" \
      >"$BATS_TEST_TMPDIR/step.sh"
  grep -qF "for dir in $mnt/home $mnt/workflow;" "$BATS_TEST_TMPDIR/step.sh"
  grep -qF "for dir in $mnt/t $mnt/home $mnt/workflow $mnt/temp;" "$BATS_TEST_TMPDIR/step.sh"
}

# PKGBUILD code of prepare runs as builder, which needs aurtomator/ alone
@test "check-updates: Close files to builder leaves rights to others on aurtomator/ alone" {
  local ws="$BATS_TEST_TMPDIR/ws" data="$BATS_TEST_TMPDIR/data" outside="$BATS_TEST_TMPDIR/outside"
  mkdir -p "$ws/packages" "$ws/.git" "$ws/aurtomator/scripts"
  echo "name: foo" >"$ws/packages/foo.yml"
  echo readme >"$ws/README.md"
  echo code >"$ws/aurtomator/scripts/check-all.sh"
  echo outside >"$outside"
  ln -s "$outside" "$ws/link"
  chmod 0755 "$ws" "$ws/packages" "$ws/.git" "$ws/aurtomator" "$ws/aurtomator/scripts" "$ws/aurtomator/scripts/check-all.sh"
  chmod 0644 "$ws/packages/foo.yml" "$ws/README.md" "$outside"
  close_files_step
  run env -C "$ws" DATA="$data" sh -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  run stat -c '%n %a' "$ws" "$data" "$ws/packages" "$ws/packages/foo.yml" "$ws/README.md" "$ws/.git" \
    "$ws/aurtomator" "$ws/aurtomator/scripts" "$ws/aurtomator/scripts/check-all.sh" "$outside"
  [ "$output" = "$(printf '%s\n' "$ws 711" "$data 700" "$ws/packages 700" "$ws/packages/foo.yml 600" \
    "$ws/README.md 600" "$ws/.git 700" "$ws/aurtomator 755" "$ws/aurtomator/scripts 755" \
    "$ws/aurtomator/scripts/check-all.sh 755" "$outside 644")" ]
}

# The tool cache, the home of the steps and the event files are mounts of the runner
@test "check-updates: Close files to builder takes write access of group and others from the runner mounts" {
  local ws="$BATS_TEST_TMPDIR/ws" mnt="$BATS_TEST_TMPDIR/mnt" outside="$BATS_TEST_TMPDIR/outside"
  mkdir -p "$ws" "$mnt/t/node/bin" "$mnt/home" "$mnt/workflow"
  echo tool >"$mnt/t/node/bin/node"
  echo event >"$mnt/workflow/event.json"
  echo outside >"$outside"
  ln -s "$outside" "$mnt/home/link"
  chmod 0777 "$mnt/t" "$mnt/t/node" "$mnt/home" "$mnt/workflow"
  chmod 0775 "$mnt/t/node/bin"
  chmod 0666 "$mnt/t/node/bin/node" "$mnt/workflow/event.json" "$outside"
  close_files_step
  run env -C "$ws" DATA="$BATS_TEST_TMPDIR/data" sh -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  run stat -c '%n %a' "$mnt/t" "$mnt/t/node" "$mnt/t/node/bin" "$mnt/t/node/bin/node" "$mnt/home" \
    "$mnt/workflow" "$mnt/workflow/event.json" "$outside"
  # The step closes the tool cache as a whole and walks none of its files, as the walk took seconds
  [ "$output" = "$(printf '%s\n' "$mnt/t 700" "$mnt/t/node 777" "$mnt/t/node/bin 775" "$mnt/t/node/bin/node 666" \
    "$mnt/home 700" "$mnt/workflow 700" "$mnt/workflow/event.json 644" "$outside 666")" ]
}

# The tool cache, the event of the run, the home of the steps, and the step scripts and file commands
# in RUNNER_TEMP stay with root, which still reads and writes them
@test "check-updates: Close files to builder takes every right of group and others from the tool cache, event, home and temp" {
  local ws="$BATS_TEST_TMPDIR/ws" mnt="$BATS_TEST_TMPDIR/mnt"
  mkdir -p "$ws" "$mnt/t/node" "$mnt/home" "$mnt/workflow" "$mnt/temp/_runner_file_commands"
  echo event >"$mnt/workflow/event.json"
  echo "set -e" >"$mnt/temp/step.sh"
  chmod 0755 "$mnt/t" "$mnt/t/node" "$mnt/home" "$mnt/workflow" "$mnt/temp" "$mnt/temp/_runner_file_commands"
  chmod 0644 "$mnt/workflow/event.json" "$mnt/temp/step.sh"
  close_files_step
  run env -C "$ws" DATA="$BATS_TEST_TMPDIR/data" RUNNER_TEMP="$mnt/temp" sh -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  run stat -c '%n %a' "$mnt/t" "$mnt/t/node" "$mnt/home" "$mnt/workflow" "$mnt/temp" "$mnt/temp/_runner_file_commands" \
    "$mnt/temp/step.sh"
  [ "$output" = "$(printf '%s\n' "$mnt/t 700" "$mnt/t/node 755" "$mnt/home 700" "$mnt/workflow 700" "$mnt/temp 700" \
    "$mnt/temp/_runner_file_commands 755" "$mnt/temp/step.sh 644")" ]
}

# Without the databases the rules run on, so a failed sync warns and fails no job
@test "check-updates: rules warns when pacman -Fy fails, and goes on" {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin"
  printf '#!/bin/sh
echo "$*" >>"%s"
exit "${PACMAN_RC:-0}"
' "$BATS_TEST_TMPDIR/pacman.log" >"$bin/pacman"
  chmod +x "$bin/pacman"
  step_run rules "Sync the files databases" >"$BATS_TEST_TMPDIR/step.sh"
  run env PATH="$bin:$PATH" sh -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$BATS_TEST_TMPDIR/pacman.log")" = "-Fy --noconfirm" ]
  run env PATH="$bin:$PATH" PACMAN_RC=1 sh -e "$BATS_TEST_TMPDIR/step.sh"
  [ "$status" -eq 0 ]
  [ "$output" = "::warning::'pacman -Fy' failed, so the 'requires' rules run without the files databases of the repositories" ]
}

@test "check-updates: each job with a checkout closes its files before downloads and builder" {
  local job at key
  for job in check rules verify publish; do
    echo "$job"
    at=$(step_index "$job" "Add builder")
    [ "$at" -eq $(($(step_index "$job" "Checkout aurtomator") + 1)) ]
    run yq ".jobs.$job.steps | to_entries[] | select(.value.uses // \"\" | test(\"^actions/download-artifact@|run-as-builder\$\")) | .key" "$CHECK_UPDATES"
    [ "${#lines[@]}" -gt 0 ]
    for key in "${lines[@]}"; do
      [ "$key" -gt "$at" ]
    done
  done
  run yq '[.jobs.issues.steps[] | select(.name == "Add builder")] | length' "$CHECK_UPDATES"
  [ "$output" = "0" ]
}

# Pull requests can commit any directory into the checkout, and the jobs that check it out
# read and write the files of the run under /data alone, prepare on the runner VM under the runner temp
@test "check-updates: the jobs with a checkout keep the files of the run in /data or the runner temp" {
  run yq '[(.jobs.check, .jobs.rules, .jobs.verify, .jobs.publish) | .steps[] |
    select(.uses // "" | test("^actions/(up|down)load-artifact@")) | .with.path] |
    (length | tostring) + " " + (map(test("^/data/[a-z-]+/?$")) | all | tostring)' "$CHECK_UPDATES"
  [ "$output" = "11 true" ]
  run yq '([.jobs.prepare.steps[] | select(.uses // "" | test("^actions/(up|down)load-artifact@")) | .with.path] +
    [.jobs.prepare.steps[] | (.env.STATUSES, .env.DATA) | select(.)]) |
    (length | tostring) + " " + (map(test("^\\$\\{\\{ runner.temp \\}\\}/[a-z/-]+$")) | all | tostring)' "$CHECK_UPDATES"
  [ "$output" = "5 true" ]
  run yq '[.jobs[].steps[] | select(.uses // "" | test("run-as-builder$")) | .with | (.statuses, .handoff) | select(.)] |
    sort | unique | join(",")' "$CHECK_UPDATES"
  [ "$output" = "/data/handoff,/data/status" ]
  run yq '[.jobs | del(.prepare) | .[].steps[] | select(.env.DATA) | .env.DATA] | unique | join(",")' "$CHECK_UPDATES"
  [ "$output" = "/data" ]
}

@test "check-updates: prepare and verify upload the hidden .SRCINFO of the handoffs" {
  run yq -o=json -I=0 '[.jobs[].steps[] | select(.uses // "" | test("^actions/upload-artifact@")) |
    select(.with.name | test("^(handoff-|verified$)")) | .with["include-hidden-files"]]' "$CHECK_UPDATES"
  [ "$output" = '[true,true]' ]
}

@test "check-updates: the uploads of prepare, rules, verify and publish fail without a file" {
  run yq '[(.jobs.prepare, .jobs.rules, .jobs.verify, .jobs.publish) | .steps[] |
    select(.uses // "" | test("^actions/upload-artifact@")) | .with["if-no-files-found"]] |
    (length | tostring) + " " + (unique | join(","))' "$CHECK_UPDATES"
  [ "$output" = "4 error" ]
}

@test "check-updates: verify and publish merge the artifacts of all attempts into one directory" {
  run yq -o=json -I=0 '[.jobs[].steps[] | select(.uses // "" | test("^actions/download-artifact@")) | select(.with.pattern) |
    .with["merge-multiple"]]' "$CHECK_UPDATES"
  [ "$output" = '[true,true]' ]
}

# Runs Setup GPG with GPG_SIGNING_KEY=$1, with /run/aurtomator and the keyring of builder in KEYS_DIR;
# gpg of a test user gives ~/.gnupg the socket of the user's own agent, so the keyring stays out of it
run_setup_gpg_step() {
  local step="$BATS_TEST_TMPDIR/step.sh" block keys gnupg
  [[ -n "${KEYS_DIR:-}" ]] || make_keys_dir
  stop_gpg_agents
  rm -rf -- "${KEYS_DIR:?}/run" "$KEYS_DIR/gnupg" "$KEYS_DIR/home/.gitconfig"
  block=$(step_run publish "Setup GPG")
  keys=$(sed -n 's/^ *KEYS="\(.*\)"$/\1/p' <<<"$block")
  gnupg=$(sed -n 's/^ *BUILDER_GNUPG="\(.*\)"$/\1/p' <<<"$block")
  [ "$keys $gnupg" = "/run/aurtomator /home/builder/.gnupg" ]
  block=${block//"$keys"/"$KEYS_DIR/run"}
  printf '%s\n' "${block//"$gnupg"/"$KEYS_DIR/gnupg"}" >"$step"
  : >"$BATS_TEST_TMPDIR/env"
  : >"$BATS_TEST_TMPDIR/gpg-output"
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE -u XDG_CONFIG_HOME -u GIT_CONFIG_GLOBAL -u GNUPGHOME \
    PATH="$KEYS_DIR/bin:$PATH" HOME="$BATS_TEST_TMPDIR" GITHUB_ENV="$BATS_TEST_TMPDIR/env" \
    GITHUB_OUTPUT="$BATS_TEST_TMPDIR/gpg-output" GPG_SIGNING_KEY="$1" SIGNER_ID="${SIGNER_ID-4711}" sh -e "$step"
}

# Prints the armored secret subkeys of a new key $1 whose signing subkey expires after $2, made at
# the time $3 of --faked-system-time, or at the time of the call without $3; the primary key
# expires after $4, or never without $4, and has the usage $5, or cert without $5
make_gpg_subkey() {
  local dir="$BATS_TEST_TMPDIR/keys-$1" fpr faked=() rc=0
  mkdir -m 0700 "$dir"
  [[ -z "${3:-}" ]] || faked=(--faked-system-time "$3")
  GNUPGHOME="$dir" gpg --batch --pinentry-mode loopback --passphrase '' "${faked[@]}" \
    --quick-gen-key "Lab <lab@example.invalid>" ed25519 "${5:-cert}" "${4:-never}" >/dev/null 2>&1 || rc=$?
  fpr=$(GNUPGHOME="$dir" gpg --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
  GNUPGHOME="$dir" gpg --batch --pinentry-mode loopback --passphrase '' "${faked[@]}" \
    --quick-add-key "$fpr" ed25519 sign "$2" >/dev/null 2>&1 || rc=$?
  GNUPGHOME="$dir" gpg --batch --armor --export-secret-subkeys || rc=$?
  end_gpg_agent "$dir"
  return "$rc"
}

# Prints the armored key of a new key $1: secret, public or protected; it expires after $2, or never without $2
make_gpg_key() {
  local dir="$BATS_TEST_TMPDIR/keys-$1" pass=() rc=0
  mkdir -m 0700 "$dir"
  [[ "$1" != protected ]] || pass=(--passphrase secret)
  GNUPGHOME="$dir" gpg --batch --pinentry-mode loopback --passphrase "${pass[1]:-}" \
    --quick-gen-key "Lab <lab@example.invalid>" ed25519 sign "${2:-never}" >/dev/null 2>&1 || rc=$?
  if [[ "$1" == public ]]; then
    GNUPGHOME="$dir" gpg --batch --armor --export || rc=$?
  else
    GNUPGHOME="$dir" gpg --batch --pinentry-mode loopback --passphrase "${pass[1]:-}" --armor --export-secret-keys || rc=$?
  fi
  end_gpg_agent "$dir"
  return "$rc"
}

# Runs the step of image that exports the public part of GPG_SIGNING_KEY=$1, with RUNNER_TEMP in
# $BATS_TEST_TMPDIR/runner; runner VMs run steps as bash -e
run_export_key_step() {
  local temp="$BATS_TEST_TMPDIR/runner"
  rm -rf -- "$temp"
  mkdir "$temp"
  step_run image "Export the public key" >"$BATS_TEST_TMPDIR/step.sh"
  : >"$BATS_TEST_TMPDIR/key-output"
  run env -u GNUPGHOME HOME="$BATS_TEST_TMPDIR" RUNNER_TEMP="$temp" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/key-output" \
    GPG_SIGNING_KEY="$1" bash -e "$BATS_TEST_TMPDIR/step.sh"
  [[ ! -d "$temp/ring" ]] || end_gpg_agent "$temp/ring"
}

# Prints the records of the keys in file $1, one of pub, sec, sub and ssb a line
key_records() {
  local dir="$BATS_TEST_TMPDIR/records"
  (umask 077 && mkdir -p "$dir")
  gpg --homedir "$dir" --batch --with-colons --import-options show-only --import "$1" 2>/dev/null |
    awk -F: '$1 ~ /^(pub|sec|sub|ssb)$/ { print $1, $5 }'
  end_gpg_agent "$dir"
}

@test "check-updates: the image job exports the public part of the signing key and keeps no secret key" {
  local kind key temp="$BATS_TEST_TMPDIR/runner" want
  for kind in secret subkey; do
    echo "$kind"
    if [[ "$kind" == secret ]]; then key=$(make_gpg_key secret); else key=$(make_gpg_subkey subkey 1y); fi
    printf '%s\n' "$key" >"$BATS_TEST_TMPDIR/key.asc"
    want=$(key_records "$BATS_TEST_TMPDIR/key.asc" | sed 's/^sec/pub/; s/^ssb/sub/')
    [ -n "$want" ]
    run_export_key_step "$key"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(<"$BATS_TEST_TMPDIR/key-output")" = "key=true" ]
    [ "$(ls "$temp/signer")" = signer.asc ]
    [ "$(key_records "$temp/signer/signer.asc")" = "$want" ]
    [ -z "$(find "$temp" -path '*private-keys*' -type f)" ]
  done
}

# Setup GPG of publish names the fault of the secret
@test "check-updates: the image job hands over no key for a secret without a secret key" {
  local kind key
  for kind in none junk public; do
    echo "$kind"
    case "$kind" in
      none) key="" ;;
      junk) key=junk ;;
      public) key=$(make_gpg_key public) ;;
    esac
    run_export_key_step "$key"
    [ "$status" -eq 0 ]
    [ ! -s "$BATS_TEST_TMPDIR/key-output" ]
  done
}

@test "check-updates: verify gives builder the public key of the AUR pushes alone" {
  local block data="$BATS_TEST_TMPDIR/data" step="$BATS_TEST_TMPDIR/import.sh" fpr
  run_export_key_step "$(make_gpg_key secret)"
  [ "$status" -eq 0 ]
  mkdir -p "$data"
  cp -R "$BATS_TEST_TMPDIR/runner/signer" "$data/signer"
  [ "$(yq '.jobs.verify.steps[] | select(.name == "Download the public key") | .with.path' "$CHECK_UPDATES")" = \
    "$(yq '.jobs.verify.steps[] | select(.name == "Import the public key") | .env.DATA' "$CHECK_UPDATES")/signer" ]
  make_keys_dir
  block=$(step_run verify "Import the public key")
  [[ "$block" == *'"/home/builder/.gnupg"'* ]]
  printf '%s\n' "${block//"/home/builder/.gnupg"/"$KEYS_DIR/gnupg"}" >"$step"
  : >"$BATS_TEST_TMPDIR/env"
  run env -u GNUPGHOME PATH="$KEYS_DIR/bin:$PATH" DATA="$data" GITHUB_ENV="$BATS_TEST_TMPDIR/env" sh -e "$step"
  [ "$status" -eq 0 ]
  fpr=$(as_builder gpg --homedir "$KEYS_DIR/gnupg" --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
  [[ "$fpr" =~ ^[0-9A-F]{40}$ ]]
  [ "$(<"$BATS_TEST_TMPDIR/env")" = "GPG_KEY_ID=$fpr" ]
  [ -z "$(find "$KEYS_DIR/gnupg" -path '*private-keys*' -type f)" ]
}

@test "check-updates: Setup GPG takes the ID of a secret key that signs" {
  local key
  key=$(make_gpg_key secret)
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  [[ "$(<"$BATS_TEST_TMPDIR/env")" =~ ^GPG_KEY_ID=[0-9A-F]{16}$ ]]
  [ "$(as_builder git config --global user.signingkey)" = "$(cut -d= -f2 "$BATS_TEST_TMPDIR/env")" ]
}

# Without a signing key, verify tells the own AUR commits by the author that publish gives them
@test "check-updates: verify and publish get the same AUR author" {
  local key author
  for key in GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL; do
    author=$(KEY="$key" yq '.jobs.publish.steps[] | select(.name == "Publish updates") | .env[strenv(KEY)]' "$CHECK_UPDATES")
    [[ "$author" == *secrets.AUR_GIT_* ]]
    [ "$(KEY="$key" yq '.jobs.verify.steps[] | select(.name == "Verify checksums") | .env[strenv(KEY)]' "$CHECK_UPDATES")" = "$author" ]
  done
}

# verify tells the own AUR commits by their author alone without the public key
@test "check-updates: Setup GPG fails for a key that signs when the image job exported no public key" {
  [ "$(yq '.jobs.publish.steps[] | select(.name == "Setup GPG") | .env.SIGNER_ID' "$CHECK_UPDATES")" = \
    '${{ needs.image.outputs.signer-id }}' ]
  SIGNER_ID="" run_setup_gpg_step "$(make_gpg_key secret)"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"'image'"* ]]
  [ ! -s "$BATS_TEST_TMPDIR/env" ]
  SIGNER_ID="" run_setup_gpg_step ""
  [ "$status" -eq 0 ]
}

@test "check-updates: Setup GPG keeps the secret key in the keyring of root" {
  local key id
  key=$(make_gpg_key secret)
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  id=$(cut -d= -f2 "$BATS_TEST_TMPDIR/env")
  run gpg --homedir "$KEYS_DIR/run/gnupg" --batch --with-colons --list-secret-keys "$id"
  [ "$status" -eq 0 ]
  [ "$(awk -F: '$1 == "sec" { print $5 }' <<<"$output")" = "$id" ]
  run as_builder gpg --homedir "$KEYS_DIR/gnupg" --batch --with-colons --list-keys "$id"
  [ "$status" -eq 0 ]
  [ "$(awk -F: '$1 == "pub" { print $5 }' <<<"$output")" = "$id" ]
  [ -z "$(ls -A "$KEYS_DIR/gnupg/private-keys-v1.d" 2>/dev/null)" ]
}

@test "check-updates: Setup GPG lets builder sign through the extra socket" {
  local key id
  key=$(make_gpg_key secret)
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  id=$(cut -d= -f2 "$BATS_TEST_TMPDIR/env")
  as_builder gpg --homedir "$KEYS_DIR/gnupg" --batch --local-user "$id" --sign <<<x >"$BATS_TEST_TMPDIR/signed" \
    2>"$BATS_TEST_TMPDIR/sign-err"
  [ ! -s "$BATS_TEST_TMPDIR/sign-err" ]
  run gpg --homedir "$KEYS_DIR/run/gnupg" --batch --status-fd 1 --verify <"$BATS_TEST_TMPDIR/signed"
  [ "$status" -eq 0 ]
  [[ "$output" == *"[GNUPG:] GOODSIG $id "* ]]
}

@test "check-updates: Setup GPG gives builder no way to export the key" {
  local key opt rc
  key=$(make_gpg_key secret)
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  for opt in --export-secret-keys --export-secret-subkeys; do
    echo "$opt"
    rc=0
    as_builder gpg --homedir "$KEYS_DIR/gnupg" --batch "$opt" >"$BATS_TEST_TMPDIR/exported" \
      2>"$BATS_TEST_TMPDIR/export-err" || rc=$?
    [ "$rc" -ne 0 ]
    [ ! -s "$BATS_TEST_TMPDIR/exported" ]
    grep -q Forbidden "$BATS_TEST_TMPDIR/export-err"
  done
}

@test "check-updates: Setup GPG fails when builder can export the key" {
  local key
  key=$(make_gpg_key secret)
  make_keys_dir
  printf '%s\n' '#!/bin/sh' 'for arg; do [ "$arg" != --export-secret-subkeys ] || { echo secret; exit 0; }; done' \
    'exec /usr/bin/gpg "$@"' >"$KEYS_DIR/bin/gpg"
  chmod 0755 "$KEYS_DIR/bin/gpg"
  run_setup_gpg_step "$key"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'builder' can export the GPG key" ]]
  [ ! -s "$BATS_TEST_TMPDIR/env" ]
}

# Mode 0000 closes a socket to its owner too, so builder cannot connect as nobody or as the
# test user
@test "check-updates: Setup GPG fails when builder cannot sign through the socket" {
  local key
  key=$(make_gpg_key secret)
  make_keys_dir
  printf '%s\n' '#!/bin/sh' '[ "$1" != 0660 ] || set -- 0000 "$2"' 'exec /usr/bin/chmod "$@"' >"$KEYS_DIR/bin/chmod"
  chmod 0755 "$KEYS_DIR/bin/chmod"
  run_setup_gpg_step "$key"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'builder' cannot sign through $KEYS_DIR/run/S.gpg-agent.extra" ]]
  [ ! -s "$BATS_TEST_TMPDIR/env" ]
}

# Public key blocks import with no secret key, and git would then sign nothing
@test "check-updates: Setup GPG fails on a secret with no key that can sign" {
  local kind key
  for kind in public protected junk; do
    echo "$kind"
    key=junk
    [[ "$kind" == junk ]] || key=$(make_gpg_key "$kind")
    run_setup_gpg_step "$key"
    [ "$status" -eq 1 ]
    if [[ "$kind" == junk ]]; then
      [[ "$output" == *"::error::'GPG_SIGNING_KEY' is damaged or incomplete"* ]]
    else
      [[ "$output" == *"::error::'GPG_SIGNING_KEY' holds no secret key that can sign"* ]]
    fi
    [ ! -s "$BATS_TEST_TMPDIR/env" ]
  done
}

# Without the blank line after BEGIN, gpg reads the first line of the key data as an armor header
# and quotes that whole line in its error
@test "check-updates: Setup GPG prints no key data of a secret without the blank line of its armor" {
  local key body
  key=$(make_gpg_subkey one 1y)
  body=$(sed '/^-----/d; /^$/d' <<<"$key")
  body=${body//$'\n'/}
  [ "${#body}" -gt 200 ]
  run_setup_gpg_step "-----BEGIN PGP PRIVATE KEY BLOCK-----"$'\n'"$body"$'\n'"-----END PGP PRIVATE KEY BLOCK-----"
  [ "$status" -eq 1 ]
  [[ "$output" != *"${body:0:40}"* ]]
  [[ "$output" == *"::error::'GPG_SIGNING_KEY' is damaged or incomplete"* ]]
}

# The stand-in kills the agent once gpg holds a connection to it; getinfo connections counts
# its own connection too, and each wait ends with 97 after 10 s
@test "check-updates: Setup GPG reports a sign error when the agent dies during the sign of a usable key" {
  local key
  key=$(make_gpg_key secret)
  make_keys_dir
  cat >"$KEYS_DIR/bin/gpg" <<'EOF'
#!/usr/bin/env bash
[[ " $* " == *" --status-fd 3 "*" --sign "* ]] || exec /usr/bin/gpg "$@"
agent() {
  gpg-connect-agent --no-autostart "getinfo $1" /bye 2>/dev/null | sed -n 's/^D //p'
}
cat >/dev/null
mkfifo "$GNUPGHOME/../sign-input"
/usr/bin/gpg "$@" <"$GNUPGHOME/../sign-input" &
exec 5>"$GNUPGHOME/../sign-input"
printf 'aurtomator\n' >&5
end=$((SECONDS + 10))
until pid=$(agent pid) && [[ -n "$pid" ]]; do
  ((SECONDS < end)) || exit 97
  sleep 0.1
done
until count=$(agent connections) && ((count >= 2)); do
  ((SECONDS < end)) || exit 97
  sleep 0.1
done
kill -KILL "$pid"
end=$((SECONDS + 10))
while left=$(agent pid) && [[ -n "$left" ]]; do
  ((SECONDS < end)) || exit 97
  sleep 0.1
done
echo "$pid" >"$KILLED_PID"
exec 5>&-
wait "$!"
EOF
  chmod 0755 "$KEYS_DIR/bin/gpg"
  export KILLED_PID="$BATS_TEST_TMPDIR/killed-pid"
  run_setup_gpg_step "$key"
  [ "$status" -eq 1 ]
  [[ "$output" == *"signing failed: Broken pipe"* ]]
  [[ "$output" != *"holds no secret key that can sign"* ]]
  [[ "$output" == *"::error::"* ]]
  [ -s "$KILLED_PID" ]
  [ ! -s "$BATS_TEST_TMPDIR/env" ]
}

# gpg can add the symbol of an error to its code, and code 85 alone names the passphrase
@test "check-updates: Setup GPG reads the sign error code with its symbol suffix" {
  local key
  key=$(make_gpg_key secret)
  make_keys_dir
  cat >"$KEYS_DIR/bin/gpg" <<'EOF'
#!/usr/bin/env bash
[[ " $* " == *" --status-fd 3 "*" --sign "* ]] || exec /usr/bin/gpg "$@"
cat >/dev/null
echo "[GNUPG:] FAILURE sign $SIGN_CODE" >&3
exit 2
EOF
  chmod 0755 "$KEYS_DIR/bin/gpg"
  export SIGN_CODE=33587309_EPIPE
  run_setup_gpg_step "$key"
  [ "$status" -eq 1 ]
  [[ "$output" != *"holds no secret key that can sign"* ]]
  [[ "$output" == *"::error::"* ]]
  export SIGN_CODE=67108949_NO_PIN_ENTRY
  run_setup_gpg_step "$key"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'GPG_SIGNING_KEY' holds no secret key that can sign"* ]]
}

# The step takes digits with other text right after them as no code, and a leading 0 as decimal
@test "check-updates: Setup GPG reads the sign error code in decimal up to its end" {
  local key
  key=$(make_gpg_key secret)
  make_keys_dir
  cat >"$KEYS_DIR/bin/gpg" <<'EOF'
#!/usr/bin/env bash
[[ " $* " == *" --status-fd 3 "*" --sign "* ]] || exec /usr/bin/gpg "$@"
cat >/dev/null
echo "[GNUPG:] FAILURE sign $SIGN_CODE" >&3
exit 2
EOF
  chmod 0755 "$KEYS_DIR/bin/gpg"
  export SIGN_CODE=33587309x
  run_setup_gpg_step "$key"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'GPG_SIGNING_KEY' holds no secret key that can sign"* ]]
  # 125 in decimal, 85 in octal
  export SIGN_CODE=0125
  run_setup_gpg_step "$key"
  [ "$status" -eq 1 ]
  [[ "$output" != *"holds no secret key that can sign"* ]]
  [[ "$output" == *"::error::"* ]]
}

# A key on a card lists the serial number of the card in field 15
@test "check-updates: Setup GPG takes a key on a card that fails to sign as one that cannot sign" {
  local key
  key=$(make_gpg_key secret)
  make_keys_dir
  cat >"$KEYS_DIR/bin/gpg" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == "--batch --with-colons --list-secret-keys" ]]; then
  /usr/bin/gpg "$@" | awk -F: -v OFS=: '$1 == "sec" || $1 == "ssb" { $15 = "D2760001240102010006000000000000" } { print }'
  exit
fi
[[ " $* " == *" --status-fd 3 "*" --sign "* ]] || exec /usr/bin/gpg "$@"
cat >/dev/null
echo "[GNUPG:] FAILURE sign 33587309" >&3
exit 2
EOF
  chmod 0755 "$KEYS_DIR/bin/gpg"
  run_setup_gpg_step "$key"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'GPG_SIGNING_KEY' holds no secret key that can sign"* ]]
}

# GPG_KEY_ID goes to GITHUB_ENV, where a value of another form could set other variables
@test "check-updates: Setup GPG takes a key ID of 16 hex digits alone" {
  local id bin
  make_keys_dir
  bin="$KEYS_DIR/bin"
  cat >"$bin/gpg" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == "--batch --with-colons --list-secret-keys" ]]; then
  printf 'sec:u:255:22:%s:1700000000::::::scESC:::+:::23::0:\n' "$FAKE_ID"
else
  cat >/dev/null
fi
EOF
  chmod +x "$bin/gpg"
  for id in ABCD 0123456789abcdef 0123456789ABCDEF0 ''; do
    echo "$id"
    export FAKE_ID="$id"
    run_setup_gpg_step key
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::'GPG_SIGNING_KEY' holds no secret key that can sign"* ]]
    [ ! -s "$BATS_TEST_TMPDIR/env" ]
  done
  # The ID passes, and the stub starts no agent
  export FAKE_ID=0123456789ABCDEF
  run_setup_gpg_step key
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'gpg-agent' opened no socket at $KEYS_DIR/run/S.gpg-agent.extra" ]]
  [[ "$output" != *"holds no secret key"* ]]
  [ ! -s "$BATS_TEST_TMPDIR/env" ]
}

@test "check-updates: Setup GPG warns of a signing key that expires within 30 days and hands over its date" {
  local key ends
  key=$(make_gpg_subkey near 10d)
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  ends=$(gpg --homedir "$KEYS_DIR/run/gnupg" --batch --with-colons --list-secret-keys | awk -F: '$1 == "ssb" { print $7 }')
  ends=$(date -u -d "@$ends" +%F)
  [[ "$output" == *"::warning::"*"$ends"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/gpg-output")" = $'key-expires='"$ends"$'\nkey-ending=subkey' ]
}

@test "check-updates: Setup GPG hands over the end of a primary key that ends before the signing subkey" {
  local key ends
  key=$(make_gpg_subkey primary 60d "" 10d)
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  ends=$(gpg --homedir "$KEYS_DIR/run/gnupg" --batch --with-colons --list-secret-keys | awk -F: '$1 == "sec" { print $7 }')
  ends=$(date -u -d "@$ends" +%F)
  [[ "$output" == *"::warning::"*"$ends"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/gpg-output")" = $'key-expires='"$ends"$'\nkey-ending=primary' ]
}

@test "check-updates: Setup GPG hands over the end of a primary key that signs" {
  local key day
  day=$(date -u -d "+10 days" +%Y%m%d)
  key=$(make_gpg_key secret "${day}T120000")
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/gpg-output")" = $'key-expires='"$(date -u -d "$day" +%F)"$'\nkey-ending=primary' ]
}

@test "check-updates: Setup GPG hands over both keys when they end on one day" {
  local key day hours primary subkey
  day=$(date -u -d "+10 days" +%Y%m%d)
  for hours in "06 12" "12 06" "06 06"; do
    echo "$hours"
    read -r primary subkey <<<"$hours"
    key=$(make_gpg_subkey "both-$primary-$subkey" "${day}T${subkey}0000" "" "${day}T${primary}0000")
    run_setup_gpg_step "$key"
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/gpg-output")" = $'key-expires='"$(date -u -d "$day" +%F)"$'\nkey-ending=both' ]
  done
}

@test "check-updates: Setup GPG hands over the end of a key further away without a warning" {
  local key ends
  key=$(make_gpg_subkey far 60d)
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  [[ "$output" != *"::warning::"* ]]
  ends=$(gpg --homedir "$KEYS_DIR/run/gnupg" --batch --with-colons --list-secret-keys | awk -F: '$1 == "ssb" { print $7 }')
  [ "$(cat "$BATS_TEST_TMPDIR/gpg-output")" = $'key-expires='"$(date -u -d "@$ends" +%F)"$'\nkey-ending=subkey' ]
  key=$(make_gpg_key secret)
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  [[ "$output" != *"::warning::"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/gpg-output")" = "key-expires=never" ]
}

# setup.sh puts the public key with every subkey beside the secret subkey, here with an expired earlier one
@test "check-updates: Setup GPG signs with the secret subkey beside the public key of earlier subkeys" {
  local dir="$BATS_TEST_TMPDIR/keys-replaced" fpr sub ends key
  mkdir -m 0700 "$dir"
  GNUPGHOME="$dir" gpg --batch --pinentry-mode loopback --passphrase '' --faked-system-time 20200101T000000 \
    --quick-gen-key "Lab <lab@example.invalid>" ed25519 cert never >/dev/null 2>&1
  fpr=$(GNUPGHOME="$dir" gpg --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
  GNUPGHOME="$dir" gpg --batch --pinentry-mode loopback --passphrase '' --faked-system-time 20200101T000000 \
    --quick-add-key "$fpr" ed25519 sign 1d >/dev/null 2>&1
  GNUPGHOME="$dir" gpg --batch --pinentry-mode loopback --passphrase '' --quick-add-key "$fpr" ed25519 sign 60d >/dev/null 2>&1
  read -r sub ends < <(GNUPGHOME="$dir" gpg --batch --with-colons --list-keys "$fpr" |
    awk -F: '$1 == "sub" { e = $7 } $1 == "fpr" { last = $10 " " e } END { print last }')
  key=$(GNUPGHOME="$dir" gpg --batch --armor --export-secret-subkeys "$sub!" &&
    GNUPGHOME="$dir" gpg --batch --armor --export --export-options export-clean "$fpr")
  end_gpg_agent "$dir"
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  [[ "$output" != *"::warning::"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/gpg-output")" = $'key-expires='"$(date -u -d "@$ends" +%F)"$'\nkey-ending=subkey' ]
}

# gpg signs with the newest signing subkey that holds its secret, so a later public one stays unused
@test "check-updates: Setup GPG hands over the end of the secret subkey beside a newer public signing subkey" {
  local dir="$BATS_TEST_TMPDIR/keys-newer" fpr sub ends key
  mkdir -m 0700 "$dir"
  GNUPGHOME="$dir" gpg --batch --pinentry-mode loopback --passphrase '' --faked-system-time "$(($(date +%s) - 86400))" \
    --quick-gen-key "Lab <lab@example.invalid>" ed25519 cert never >/dev/null 2>&1
  fpr=$(GNUPGHOME="$dir" gpg --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
  GNUPGHOME="$dir" gpg --batch --pinentry-mode loopback --passphrase '' --faked-system-time "$(($(date +%s) - 86400))" \
    --quick-add-key "$fpr" ed25519 sign 10d >/dev/null 2>&1
  GNUPGHOME="$dir" gpg --batch --pinentry-mode loopback --passphrase '' --quick-add-key "$fpr" ed25519 sign 300d >/dev/null 2>&1
  read -r sub ends < <(GNUPGHOME="$dir" gpg --batch --with-colons --list-keys "$fpr" |
    awk -F: '$1 == "sub" { n++; e = $7 } $1 == "fpr" && n == 1 { print $10, e; exit }')
  key=$(GNUPGHOME="$dir" gpg --batch --armor --export-secret-subkeys "$sub!" &&
    GNUPGHOME="$dir" gpg --batch --armor --export --export-options export-clean "$fpr")
  end_gpg_agent "$dir"
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  ends=$(date -u -d "@$ends" +%F)
  [[ "$output" == *"::warning::"*"$ends"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/gpg-output")" = $'key-expires='"$ends"$'\nkey-ending=subkey' ]
}

# gpg --quick-gen-key makes a primary key that signs, and the secret holds it without its secret part
@test "check-updates: Setup GPG names the day an expired signing key ended" {
  local key keys usage primary
  for keys in "cert never" "sign,cert never" "cert 50y"; do
    echo "$keys"
    read -r usage primary <<<"$keys"
    key=$(make_gpg_subkey "expired-${usage/,/-}-$primary" 1d 20200101T000000 "$primary" "$usage")
    run_setup_gpg_step "$key"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::The GPG signing key "*"2020-01-02"* ]]
    [ ! -s "$BATS_TEST_TMPDIR/env" ]
    [ ! -s "$BATS_TEST_TMPDIR/gpg-output" ]
  done
}

@test "check-updates: Setup GPG names an expired primary key and its day before its subkeys" {
  local key ends subkey primary day
  for ends in "never 1d 2020-01-02" "60d 1d 2020-01-02" "1d 3d 2020-01-04"; do
    echo "$ends"
    read -r subkey primary day <<<"$ends"
    key=$(make_gpg_subkey "ended-$subkey" "$subkey" 20200101T000000 "$primary")
    run_setup_gpg_step "$key"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::The GPG primary key "*"$day"* ]]
    [ ! -s "$BATS_TEST_TMPDIR/gpg-output" ]
  done
}

@test "check-updates: Setup GPG names the first of two expired primary keys" {
  local first second
  first=$(make_gpg_subkey first never 20200101T000000 1d)
  second=$(make_gpg_subkey second never 20200101T000000 3d)
  run_setup_gpg_step "$first"$'\n'"$second"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::The GPG primary key "*" 2020-01-02"* ]]
}

@test "check-updates: Setup GPG without a key hands over none" {
  run_setup_gpg_step ""
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/gpg-output")" = "key-expires=none" ]
}

@test "check-updates: publish hands the end of the signing key to the step of the issues job" {
  run yq '.jobs.publish.outputs["key-expires"]' "$CHECK_UPDATES"
  [ "$output" = '${{ steps.gpg.outputs.key-expires }}' ]
  run yq '.jobs.publish.steps[] | select(.name == "Setup GPG") | .id' "$CHECK_UPDATES"
  [ "$output" = gpg ]
  run yq '.jobs.issues.steps[] | select(.name == "Warn of the end of the signing key") | .if' "$CHECK_UPDATES"
  [ "$output" = "always() && steps.newer.outcome == 'success' && steps.newer.outputs.newer != 'true' && needs.publish.outputs.key-expires != ''" ]
  run yq '.jobs.issues.steps[] | select(.name == "Warn of the end of the signing key") | .env.KEY_EXPIRES' "$CHECK_UPDATES"
  [ "$output" = '${{ needs.publish.outputs.key-expires }}' ]
  run yq '.jobs.publish.outputs["key-ending"]' "$CHECK_UPDATES"
  [ "$output" = '${{ steps.gpg.outputs.key-ending }}' ]
  run yq '.jobs.issues.steps[] | select(.name == "Warn of the end of the signing key") | .env.KEY_ENDING' "$CHECK_UPDATES"
  [ "$output" = '${{ needs.publish.outputs.key-ending }}' ]
}

# Runs the step Warn of the end of the signing key with KEY_EXPIRES=$1, KEY_ENDING=$2, the open
# issues of GH_OPEN and a gh that logs its calls to gh.log
run_signing_step() {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$ws" "$bin"
  ln -sfn "$BATS_TEST_DIRNAME/.." "$ws/aurtomator"
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$*" in
  "api repos/owner/fork --jq .has_issues") echo "${GH_HAS_ISSUES:-true}" ;;
  "api repos/owner/fork/issues?labels=signing-key&state=open&per_page=100 --paginate --jq "*) printf '%s\n' "${GH_OPEN:-}" ;;
  "api rate_limit "*) echo 5000 ;;
esac
EOF
  chmod +x "$bin/gh"
  step_run issues "Warn of the end of the signing key" >"$BATS_TEST_TMPDIR/step.sh"
  : >"$BATS_TEST_TMPDIR/gh.log"
  rm -f "$BATS_TEST_TMPDIR/issue-writes"
  run env -C "$ws" PATH="$bin:$PATH" GH_LOG="$BATS_TEST_TMPDIR/gh.log" GITHUB_REPOSITORY=owner/fork \
    RUNNER_TEMP="$BATS_TEST_TMPDIR" ISSUE_WRITE_PAUSE_MS=0 RUN_URL=https://example.invalid/run KEY_EXPIRES="$1" \
    KEY_ENDING="${2:-}" sh -e "$BATS_TEST_TMPDIR/step.sh"
}

@test "check-updates: the signing step opens one issue for a key that expires within 30 days" {
  local ends
  ends=$(date -u -d "+10 days" +%F)
  run_signing_step "$ends"
  [ "$status" -eq 0 ]
  grep -qxF "issue create --title ⚠️ signing key expires on $ends --label signing-key --body-file -" "$BATS_TEST_TMPDIR/gh.log"
  GH_OPEN="7 ⚠️ signing key expires on $ends" run_signing_step "$ends"
  [ "$status" -eq 0 ]
  run grep -c -e '^issue create' -e '^issue close' "$BATS_TEST_TMPDIR/gh.log"
  [ "$output" = 0 ]
}

@test "check-updates: the signing step closes the issue of another date" {
  local value near later
  near=$(date -u -d "+10 days" +%F)
  later=$(date -u -d "+20 days" +%F)
  for value in "$(date -u -d "+90 days" +%F)" never none; do
    echo "$value"
    GH_OPEN="7 ⚠️ signing key expires on $near" run_signing_step "$value"
    [ "$status" -eq 0 ]
    grep -q '^issue close 7 --comment ' "$BATS_TEST_TMPDIR/gh.log"
    run grep -c '^issue create' "$BATS_TEST_TMPDIR/gh.log"
    [ "$output" = 0 ]
  done
  GH_OPEN="7 ⚠️ signing key expires on $near" run_signing_step "$later"
  [ "$status" -eq 0 ]
  grep -q '^issue close 7 --comment ' "$BATS_TEST_TMPDIR/gh.log"
  grep -qxF "issue create --title ⚠️ signing key expires on $later --label signing-key --body-file -" "$BATS_TEST_TMPDIR/gh.log"
}

@test "check-updates: writes of the signing step past the limits of GitHub fail no step" {
  ISSUE_WRITE_MAX=0 GH_OPEN="7 ⚠️ signing key expires on $(date -u -d "+10 days" +%F)" run_signing_step "$(date -u -d "+20 days" +%F)"
  [ "$status" -eq 0 ]
  run grep -c '^issue ' "$BATS_TEST_TMPDIR/gh.log"
  [ "$output" = 0 ]
}

@test "check-updates: the signing step writes nothing without Issues or a date" {
  GH_HAS_ISSUES=false run_signing_step "$(date -u -d "+10 days" +%F)"
  [ "$status" -eq 0 ]
  run grep -c '^issue ' "$BATS_TEST_TMPDIR/gh.log"
  [ "$output" = 0 ]
  run_signing_step 2026-13-01
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"* ]]
  [ ! -s "$BATS_TEST_TMPDIR/gh.log" ]
}

# Runs Stop the key agents with AGENT_PID=$1, /run/aurtomator in KEYS_DIR and a wait of $2
# seconds, 10 by default
run_stop_agents_step() {
  local block tries="{1..${2:-10}}"
  [[ -n "${KEYS_DIR:-}" ]] || make_keys_dir
  block=$(step_run publish "Stop the key agents")
  [[ "$block" == *'KEYS="/run/aurtomator"'* && "$block" == *'{1..10}'* ]]
  block=${block//'KEYS="/run/aurtomator"'/"KEYS=\"$KEYS_DIR/run\""}
  printf '%s\n' "${block//'{1..10}'/"$tries"}" >"$BATS_TEST_TMPDIR/step.sh"
  run env PATH="$KEYS_DIR/bin:$PATH" AGENT_PID="$1" sh -e "$BATS_TEST_TMPDIR/step.sh"
}

@test "check-updates: Stop the key agents ends both agents" {
  local key pid
  key=$(make_gpg_key secret)
  run_setup_ssh_step
  [ "$status" -eq 0 ]
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  pid=$(sed -n 's/^agent-pid=//p' "$BATS_TEST_TMPDIR/output")
  [[ "$(ps -o stat= -p "$pid")" == [^Z]* ]]
  pgrep -f -- "--homedir $KEYS_DIR/run/gnupg" >/dev/null
  run_stop_agents_step "$pid"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$(ps -o stat= -p "$pid")" =~ ^(Z.*)?$ ]]
  run pgrep -f -- "--homedir $KEYS_DIR/run/gnupg"
  [ "$status" -eq 1 ]
  [ ! -e "$KEYS_DIR/run/S.gpg-agent.extra" ]
  [ ! -e "$KEYS_DIR/home/.ssh/agent.sock" ]
}

# Runs that push nothing set up no agent
@test "check-updates: Stop the key agents does nothing without agents" {
  run_stop_agents_step ""
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "check-updates: Stop the key agents fails while an agent lives" {
  local key pid
  # A process that ignores SIGTERM stands for ssh-agent
  pid=$(
    trap '' TERM
    sleep 30 >/dev/null 2>&1 3>&- &
    echo "$!"
  )
  run_stop_agents_step "$pid" 2
  kill -HUP "$pid"
  [ "$status" -eq 1 ]
  [ "$output" = "::error::A key agent of 'publish' is still running" ]
  # gpgconf that ends no agent leaves gpg-agent of root running
  key=$(make_gpg_key secret)
  run_setup_gpg_step "$key"
  [ "$status" -eq 0 ]
  printf '%s\n' '#!/bin/sh' 'exit 0' >"$KEYS_DIR/bin/gpgconf"
  chmod 0755 "$KEYS_DIR/bin/gpgconf"
  run_stop_agents_step "" 2
  [ "$status" -eq 1 ]
  [ "$output" = "::error::A key agent of 'publish' is still running" ]
}

# Branch names can hold # and %, which a URL path reads as a fragment and an escape
@test "check-updates: the commit step escapes the branch in the paths of the API" {
  make_commit_repo README.md="new table"
  COMMIT_BRANCH='fix/a#b%cü' GH_REF='fix/a%23b%25c%C3%BC' run_commit_step
  [ "$status" -eq 0 ]
  grep -qxF "api repos/owner/fork/git/ref/heads/fix/a%23b%25c%C3%BC --jq .object.sha" "$GH_LOG"
  grep -qxF "api repos/owner/fork/git/refs/heads/fix/a%23b%25c%C3%BC -f sha=commit -F force=false --method PATCH" "$GH_LOG"
}

NOTIFY="$GITHUB_DIR/workflows/notify-failure.yml"

# Runs the step of notify-failure for run 7 of owner/fork; gh lists the open issues from
# $GH_TITLES and of another account from $GH_OTHER_TITLES beside a pull request with the title of the run issue, and the failed jobs from
# $GH_JOBS, and logs every call to $GH_LOG
run_notify_step() {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin"
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
cmd="$1 $2" filter=""
while (($#)); do
  [[ "$1" != --jq ]] || filter=$2
  shift
done
# gh answers with the JSON of the API and applies --jq to it
case "$cmd" in
  "api repos/owner/fork") json="{\"has_issues\": ${GH_HAS_ISSUES:-true}}" ;;
  "api repos/owner/fork/actions/runs/7/jobs?per_page=100")
    [[ -z "${GH_JOBS_FAIL:-}" ]] || exit 1
    if [[ -z "${GH_JOBS_JSON:-}" ]]; then
      echo "$GH_JOBS"
      exit 0
    fi
    json=$GH_JOBS_JSON
    ;;
  # gh issue list --label searches, and a search stops at 1000 issues
  "issue list") exit 2 ;;
  "api repos/owner/fork/issues?labels=auto-update&state=open&per_page=100")
    [[ -z "${GH_FAIL:-}" ]] || exit 1
    json=$(jq -n --arg t "${GH_TITLES:-}" --arg o "${GH_OTHER_TITLES:-}" '
      def issues($text; $login): $text | split("\n") | map(select(length > 0) | {title: ., user: {login: $login}});
      issues($o; "mallory") + issues($t; "github-actions[bot]") +
        [{title: "❌ Check AUR Package Updates failed", user: {login: "github-actions[bot]"}, pull_request: {}}]')
    ;;
  *) exit 0 ;;
esac
jq -r "$filter" <<<"$json"
EOF
  chmod +x "$bin/gh"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  : >"$GH_LOG"
  yq '.jobs.notify.steps[0].run' "$NOTIFY" >"$BATS_TEST_TMPDIR/step.sh"
  run env PATH="$bin:$PATH" GH_LOG="$GH_LOG" GH_TITLES="${GH_TITLES:-}" GH_OTHER_TITLES="${GH_OTHER_TITLES:-}" GH_FAIL="${GH_FAIL:-}" \
    GH_HAS_ISSUES="${GH_HAS_ISSUES:-}" GH_JOBS="${GH_JOBS:-}" GH_JOBS_FAIL="${GH_JOBS_FAIL:-}" GH_JOBS_JSON="${GH_JOBS_JSON:-}" \
    GH_REPO=owner/fork RUN_ID=7 \
    RUN_URL=https://example.invalid/runs/7 RUN_BRANCH="${RUN_BRANCH:-main}" bash -e "$BATS_TEST_TMPDIR/step.sh"
}

# git takes backticks in a branch name, and a mention after a backtick that
# closes the code span would render in the issue
@test "notify-failure: keeps a branch name with backticks inside its code span" {
  RUN_BRANCH='fix`@owner``' GH_JOBS=check run_notify_step
  [ "$status" -eq 0 ]
  grep -qF 'on ``` fix`@owner`` ``` failed in `check`' "$GH_LOG"
}

@test "notify-failure: bounds each call of gh by 60 s" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  write_logging_timeout "$BATS_TEST_TMPDIR/bin"
  GH_JOBS=check run_notify_step
  [ "$status" -eq 0 ]
  grep -q '^issue create ' "$GH_LOG"
  gh_bounded
}

@test "notify-failure: opens an issue that names the run and its failed jobs" {
  GH_JOBS=$'check\npublish' run_notify_step
  [ "$status" -eq 0 ]
  grep -q '^issue create --title ❌ Check AUR Package Updates failed --label auto-update --body ' "$GH_LOG"
  grep -q 'https://example.invalid/runs/7' "$GH_LOG"
  grep -qF 'failed in `check`, `publish`' "$GH_LOG"
  grep -q 'until a run succeeds, and that run closes this issue\.$' "$GH_LOG"
}

@test "notify-failure: names the jobs that failed or timed out" {
  GH_JOBS_JSON='{"jobs":[{"name":"check","conclusion":"failure"},{"name":"verify","conclusion":"timed_out"},{"name":"publish","conclusion":"skipped"},{"name":"status","conclusion":"success"}]}' run_notify_step
  [ "$status" -eq 0 ]
  grep -qF 'failed in `check`, `verify`' "$GH_LOG"
}

# GitHub gives a job stopped by timeout-minutes the conclusion `cancelled`, as one canceled by hand
@test "notify-failure: names a canceled job that ran for its timeout-minutes" {
  GH_JOBS_JSON='{"jobs":[
    {"name":"pins","conclusion":"cancelled","runner_name":"GitHub Actions 2","started_at":"2026-11-13T09:55:00Z","completed_at":"2026-11-13T09:59:10Z"},
    {"name":"check-updates / check","conclusion":"cancelled","runner_name":"GitHub Actions 3","started_at":"2026-11-13T10:00:00Z","completed_at":"2026-11-13T10:30:40Z"},
    {"name":"check-updates / prepare (1)","conclusion":"cancelled","runner_name":"GitHub Actions 4","started_at":"2026-11-13T10:00:00Z","completed_at":"2026-11-13T10:02:00Z"},
    {"name":"check-updates / status","conclusion":"cancelled","runner_name":"GitHub Actions 5","started_at":"2026-11-13T10:00:00Z","completed_at":"2026-11-13T10:19:10Z"}]}' run_notify_step
  [ "$status" -eq 0 ]
  grep -qF 'failed in `pins`, `check-updates / check`, `check-updates / status`.' "$GH_LOG"
  grep -q -- '--paginate' "$GH_LOG"
}

# GitHub can end a run with a job that never got a runner and has no conclusion; the notify job
# itself runs while it reads the list
@test "notify-failure: names a job that never left the queue" {
  GH_JOBS_JSON='{"jobs":[
    {"name":"check-updates / check","status":"completed","conclusion":"success"},
    {"name":"check-updates / status","status":"queued","conclusion":null,"runner_name":null,"started_at":"2026-11-14T10:00:00Z","completed_at":null},
    {"name":"notify / notify","status":"in_progress","conclusion":null,"runner_name":"GitHub Actions 9","started_at":"2026-11-14T10:40:00Z","completed_at":null}]}' run_notify_step
  [ "$status" -eq 0 ]
  grep -qF 'failed in `check-updates / status`.' "$GH_LOG"
}

# The AUR takes a package name that starts with @, which outside a code span mentions a user
@test "notify-failure: names a failed job of a package in a code span" {
  GH_JOBS_JSON='{"jobs":[{"name":"check-updates / rules (@owner)","conclusion":"failure"}]}' run_notify_step
  [ "$status" -eq 0 ]
  grep -qF 'failed in `check-updates / rules (@owner)`.' "$GH_LOG"
}

@test "notify-failure: opens nothing for jobs canceled before their timeout-minutes" {
  GH_JOBS_JSON='{"jobs":[{"name":"check-updates / check","conclusion":"cancelled","runner_name":"GitHub Actions 2","started_at":"2026-11-13T10:00:00Z","completed_at":"2026-11-13T10:12:00Z"}]}' run_notify_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::No job of the run failed, so the canceled run gets no issue"* ]]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

# GitHub gives a job canceled in the queue the time it was created as its start
@test "notify-failure: opens nothing for a job canceled while it waited for a runner" {
  GH_JOBS_JSON='{"jobs":[{"name":"check-updates / check","conclusion":"cancelled","runner_name":null,"created_at":"2026-11-13T10:00:00Z","started_at":"2026-11-13T10:00:00Z","completed_at":"2026-11-13T10:31:00Z"}]}' run_notify_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::No job of the run failed, so the canceled run gets no issue"* ]]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

# Jobs canceled while they waited for a runner have no start
@test "notify-failure: opens nothing for a job canceled before it started" {
  GH_JOBS_JSON='{"jobs":[{"name":"check-updates / check","conclusion":"cancelled","started_at":null,"completed_at":"2026-11-13T10:40:00Z"}]}' run_notify_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::No job of the run failed, so the canceled run gets no issue"* ]]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "notify-failure: knows the timeout-minutes of every job of check-updates.yml and of the job pins" {
  local workflow="$GITHUB_DIR/workflows/check-updates.yml" table calling="$BATS_TEST_TMPDIR/calling.yml"
  table=$(yq '.jobs.notify.steps[0].run' "$NOTIFY" | command grep -oE '\{"image": [^}]*\}')
  [ -n "$table" ]
  calling_workflow 1 >"$calling"
  [ "$(jq -cS . <<<"$table")" = "$({ yq -o=json '.jobs' "$workflow" && yq -o=json '{"pins": .jobs.pins}' "$calling"; } |
    jq -cS -s 'add | to_entries | map({(.value.name // .key | sub(" [(].*$"; "")): .value."timeout-minutes"}) | add')" ]
}

@test "notify-failure: opens the issue when the jobs cannot be listed" {
  GH_JOBS_FAIL=1 run_notify_step
  [ "$status" -eq 0 ]
  grep -q '^issue create --title ❌ Check AUR Package Updates failed ' "$GH_LOG"
  grep -q 'failed in jobs that could not be listed' "$GH_LOG"
}

@test "notify-failure: opens nothing when no job failed" {
  GH_JOBS="" run_notify_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::No job of the run failed, so the canceled run gets no issue"* ]]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "notify-failure: opens no second issue while one is open" {
  GH_JOBS=check GH_TITLES="❌ Check AUR Package Updates failed" run_notify_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"Issue already open, skipping"* ]]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "notify-failure: opens the issue while another account has one with its title" {
  GH_JOBS=check GH_OTHER_TITLES="❌ Check AUR Package Updates failed" run_notify_step
  [ "$status" -eq 0 ]
  grep -q '^issue create --title ❌ Check AUR Package Updates failed ' "$GH_LOG"
}

@test "notify-failure: gives a notice when Issues are disabled" {
  GH_HAS_ISSUES=false GH_FAIL=1 run_notify_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::Issues are disabled in owner/fork"* ]]
  run grep -c '^issue ' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "notify-failure: fails when the open issues cannot be listed" {
  GH_FAIL=1 run_notify_step
  [ "$status" -ne 0 ]
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

# === spec-watch.yml ===

SPEC_WATCH="$GITHUB_DIR/workflows/spec-watch.yml"

# Runs the step of spec-watch beside a copy of .github/spec-watch.tsv; gh answers the last commit of
# a path from $GH_SHAS, lines of path and SHA, or the SHA of the list, lists the open issues of
# $GH_OPEN, numbers split by spaces, and logs every call to $GH_LOG
run_spec_step() {
  local bin="$BATS_TEST_TMPDIR/bin" ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$bin" "$ws/.github"
  cp "$GITHUB_DIR/spec-watch.tsv" "$ws/.github/"
  cat >"$bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
cmd="$1 $2" filter=""
while (($#)); do
  [[ "$1" != --jq ]] || filter=$2
  shift
done
case "$cmd" in
  "api repos/pypa/packaging.python.org/commits?path="*)
    [[ -z "${GH_API_FAIL:-}" ]] || exit 1
    path=${cmd#api repos/pypa/packaging.python.org/commits?path=}
    path=${path%&per_page=1}
    sha=$(awk -v p="$path" '$1 == p { print $2 }' <<<"${GH_SHAS:-}")
    [[ -n "$sha" ]] || sha=$(awk -F'\t' -v p="$path" '$1 == p { print $2 }' .github/spec-watch.tsv)
    json="[{\"sha\": \"$sha\"}]"
    ;;
  "issue list") json=$(jq -n --arg open "${GH_OPEN:-}" '[$open | split(" ")[] | select(length > 0) | {number: tonumber}]') ;;
  *) exit 0 ;;
esac
jq -r "$filter" <<<"$json"
EOF
  chmod +x "$bin/gh"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  : >"$GH_LOG"
  yq '.jobs.watch.steps[1].run' "$SPEC_WATCH" >"$BATS_TEST_TMPDIR/step.sh"
  cd "$ws" || return 1
  run env PATH="$bin:$PATH" GH_LOG="$GH_LOG" GH_SHAS="${GH_SHAS:-}" GH_OPEN="${GH_OPEN:-}" GH_API_FAIL="${GH_API_FAIL:-}" \
    GH_REPO=owner/fork RUN_URL=https://example.invalid/runs/7 bash -e "$BATS_TEST_TMPDIR/step.sh"
}

@test "spec-watch: opens one issue that names each changed specification" {
  local path=source/specifications/core-metadata.rst known
  known=$(awk -F'\t' -v p="$path" '$1 == p { print substr($2, 1, 12) }' "$GITHUB_DIR/spec-watch.tsv")
  GH_SHAS="$path $(printf 'a%.0s' {1..40})" run_spec_step
  [ "$status" -eq 0 ]
  grep -qx 'label create spec-watch --color c5def5 --description Changed PyPA specification' "$GH_LOG"
  grep -q '^issue create --title 📜 PyPA specifications changed --label spec-watch --body ' "$GH_LOG"
  grep -qxF -e "- \`$path\`: \`$known\` to \`aaaaaaaaaaaa\`, https://github.com/pypa/packaging.python.org/commits/main/$path" "$GH_LOG"
  grep -qx 'Run: https://example.invalid/runs/7' "$GH_LOG"
  run grep -cF 'version-specifiers.rst`' "$GH_LOG"
  [ "$output" = "0" ]
}

# Specifications that change while the issue is open reach its text
@test "spec-watch: writes the changed specifications into the open issue and opens no second one" {
  local path=source/specifications/core-metadata.rst
  GH_OPEN=12 GH_SHAS="$path $(printf 'b%.0s' {1..40})" run_spec_step
  [ "$status" -eq 0 ]
  grep -q '^issue edit 12 --body Specifications that ' "$GH_LOG"
  grep -qF -e "\`: \`" "$GH_LOG"
  grep -qF -e "to \`bbbbbbbbbbbb\`, https://github.com/pypa/packaging.python.org/commits/main/$path" "$GH_LOG"
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "spec-watch: closes the open issues once every SHA matches the list" {
  GH_OPEN="12 15" run_spec_step
  [ "$status" -eq 0 ]
  grep -qx 'issue close 12 --comment Run https://example.invalid/runs/7 found the last commits that `.github/spec-watch.tsv` lists.' "$GH_LOG"
  grep -q '^issue close 15 ' "$GH_LOG"
  run grep -c '^issue create' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "spec-watch: writes nothing when every SHA matches and no issue is open" {
  run_spec_step
  [ "$status" -eq 0 ]
  run grep -c -E '^(issue create|issue close|label create)' "$GH_LOG"
  [ "$output" = "0" ]
}

@test "spec-watch: fails on an error of the API and on an answer that is no SHA" {
  GH_API_FAIL=1 run_spec_step
  [ "$status" -ne 0 ]
  GH_SHAS="source/specifications/core-metadata.rst null" run_spec_step
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::GitHub gave no commit SHA for source/specifications/core-metadata.rst: 'null'"* ]]
  run grep -c '^issue ' "$GH_LOG"
  [ "$output" = "0" ]
}

VALIDATE="$GITHUB_DIR/workflows/validate.yml"

# The jobs of the rules matrix follow the number of packages, so rulesets require validate / result,
# which fails when a job before it failed
@test "validate: result needs every other job" {
  run yq '.jobs | keys | map(select(. != "result")) | join(" ")' "$VALIDATE"
  local jobs="$output"
  run yq '.jobs.result.needs | join(" ")' "$VALIDATE"
  [ "$output" = "$jobs" ]
}

# Pull requests run validate.yml with the packages they change
@test "validate: names no secret" {
  run grep -c secrets "$VALIDATE"
  [ "$output" = "0" ]
}

# File names of a pull request can hold a line break and a workflow command
@test "validate: no line of validate-pkg.sh --all reaches the runner as a command" {
  local ws="$BATS_TEST_TMPDIR/ws" rc all args
  mkdir -p "$ws/aurtomator/scripts"
  printf '#!/bin/sh\necho "::notice title=forged::text"\n[ "$*" = "$TEST_ARGS" ] || exit 2\nexit "$TEST_RC"\n' \
    >"$ws/aurtomator/scripts/validate-pkg.sh"
  chmod +x "$ws/aurtomator/scripts/validate-pkg.sh"
  yq '.jobs.packages.steps[] | select(.name == "Validate packages") | .run' "$VALIDATE" >"$BATS_TEST_TMPDIR/step.sh"
  for all in true false; do
    args=--all
    [[ "$all" == true ]] || args="--changed $BATS_TEST_TMPDIR/changed"
    for rc in 0 1; do
      run env -C "$ws" ALL="$all" RUNNER_TEMP="$BATS_TEST_TMPDIR" TEST_ARGS="$args" TEST_RC="$rc" \
        bash -e "$BATS_TEST_TMPDIR/step.sh"
      [ "$status" -eq "$rc" ]
      [ "${#lines[@]}" -eq 3 ]
      [[ "${lines[0]}" =~ ^::stop-commands::([0-9a-f]{32})$ ]]
      [ "${lines[1]}" = "::notice title=forged::text" ]
      [ "${lines[2]}" = "::${BASH_REMATCH[1]}::" ]
    done
  done
}

# Runs the step Check the keys of maintainers/ of validate.yml in workspace $BATS_TEST_TMPDIR/ws, with
# the stubs of builder_stubs and a validate-pkg.sh that prints a workflow command, logs its arguments to
# args and the kind, path and link target of each entry it reads to copy, and exits with TEST_RC
run_maintainers_step() {
  local ws="$BATS_TEST_TMPDIR/ws" bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$ws/aurtomator/scripts" "$bin"
  printf '#!/bin/sh\necho "::notice title=forged::text"\necho "$*" >>"%s/args"\nfind "$2" -printf "%%y %%p:%%l\\n" | LC_ALL=C sort >"%s/copy"\nexit "${TEST_RC:-0}"\n' \
    "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR" >"$ws/aurtomator/scripts/validate-pkg.sh"
  chmod +x "$ws/aurtomator/scripts/validate-pkg.sh"
  builder_stubs "$bin"
  yq '.jobs.packages.steps[] | select(.name == "Check the keys of maintainers/") | .run' "$VALIDATE" >"$BATS_TEST_TMPDIR/step.sh"
  rm -rf "$BATS_TEST_TMPDIR/work" "$BATS_TEST_TMPDIR/sudo.log" "$BATS_TEST_TMPDIR/chown.log" "$BATS_TEST_TMPDIR/args" "$BATS_TEST_TMPDIR/copy"
  run env -C "$ws" PATH="$bin:$PATH" GITHUB_WORKSPACE="$ws" WORK="$BATS_TEST_TMPDIR/work" TEST_RC="${TEST_RC:-0}" \
    sh -e "$BATS_TEST_TMPDIR/step.sh"
}

# gpg parses the keys of maintainers/, and builder runs it on copies that keep the kind of each entry
@test "validate: checks the keys of maintainers/ as builder on a copy, with workflow commands stopped" {
  local ws="$BATS_TEST_TMPDIR/ws" work="$BATS_TEST_TMPDIR/work" script="$BATS_TEST_TMPDIR/ws/aurtomator/scripts/validate-pkg.sh"
  mkdir -p "$ws/maintainers/sub"
  printf 'key\n' >"$ws/maintainers/A.asc"
  ln -s A.asc "$ws/maintainers/B.asc"
  run_maintainers_step
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/args")" = "--maintainers maintainers" ]
  [ "$(cat "$BATS_TEST_TMPDIR/copy")" = "d maintainers/sub:
d maintainers:
f maintainers/A.asc:
l maintainers/B.asc:/nonexistent" ]
  [ "$(cat "$work/maintainers/A.asc")" = key ]
  [ "$(cat "$BATS_TEST_TMPDIR/sudo.log")" = "-u builder test -x $script"$'\n'"-u builder $script --maintainers maintainers"$'\n'"-u builder kill -KILL -1" ]
  [ "$(cat "$BATS_TEST_TMPDIR/chown.log")" = "-R builder:builder $work" ]
  [ "$(stat -c %a "$work")" = 700 ]
  [[ "${lines[0]}" =~ ^::stop-commands::([0-9a-f]{32})$ ]]
  [ "${lines[1]}" = "::notice title=forged::text" ]
  [ "${lines[2]}" = "sudo -u builder kill -KILL -1" ]
  [ "${lines[3]}" = "::${BASH_REMATCH[1]}::" ]
  [ "${#lines[@]}" -eq 4 ]
  TEST_RC=1 run_maintainers_step
  [ "$status" -eq 1 ]
}

@test "validate: hands builder maintainers as a link or a file when it is no directory, and nothing without it" {
  local ws="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$ws"
  run_maintainers_step
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/sudo.log" ]
  [ ! -e "$BATS_TEST_TMPDIR/work" ]
  ln -s /etc "$ws/maintainers"
  run_maintainers_step
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/copy")" = "l maintainers:/nonexistent" ]
  rm "$ws/maintainers"
  printf 'x\n' >"$ws/maintainers"
  run_maintainers_step
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/copy")" = "f maintainers:" ]
}

@test "validate: copies no entry of maintainers/ past 256 entries and fails" {
  local ws="$BATS_TEST_TMPDIR/ws" i
  mkdir -p "$ws/maintainers"
  for ((i = 1; i <= 256; i++)); do
    : >"$ws/maintainers/f$i"
  done
  run_maintainers_step
  [ "$status" -eq 0 ]
  [ "$(find "$BATS_TEST_TMPDIR/work/maintainers" -type f | wc -l)" -eq 256 ]
  : >"$ws/maintainers/f257"
  run_maintainers_step
  [ "$status" -eq 1 ]
  [ ! -e "$BATS_TEST_TMPDIR/work" ]
  [ ! -e "$BATS_TEST_TMPDIR/sudo.log" ]
}

OLD_PIN=1234567890abcdef1234567890abcdef12345678

# Writes into directory $1 a sudo that logs its calls to $BATS_TEST_TMPDIR/sudo.log and runs the command,
# with exit code TEST_X_RC for sudo -u builder test and, for the kill of builder, a line on stdout in place
# of the kill, and a chown that logs to chown.log
builder_stubs() {
  printf '#!/bin/sh\necho "$*" >>"%s/sudo.log"\n[ "$1 $2 $3" != "-u builder test" ] || exit "${TEST_X_RC:-0}"\n[ "$1 $2 $3" != "-u builder kill" ] || { echo "sudo $*"; exit 0; }\nshift 2\nexec "$@"\n' \
    "$BATS_TEST_TMPDIR" >"$1/sudo"
  printf '#!/bin/sh\necho "$*" >>"%s/chown.log"\n' "$BATS_TEST_TMPDIR" >"$1/chown"
  chmod +x "$1/sudo" "$1/chown"
}

# Runs the step Find changed packages of validate.yml and then the step $STEP, by default the one that
# checks the requirements of changed packages, in a repository whose
# first commit holds packages a, b and c and a workflow whose job validate calls validate.yml at
# $OLD_PIN, followed by the text of $BASE_JOBS, and whose second adds d, the packages of $MORE and the
# files of $OTHER, changes a, deletes c, or renames it to e with $RENAME, and pins $PIN, with $BASE as the base and a
# validate-pkg.sh that logs each name of --requirements
# with the copy it reads and fails for b, writes rules lines for the others with --rules-later, and logs
# the files of --changed or the word all for --all. RESULTS_FORM link or big makes its results a link
# or a file of 16 MiB and a byte. Root of the job does not own the checkout of the runner, which
# git learns from GIT_TEST_ASSUME_DIFFERENT_OWNER. sudo and chown come from builder_stubs, and the outputs
# of the step go to runner-temp/step-output.
run_changed_step() {
  local repo="$BATS_TEST_TMPDIR/repo" bin="$BATS_TEST_TMPDIR/bin" name pin="${PIN-$OLD_PIN}" all
  local temp="$BATS_TEST_TMPDIR/runner-temp"
  mkdir -p "$repo/packages" "$repo/aurtomator/scripts" "$repo/.github/workflows" "$bin"
  git -C "$repo" init -q
  for name in a b c; do
    echo "name: $name" >"$repo/packages/$name.yml"
  done
  printf 'jobs:\n  validate:\n    uses: owner/aurtomator/.github/workflows/validate.yml@%s # v1.0.0\n%s' \
    "$OLD_PIN" "${BASE_JOBS:-}" >"$repo/.github/workflows/validate.yml"
  git -C "$repo" add -A
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q -m base
  FIRST=$(git -C "$repo" rev-parse HEAD)
  if [[ -n "${LINK:-}" ]]; then
    echo "name: d" >"$BATS_TEST_TMPDIR/outside.yml"
    ln -s "$BATS_TEST_TMPDIR/outside.yml" "$repo/packages/d.yml"
  else
    echo "name: d" >"$repo/packages/d.yml"
  fi
  for name in ${MORE:-}; do
    echo "name: $name" >"$repo/packages/$name.yml"
  done
  for name in ${OTHER:-}; do
    echo "name: $name" >"$repo/$name"
  done
  echo "current: '2'" >>"$repo/packages/a.yml"
  if [[ -n "${RENAME:-}" ]]; then
    git -C "$repo" mv packages/c.yml packages/e.yml
  else
    git -C "$repo" rm -q packages/c.yml
  fi
  printf 'jobs:\n  validate:\n    uses: owner/aurtomator/.github/workflows/validate.yml@%s # v1.1.0\n' "$pin" \
    >"$repo/.github/workflows/validate.yml"
  git -C "$repo" add -A
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q -m head
  printf '#!/bin/sh
log=%s
case "$1" in
  --changed) tr "\\000" "\\n" <"$2" >>"$log"; exit 0 ;;
  --all) echo all >>"$log"; exit 0 ;;
esac
rc=0
[ -z "$3" ] || : >"$3"
while read -r name; do
  echo "$name $(head -n 1 "packages/$name.yml") cwd=$PWD" >>"$log"
  echo "::warning::from $name"
  case " ${FAIL-b} " in
    *" $name "*)
      rc=1
      [ -n "${NO_RESULTS:-}" ] || printf "failed\\t%%s\\n" "$name" >>"$3"
      ;;
    *) [ "$4" != --rules-later ] || printf "rules\\t%%s\\n" "$name" >>"$3" ;;
  esac
done <"$2"
if [ -n "${RESULTS:-}" ]; then
  printf "%%s\\n" "$RESULTS" >>"$3"
  rc=1
fi
case "${RESULTS_FORM:-}" in
  link) mv "$3" "$3.real" && ln -s "$3.real" "$3" ;;
  big) truncate -s 16777217 "$3" ;;
esac
exit "$rc"
' "$BATS_TEST_TMPDIR/checked" >"$repo/aurtomator/scripts/validate-pkg.sh"
  chmod +x "$repo/aurtomator/scripts/validate-pkg.sh"
  builder_stubs "$bin"
  yq '.jobs.packages.steps[] | select(.name == "Find changed packages") | .run' "$VALIDATE" >"$BATS_TEST_TMPDIR/find.sh"
  yq ".jobs.packages.steps[] | select(.name == \"${STEP:-Check the requirements of changed packages}\") | .run" \
    "$VALIDATE" >"$BATS_TEST_TMPDIR/step.sh"
  rm -rf "$BATS_TEST_TMPDIR/checked" "$BATS_TEST_TMPDIR/sudo.log" "$BATS_TEST_TMPDIR/chown.log" "$temp"
  [[ -n "${KEEP_WORK:-}" ]] || rm -rf "$BATS_TEST_TMPDIR/work"
  mkdir "$temp"
  run env -C "$repo" GITHUB_OUTPUT="$temp/output" RUNNER_TEMP="$temp" BASE="${BASE-$FIRST}" PIN="$pin" \
    GIT_TEST_ASSUME_DIFFERENT_OWNER=1 sh -e "$BATS_TEST_TMPDIR/find.sh"
  [ "$status" -eq 0 ] || return 0
  all=$(sed -n 's/^all=//p' "$temp/output")
  moved=$(sed -n 's/^moved=//p' "$temp/output")
  run env -C "$repo" PATH="$bin:$PATH" GITHUB_WORKSPACE="$repo" WORK="$BATS_TEST_TMPDIR/work" ALL="$all" \
    MOVED="$moved" RUNNER_TEMP="$temp" TEST_X_RC="${TEST_X_RC:-0}" FAIL="${FAIL-b}" NO_RESULTS="${NO_RESULTS:-}" \
    RESULTS="${RESULTS:-}" RESULTS_FORM="${RESULTS_FORM:-}" GITHUB_OUTPUT="$temp/step-output" sh -e "$BATS_TEST_TMPDIR/step.sh"
}

# Prints the output $1 of the last run_changed_step
step_output() {
  sed -n "s/^$1=//p" "$BATS_TEST_TMPDIR/runner-temp/step-output"
}

# The requires rules read the requirements of each new version, so validate-pkg.sh reads them online for
# the packages that a push or a pull request adds or changes
@test "validate: checks online the packages that the push or the pull request adds or changes" {
  run yq -o=json -I=0 '.jobs.packages.steps[] | select(.name == "Find changed packages") | [.id, .env]' "$VALIDATE"
  [ "$output" = '["changed",{"BASE":"${{ github.event.pull_request.base.sha || github.event.before }}","PIN":"${{ job.workflow_sha }}"}]' ]
  run yq -o=json -I=0 '.jobs.packages.steps[] | select(.name == "Check the requirements of changed packages") | .env | del(.WORK)' "$VALIDATE"
  [ "$output" = '{"ALL":"${{ steps.changed.outputs.all }}","MOVED":"${{ steps.changed.outputs.moved }}"}' ]
  run_changed_step
  [ "$status" -eq 0 ]
  [ "$(cut -d' ' -f1 "$BATS_TEST_TMPDIR/checked")" = $'a\nd' ]
  # Runs without a base check every package, and one failure fails the step after the others
  local base
  for base in "" 0000000000000000000000000000000000000000 1111111111111111111111111111111111111111; do
    BASE=$base run_changed_step
    [ "$status" -ne 0 ]
    [ "$(cut -d' ' -f1 "$BATS_TEST_TMPDIR/checked")" = $'a\nb\nd' ]
    rm -rf "$BATS_TEST_TMPDIR/repo"
  done
}

# Packages that the push leaves alone passed the same validator at the base
@test "validate: checks offline the packages that the push or the pull request adds or changes" {
  run yq -o=json -I=0 '.jobs.packages.steps[] | select(.name == "Validate packages") | .env' "$VALIDATE"
  [ "$output" = '{"ALL":"${{ steps.changed.outputs.all }}"}' ]
  STEP="Validate packages" run_changed_step
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/checked")" = $'packages/a.yml\npackages/d.yml' ]
  rm -rf "$BATS_TEST_TMPDIR/repo"
  STEP="Validate packages" RENAME=1 run_changed_step
  [ "$(cat "$BATS_TEST_TMPDIR/checked")" = $'packages/a.yml\npackages/d.yml\npackages/e.yml' ]
  rm -rf "$BATS_TEST_TMPDIR/repo"
  # A move of the pin or a missing base checks every package
  local base
  for base in "" 0000000000000000000000000000000000000000; do
    STEP="Validate packages" BASE=$base run_changed_step
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/checked")" = all ]
    rm -rf "$BATS_TEST_TMPDIR/repo"
  done
  STEP="Validate packages" PIN=abcdef0123456789abcdef0123456789abcdef01 run_changed_step
  [ "$(cat "$BATS_TEST_TMPDIR/checked")" = all ]
}

# Root copies the YAMLs for builder, and a link would bring in the file it names
@test "validate: copies no link of packages/ for the check of the requirements" {
  LINK=1 run_changed_step
  [ "$status" -eq 0 ]
  [ "$(cut -d' ' -f1 "$BATS_TEST_TMPDIR/checked")" = a ]
  [ ! -e "$BATS_TEST_TMPDIR/work/packages/d.yml" ]
}

# git diff reports a rename as R, so a renamed package would miss the check
@test "validate: checks online the packages that the push or the pull request renames" {
  RENAME=1 run_changed_step
  [ "$status" -eq 0 ]
  [ "$(cut -d' ' -f1 "$BATS_TEST_TMPDIR/checked")" = $'a\nd\ne' ]
}

# Packages of the base met the rules of the aurtomator it pinned, so a move of the pin checks them all,
# the ones the push changes first
@test "validate: checks every package online when the base pins another commit of aurtomator" {
  local pin new=abcdef0123456789abcdef0123456789abcdef01
  for pin in "$new" ""; do
    FAIL="" PIN=$pin run_changed_step
    [ "$status" -eq 0 ]
    [ "$(cut -d' ' -f1 "$BATS_TEST_TMPDIR/checked")" = $'a\nd\nb' ]
    rm -rf "$BATS_TEST_TMPDIR/repo"
  done
  # The base counts only when a job of its workflows calls validate.yml at the pin
  local jobs
  for jobs in "  check:"$'\n'"    uses: owner/aurtomator/.github/workflows/check-updates.yml@$new # v1.1.0"$'\n' \
    "# uses: owner/aurtomator/.github/workflows/validate.yml@$new"$'\n' \
    "  other:"$'\n'"    uses: owner/aurtomator/.github/workflows/validate.yml@$new-x"$'\n'; do
    FAIL="" PIN=$new BASE_JOBS=$jobs run_changed_step
    [ "$status" -eq 0 ]
    [ "$(cut -d' ' -f1 "$BATS_TEST_TMPDIR/checked")" = $'a\nd\nb' ]
    rm -rf "$BATS_TEST_TMPDIR/repo"
  done
  # Any job of the base that calls validate.yml at the pin, of any repository, counts
  PIN=$new BASE_JOBS="  again:"$'\n'"    uses: Owner/Fork/.github/workflows/validate.yml@$new # v1.1.0"$'\n' run_changed_step
  [ "$status" -eq 0 ]
  [ "$(cut -d' ' -f1 "$BATS_TEST_TMPDIR/checked")" = $'a\nd' ]
}

# Packages that a pin move leaves alone met the rules of the release before it, and their next new version
# fails its check; the packages that the push changes fail the step
@test "validate: warns of the packages that a pin move does not change and fails for the ones it changes" {
  local new=abcdef0123456789abcdef0123456789abcdef01 token
  PIN=$new run_changed_step
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" =~ ^::stop-commands::([0-9a-f]{32})$ ]]
  token=${BASH_REMATCH[1]}
  [ "${lines[-2]}" = "::$token::" ]
  [ "${lines[-1]}" = "::warning file=packages/b.yml::The 'requires' rules of this aurtomator cannot read the requirements of b, so the check of its next version fails; the log of this step says why" ]
  rm -rf "$BATS_TEST_TMPDIR/repo"
  RESULTS=$'unchecked\tb' FAIL="" PIN=$new run_changed_step
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "::warning file=packages/b.yml::The check of requirements used its time before it reached b" ]
  rm -rf "$BATS_TEST_TMPDIR/repo"
  # Failures of changed packages, lines the step did not ask for and a run without its results fail
  local case
  for case in changed c ../b passed none; do
    case $case in
      changed) FAIL="a b" PIN=$new run_changed_step ;;
      c) RESULTS=$'failed\tc' PIN=$new run_changed_step ;;
      ../b) RESULTS=$'failed\t../b' PIN=$new run_changed_step ;;
      passed) RESULTS=$'passed\tb' PIN=$new run_changed_step ;;
      none) NO_RESULTS=1 PIN=$new run_changed_step ;;
    esac
    [ "$status" -eq 1 ] || {
      echo "passed: $case"
      return 1
    }
    rm -rf "$BATS_TEST_TMPDIR/repo"
  done
  # Runs without a base fail for every package
  BASE="" run_changed_step
  [ "$status" -eq 1 ]
  [[ "$output" != *"::warning file="* ]]
}

# Root reads the results of builder, and a link or a file without end would make it read what builder
# chose or fill the memory of the runner
@test "validate: the requirements step fails on results of builder that are a link or past 16 MiB" {
  local form
  for form in link big; do
    echo "$form"
    FAIL=b PIN=abcdef0123456789abcdef0123456789abcdef01 RESULTS_FORM=$form run_changed_step
    [ "$status" -eq 1 ]
    [[ "$output" != *"::warning file="* ]]
    rm -rf "$BATS_TEST_TMPDIR/repo"
  done
}

# actions/checkout trusts the checkout in a git config of its own, and root of the job packages does
# not own it; the image job lists tags before its checkout, outside a container
@test "validate: git in the steps trusts the checkout of the runner" {
  local step line count=0 git_re='(^|[[:space:];&|(!$])git[[:space:]]'
  local ws_git='git_ws() { git -c safe.directory="$PWD" "$@"; }'
  mapfile -t steps < <(yq '.jobs.packages.steps[] | select(has("run") and .name != "Install dependencies") | .name' "$VALIDATE")
  [ "${#steps[@]}" -gt 0 ]
  for step in "${steps[@]}"; do
    run yq ".jobs[].steps[] | select(.name == \"$step\") | .run" "$VALIDATE"
    [ "$status" -eq 0 ]
    for line in "${lines[@]}"; do
      [[ ! "$line" =~ ^[[:space:]]*# && "$line" =~ $git_re ]] || continue
      echo "$step: $line"
      [ "${line#"${line%%[![:space:]]*}"}" = "$ws_git" ]
      count=$((count + 1))
    done
  done
  [ "$count" -eq 1 ]
}

# The rules download and parse releases, so builder reads copies of the YAMLs in a directory of its own,
# and text of the AUR or an upstream cannot act as a workflow command
@test "validate: checks the requirements as builder on copies of the YAMLs, with workflow commands stopped" {
  local work="$BATS_TEST_TMPDIR/work" script="$BATS_TEST_TMPDIR/repo/aurtomator/scripts/validate-pkg.sh"
  run_changed_step
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/checked")" = "a name: a cwd=$work"$'\n'"d name: d cwd=$work" ]
  [ "$(cat "$BATS_TEST_TMPDIR/sudo.log")" = "-u builder test -x $script"$'\n'"-u builder $script --requirements names results --rules-later"$'\n'"-u builder kill -KILL -1"$'\n'"-u builder head -c 16777216 -- $work/results" ]
  [ "$(cat "$BATS_TEST_TMPDIR/chown.log")" = "-R builder:builder $work" ]
  [ "$(stat -c %a "$work")" = 700 ]
  [ "$(cat "$work/names")" = $'a\nd' ]
  run bash -c 'cd "$1" && find . -mindepth 1 | LC_ALL=C sort' _ "$work"
  [ "$output" = $'./names\n./packages\n./packages/a.yml\n./packages/d.yml\n./results' ]
  [ "$(stat -c %a "$work/packages/a.yml")" = 644 ]
  # The output of builder sits between ::stop-commands:: and the token
  rm -rf "$BATS_TEST_TMPDIR/repo"
  run_changed_step
  [[ "${lines[0]}" =~ ^::stop-commands::([0-9a-f]{32})$ ]]
  [ "${lines[1]}" = "::warning::from a" ]
  [ "${lines[2]}" = "::warning::from d" ]
  [ "${lines[3]}" = "sudo -u builder kill -KILL -1" ]
  [ "${lines[4]}" = "::${BASH_REMATCH[1]}::" ]
  [ "${#lines[@]}" -eq 5 ]
}

@test "validate: names as changed the packages whose packages/<name>.yml changes, and no other file" {
  FAIL="" PIN=abcdef0123456789abcdef0123456789abcdef01 OTHER=packages/b run_changed_step
  [ "$status" -eq 0 ]
  [ "$(step_output changed | tr ' ' '\n' | sort | paste -sd ' ')" = "a d" ]
}

# The packages whose requirements were read go to the jobs of the rules matrix, 8 to a job, as many as
# the check of requirements runs at a time
@test "validate: hands the packages whose requirements it read to the rules matrix, 8 to a job" {
  local new=abcdef0123456789abcdef0123456789abcdef01
  run_changed_step
  [ "$status" -eq 0 ]
  [ "$(step_output batches)" = '[{"batch":1,"minutes":25,"names":"a d"}]' ]
  [ "$(step_output changed | tr ' ' '\n' | sort | paste -sd ' ')" = "a d" ]
  rm -rf "$BATS_TEST_TMPDIR/repo"
  FAIL="" MORE="f g h i j k l" run_changed_step
  [ "$status" -eq 0 ]
  [ "$(step_output batches)" = '[{"batch":1,"minutes":25,"names":"a d f g h i j k"},{"batch":2,"minutes":25,"names":"l"}]' ]
  rm -rf "$BATS_TEST_TMPDIR/repo"
  # Pin moves hand over the packages they do not change too
  FAIL="" PIN=$new run_changed_step
  [ "$status" -eq 0 ]
  [ "$(step_output batches)" = '[{"batch":1,"minutes":25,"names":"a d b"}]' ]
  [ "$(step_output changed | tr ' ' '\n' | sort | paste -sd ' ')" = "a d" ]
  rm -rf "$BATS_TEST_TMPDIR/repo"
  # Packages whose requirements fail get no rules
  FAIL="a d" run_changed_step
  [ "$status" -eq 1 ]
  [ "$(step_output batches)" = '[]' ]
}

# Matrices run at most 256 jobs, so the 2049 packages go 9 to a job, with 2 minutes more for the ninth
@test "validate: hands 2049 packages to at most 256 jobs of the rules matrix, with time for each package" {
  local more="" i batches
  for ((i = 1; i <= 2047; i++)); do
    more+=" p$i"
  done
  FAIL="" MORE="$more" run_changed_step
  [ "$status" -eq 0 ]
  batches=$(step_output batches)
  [ "$(yq -p json length <<<"$batches")" -le 256 ]
  [ "$(yq -p json '.[].names' <<<"$batches" | tr ' ' '\n' | sort | paste -sd ' ')" = "$(printf '%s\n' a d $more | sort | paste -sd ' ')" ]
  [ "$(yq -p json '.[0].names' <<<"$batches" | wc -w)" -eq 9 ]
  [ "$(yq -p json '[.[].minutes] | unique | .[]' <<<"$batches")" = 27 ]
}

# The rules of validate.yml need the interpreters and the files databases of the rules job of check-updates.yml
@test "validate: the rules job installs and syncs as the rules job of check-updates" {
  local step
  for step in "Install dependencies" "Sync the files databases"; do
    [ "$(yq ".jobs.rules.steps[] | select(.name == \"$step\")" "$VALIDATE")" = \
      "$(yq ".jobs.rules.steps[] | select(.name == \"$step\")" "$CHECK_UPDATES")" ]
  done
}

# Runs the step Time the requires rules of validate.yml in a repository with packages a, b and c and
# a link l.yml to a YAML outside it, with NAMES, CHANGED and MOVED from PIN_MOVED, by default "a b", a and true, and a
# validate-pkg.sh that logs each name of --rules with the copy it reads and writes the line
# "$KIND<tab><name>", late by default, for each name of FAIL and the lines of RESULTS, with RESULTS_FORM as
# run_changed_step reads it; builder_stubs gives sudo and chown, and KEEP_WORK keeps the directory work of an earlier run
run_rules_step() {
  local repo="$BATS_TEST_TMPDIR/rules-repo" bin="$BATS_TEST_TMPDIR/bin" name
  rm -rf "$repo"
  mkdir -p "$repo/packages" "$repo/aurtomator/scripts" "$bin"
  for name in a b c; do
    echo "name: $name" >"$repo/packages/$name.yml"
  done
  echo "name: l" >"$BATS_TEST_TMPDIR/outside.yml"
  ln -s "$BATS_TEST_TMPDIR/outside.yml" "$repo/packages/l.yml"
  printf '#!/bin/sh
log=%s
[ "$1 $3" = "--rules results" ] || exit 2
rc=0
: >"$3"
while read -r name; do
  echo "$name $(head -n 1 "packages/$name.yml") cwd=$PWD" >>"$log"
  echo "::warning::from $name"
  case " ${FAIL:-} " in
    *" $name "*)
      rc=1
      printf "%%s\\t%%s\\n" "$KIND" "$name" >>"$3"
      ;;
  esac
done <"$2"
if [ -n "${RESULTS:-}" ]; then
  printf "%%s\\n" "$RESULTS" >>"$3"
  rc=1
fi
case "${RESULTS_FORM:-}" in
  link) mv "$3" "$3.real" && ln -s "$3.real" "$3" ;;
  big) truncate -s 16777217 "$3" ;;
esac
exit "$rc"
' "$BATS_TEST_TMPDIR/ruled" >"$repo/aurtomator/scripts/validate-pkg.sh"
  chmod +x "$repo/aurtomator/scripts/validate-pkg.sh"
  builder_stubs "$bin"
  yq '.jobs.rules.steps[] | select(.name == "Time the requires rules") | .run' "$VALIDATE" >"$BATS_TEST_TMPDIR/rules.sh"
  rm -rf "$BATS_TEST_TMPDIR/ruled" "$BATS_TEST_TMPDIR/sudo.log" "$BATS_TEST_TMPDIR/chown.log"
  [[ -n "${KEEP_WORK:-}" ]] || rm -rf "$BATS_TEST_TMPDIR/work"
  run env -C "$repo" PATH="$bin:$PATH" GITHUB_WORKSPACE="$repo" WORK="$BATS_TEST_TMPDIR/work" NAMES="${NAMES-a b}" \
    CHANGED="${CHANGED-a}" MOVED="${PIN_MOVED-true}" FAIL="${FAIL:-}" KIND="${KIND:-late}" RESULTS="${RESULTS:-}" \
    RESULTS_FORM="${RESULTS_FORM:-}" TEST_X_RC="${TEST_X_RC:-0}" sh -e "$BATS_TEST_TMPDIR/rules.sh"
}

# Root reads the results of builder, and a link or a file without end would make it read what builder
# chose or fill the memory of the runner
@test "validate: the rules job fails on results of builder that are a link or past 16 MiB" {
  local form
  for form in link big; do
    echo "$form"
    FAIL=b RESULTS_FORM=$form run_rules_step
    [ "$status" -eq 1 ]
    [[ "$output" != *"::warning file="* ]]
  done
}

# upstream.pin_from of a package reads the YAMLs of the others, and text of an upstream cannot act as a
# workflow command
@test "validate: the rules job runs its batch as builder on copies of every YAML, with workflow commands stopped" {
  local work="$BATS_TEST_TMPDIR/work" script="$BATS_TEST_TMPDIR/rules-repo/aurtomator/scripts/validate-pkg.sh"
  run_rules_step
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/ruled")" = "a name: a cwd=$work"$'\n'"b name: b cwd=$work" ]
  [ "$(cat "$BATS_TEST_TMPDIR/sudo.log")" = "-u builder test -x $script"$'\n'"-u builder $script --rules names results"$'\n'"-u builder kill -KILL -1" ]
  [ "$(cat "$BATS_TEST_TMPDIR/chown.log")" = "-R builder:builder $work" ]
  [ "$(stat -c %a "$work")" = 700 ]
  [ "$(cat "$work/names")" = $'a\nb' ]
  run bash -c 'cd "$1" && find . -mindepth 1 | LC_ALL=C sort' _ "$work"
  [ "$output" = $'./names\n./packages\n./packages/a.yml\n./packages/b.yml\n./packages/c.yml\n./results' ]
  [ "$(stat -c %a "$work/packages/c.yml")" = 644 ]
  run_rules_step
  [[ "${lines[0]}" =~ ^::stop-commands::([0-9a-f]{32})$ ]]
  [ "${lines[1]}" = "::warning::from a" ]
  [ "${lines[2]}" = "::warning::from b" ]
  [ "${lines[3]}" = "sudo -u builder kill -KILL -1" ]
  [ "${lines[4]}" = "::${BASH_REMATCH[1]}::" ]
  [ "${#lines[@]}" -eq 5 ]
}

# Packages that a pin move leaves alone met the rules of the release before it, and their check publishes
# a version whose imports run out of time with a note
@test "validate: the rules job warns of the packages that a pin move does not change and fails for the ones it changes" {
  FAIL=b run_rules_step
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "::warning file=packages/b.yml::The 'imports' rule of this aurtomator runs out of time for b, so the check of its next version reads none of its imports; the log of this job shows the time of its rules" ]
  FAIL=b KIND=failed run_rules_step
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "::warning file=packages/b.yml::The 'requires' rules of this aurtomator fail for b, so the check of its next version fails; the log of this job says why" ]
  local case
  for case in changed unmoved c ../b kind; do
    case $case in
      changed) FAIL=a run_rules_step ;;
      unmoved) FAIL=b PIN_MOVED=false run_rules_step ;;
      c) RESULTS=$'late\tc' run_rules_step ;;
      ../b) RESULTS=$'late\t../b' run_rules_step ;;
      kind) FAIL=b KIND=passed run_rules_step ;;
    esac
    [ "$status" -eq 1 ] && [[ "$output" != *"::warning file="* ]] || {
      echo "passed: $case"
      return 1
    }
  done
}

@test "validate: the rules job runs nothing for a name outside its repository, or when builder cannot run validate-pkg.sh" {
  local names
  for names in "a l" "a ../b" "a d"; do
    NAMES=$names run_rules_step
    [ "$status" -eq 1 ]
    [ "$output" = "::error::The batch names no package of this repository: '${names#a }'" ]
    [ ! -e "$BATS_TEST_TMPDIR/ruled" ]
  done
  TEST_X_RC=1 run_rules_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'builder' cannot run $BATS_TEST_TMPDIR/rules-repo/aurtomator/scripts/validate-pkg.sh" ]
  mkdir -p "$BATS_TEST_TMPDIR/work"
  KEEP_WORK=1 run_rules_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::$BATS_TEST_TMPDIR/work exists already" ]
  [ ! -e "$BATS_TEST_TMPDIR/ruled" ]
}

@test "validate: checks no requirement when builder cannot run validate-pkg.sh or its directory exists" {
  TEST_X_RC=1 run_changed_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'builder' cannot run $BATS_TEST_TMPDIR/repo/aurtomator/scripts/validate-pkg.sh" ]
  [ ! -e "$BATS_TEST_TMPDIR/checked" ]
  rm -rf "$BATS_TEST_TMPDIR/repo"
  mkdir "$BATS_TEST_TMPDIR/work"
  KEEP_WORK=1 run_changed_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::$BATS_TEST_TMPDIR/work exists already" ]
  [ ! -e "$BATS_TEST_TMPDIR/checked" ]
}

# "the image job is the same in every workflow" leaves out the pin check and the repository and
# ref of the checkout, so this test compares the whole job with the one of check-updates.yml
@test "validate: the image job is the one of check-updates" {
  local expected
  run image_job "$CHECK_UPDATES"
  [ "$status" -eq 0 ]
  [ "$output" != "null" ]
  expected="$output"
  run yq '.jobs.image' "$VALIDATE"
  [ "$status" -eq 0 ]
  [ "$output" = "$expected" ]
}

# Runs the step of the image job that checks the release of job.workflow_sha, with a git that prints
# $TAGS for ls-remote and fails with $GIT_RC, and a gh that prints the file releases/<tag> as the
# release of a tag and answers 404 as gh does for a tag without that file
run_pin_release_step() {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin" "$BATS_TEST_TMPDIR/releases"
  printf '#!/bin/sh\n[ "$1 $2 $3" = "ls-remote --tags https://github.com/owner/aurtomator" ] || exit 2\nprintf "%%s" "$TAGS"\nexit "${GIT_RC:-0}"\n' >"$bin/git"
  cat >"$bin/gh" <<'EOF'
#!/bin/sh
[ "$GH_TOKEN" = token ] || exit 3
case "$1 $2" in
  "api repos/owner/aurtomator/releases/tags/"*) ;;
  *) exit 2 ;;
esac
# GH_STATUS is the HTTP status of an API that fails, as gh prints it
if [ -n "$GH_STATUS" ]; then
  printf '{"message":"Server Error","status":"%s"}\n' "$GH_STATUS"
  echo "gh: Server Error (HTTP $GH_STATUS)" >&2
  exit 1
fi
if [ -f "$RELEASES/${2##*/}" ]; then
  cat "$RELEASES/${2##*/}"
  exit 0
fi
printf '{"message":"Not Found","status":"404"}\n'
echo "gh: Not Found (HTTP 404)" >&2
exit 1
EOF
  chmod +x "$bin/git" "$bin/gh"
  yq '.jobs.image.steps[] | select(.name == "Check the release") | .run' "$CHECK_UPDATES" >"$BATS_TEST_TMPDIR/release.sh"
  : >"$BATS_TEST_TMPDIR/output"
  run env PATH="$bin:$PATH" REPO=owner/aurtomator SHA="$SHA" GH_TOKEN=token GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" \
    RELEASES="$BATS_TEST_TMPDIR/releases" GH_STATUS="${GH_STATUS:-}" bash -e "$BATS_TEST_TMPDIR/release.sh"
}

# Writes JSON $2 as the release of tag $1 for run_pin_release_step
pin_release() {
  mkdir -p "$BATS_TEST_TMPDIR/releases"
  printf '%s\n' "$2" >"$BATS_TEST_TMPDIR/releases/$1"
}

# Pins name the commit of a published release, and the token of the run reads it under the limit of the
# calling repository; aurtomator runs its workflows at commits of no release
@test "workflows: the image job checks that the pinned commit is a published immutable release" {
  run yq -o=json -I=0 '.jobs.image.steps[] | select(.name == "Check the release") | [.if, .env]' "$CHECK_UPDATES"
  [ "$output" = '["github.repository != job.workflow_repository",{"REPO":"${{ job.workflow_repository }}","SHA":"${{ job.workflow_sha }}","GH_TOKEN":"${{ github.token }}"}]' ]
  export SHA=1111111111111111111111111111111111111111
  pin_release v1.2.0 '{"tag_name": "v1.2.0", "draft": false, "immutable": true}'
  TAGS=$(printf '%s\t%s\n' 5555555555555555555555555555555555555555 refs/tags/v1.1.0 2222222222222222222222222222222222222222 \
    refs/tags/v1.2.0 "$SHA" 'refs/tags/v1.2.0^{}' 3333333333333333333333333333333333333333 refs/tags/v1.2.1)
  export TAGS
  run_pin_release_step
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = tag=v1.2.0 ]
  local release
  for release in '{"tag_name": "v1.2.0", "draft": true, "immutable": true}' \
    '{"tag_name": "v1.2.0", "draft": false, "immutable": false}' '{"tag_name": "v1.2.1", "draft": false, "immutable": true}'; do
    pin_release v1.2.0 "$release"
    run_pin_release_step
    [ "$status" -eq 1 ]
    [ "$output" = "::error::v1.2.0 of owner/aurtomator is no published immutable release" ]
  done
  rm "$BATS_TEST_TMPDIR/releases/v1.2.0"
  run_pin_release_step
  [ "$status" -eq 1 ]
  [ "${lines[-1]}" = "::error::owner/aurtomator has no release v1.2.0" ]
  # Other answers than HTTP 404 leave open whether the release exists
  GH_STATUS=502 run_pin_release_step
  [ "$status" -eq 1 ]
  [ "${lines[-1]}" = "::error::Could not read release v1.2.0 of owner/aurtomator from the GitHub API" ]
  SHA=4444444444444444444444444444444444444444 run_pin_release_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::4444444444444444444444444444444444444444 is the commit of no release tag of owner/aurtomator; './aurtomator.sh pin vX.Y.Z' pins the commit of a release" ]
  GIT_RC=128 run_pin_release_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::Could not list the tags of owner/aurtomator" ]
}

# Second tags at the pinned commit need no release, so they stop no run
@test "workflows: the image job takes the newest tag of the pinned commit with a published immutable release" {
  export SHA=1111111111111111111111111111111111111111
  TAGS=$(printf '%s\t%s\n' "$SHA" refs/tags/v1.2.0 "$SHA" refs/tags/v1.3.0 "$SHA" refs/tags/v1.10.0)
  export TAGS
  pin_release v1.2.0 '{"tag_name": "v1.2.0", "draft": false, "immutable": true}'
  pin_release v1.3.0 '{"tag_name": "v1.3.0", "draft": true, "immutable": true}'
  run_pin_release_step
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = tag=v1.2.0 ]
  pin_release v1.10.0 '{"tag_name": "v1.10.0", "draft": false, "immutable": true}'
  run_pin_release_step
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/output")" = tag=v1.10.0 ]
  rm "$BATS_TEST_TMPDIR/releases/v1.2.0"
  pin_release v1.10.0 '{"tag_name": "v1.10.0", "draft": false, "immutable": false}'
  run_pin_release_step
  [ "$status" -eq 1 ]
  [ ! -s "$BATS_TEST_TMPDIR/output" ]
  [[ "$output" == *"::error::v1.10.0 of owner/aurtomator is no published immutable release"* ]]
  [[ "$output" == *"::error::v1.3.0 of owner/aurtomator is no published immutable release"* ]]
  [[ "$output" == *"::error::owner/aurtomator has no release v1.2.0"* ]]
}

# Runs the attestation step of the image job of $ATTEST_WORKFLOW, check-updates.yml by default, with a gh
# that logs its arguments, writes the two files it downloads and fails with $DOWNLOAD_RC and $VERIFY_RC;
# the archive holds aurtomator-$ARCHIVE_PREFIX/VERSION with $ARCHIVE_VERSION, both 1.2.0 by default
run_attestation_step() {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin" "$BATS_TEST_TMPDIR/runner"
  cat >"$bin/gh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$GH_LOG"
[ "$GH_TOKEN" = token ] || exit 3
case "$1 $2" in
  "release download")
    [ "${DOWNLOAD_RC:-0}" -eq 0 ] || exit "$DOWNLOAD_RC"
    prefix=${ARCHIVE_PREFIX:-1.2.0}
    mkdir -p "$RUNNER_TEMP/archive/aurtomator-$prefix"
    echo "${ARCHIVE_VERSION:-1.2.0}" >"$RUNNER_TEMP/archive/aurtomator-$prefix/VERSION"
    tar -czf "$RUNNER_TEMP/aurtomator-1.2.0.tar.gz" -C "$RUNNER_TEMP/archive" "aurtomator-$prefix"
    rm -rf "$RUNNER_TEMP/archive"
    : >"$RUNNER_TEMP/aurtomator-1.2.0.tar.gz.sigstore.json"
    ;;
  "attestation verify")
    [ -e "$3" ] && [ -e "$5" ] || exit 4
    exit "${VERIFY_RC:-0}"
    ;;
  *) exit 2 ;;
esac
EOF
  chmod +x "$bin/gh"
  yq '.jobs.image.steps[] | select(.name == "Check the attestation") | .run' "${ATTEST_WORKFLOW:-$CHECK_UPDATES}" \
    >"$BATS_TEST_TMPDIR/attest.sh"
  : >"$BATS_TEST_TMPDIR/gh.log"
  run env PATH="$bin:$PATH" GH_LOG="$BATS_TEST_TMPDIR/gh.log" RUNNER_TEMP="$BATS_TEST_TMPDIR/runner" \
    REPO=owner/aurtomator SHA=1111111111111111111111111111111111111111 TAG=v1.2.0 GH_TOKEN=token \
    bash -e "$BATS_TEST_TMPDIR/attest.sh"
}

# The token of the App creates tags and releases, and only a run of release-please.yml on main
# at the pinned commit gets the certificate that signs the archive
@test "workflows: the image job checks the attestation of the archive of the pinned release" {
  local dir="$BATS_TEST_TMPDIR/runner" archive=aurtomator-1.2.0.tar.gz
  run yq -o=json -I=0 '[.jobs.image.steps[].name]' "$CHECK_UPDATES"
  [ "$output" = '["Check the pin","Check the release","Check the attestation","Checkout","Read image","Export the public key","Upload the public key"]' ]
  run yq -o=json -I=0 '.jobs.image.steps[] | select(.name == "Check the attestation") | [.if, .env]' "$CHECK_UPDATES"
  [ "$output" = '["github.repository != job.workflow_repository",{"REPO":"${{ job.workflow_repository }}","SHA":"${{ job.workflow_sha }}","TAG":"${{ steps.release.outputs.tag }}","GH_TOKEN":"${{ github.token }}"}]' ]
  run yq '.jobs.image.steps[] | select(.name == "Check the release") | .id' "$CHECK_UPDATES"
  [ "$output" = release ]
  run_attestation_step
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$BATS_TEST_TMPDIR/gh.log")" = "release download v1.2.0 -R owner/aurtomator -p $archive -p $archive.sigstore.json -D $dir
attestation verify $dir/$archive --bundle $dir/$archive.sigstore.json -R owner/aurtomator --signer-workflow owner/aurtomator/.github/workflows/release-please.yml --source-ref refs/heads/main --source-digest 1111111111111111111111111111111111111111 --deny-self-hosted-runners" ]
  # The archive of an older release, and an archive of an older commit under the new tag
  for workflow in "$CHECK_UPDATES" "$VALIDATE"; do
    for prefix in 1.1.0 1.2.0; do
      rm -f "${dir:?}"/*
      ATTEST_WORKFLOW=$workflow ARCHIVE_PREFIX=$prefix ARCHIVE_VERSION=1.1.0 run_attestation_step
      [ "$status" -eq 1 ]
      [ "$output" = "::error::The archive $archive of release v1.2.0 of owner/aurtomator holds no VERSION 1.2.0" ]
    done
  done
  rm -f "${dir:?}"/*
  VERIFY_RC=1 run_attestation_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'gh attestation verify' finds no attestation of release-please.yml of owner/aurtomator on main at 1111111111111111111111111111111111111111 for $archive" ]
  rm -f "${dir:?}"/*
  DOWNLOAD_RC=1 run_attestation_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::Could not download $archive and its Sigstore bundle from release v1.2.0 of owner/aurtomator" ]
  [ "$(cat "$BATS_TEST_TMPDIR/gh.log")" = "release download v1.2.0 -R owner/aurtomator -p $archive -p $archive.sigstore.json -D $dir" ]
}

SETUP_DOC="$BATS_TEST_DIRNAME/../site/src/content/docs/setup.md"

# Prints the inside of fenced yaml block $1, 1 or 2, of the section "The
# calling workflows" of the Setup page of the site
calling_workflow() {
  local text
  text=$(sed -n '/^## The calling workflows$/,/^## /p' "$SETUP_DOC")
  if [ "$1" -eq 2 ]; then
    text=$(sed '0,/^```yaml$/d' <<<"$text" | sed '0,/^```$/d')
  fi
  sed -n '/^```yaml$/,/^```$/{/^```$/q;/^```yaml$/d;p}' <<<"$text"
}

# === check-updates.yml: Check builder ===

# The paths that builder may not write, in the order the step tests them,
# with the file commands under /fc
BUILDER_PATHS=(/fc/set_env /fc/add_path /fc/set_output /fc/step_summary /__w/_temp /__w/repo/repo
  /__w/repo/repo/aurtomator /__w /__w/_actions /__e /__t /github/home /github/workflow)
# The files and directories of the runner that builder may not read, in the order the step tests them
BUILDER_READ_PATHS=(/github/workflow/event.json /github/home /__w/_temp /fc/set_env /fc/add_path /fc/set_output
  /fc/step_summary)

# Runs the step Check builder; sudo logs each command it runs as builder to $CALLS/sudo, passes the
# tests in $REACH, "<flag>:<path>" separated by spaces, and its find prints $WRITABLE and exits $FIND_RC
run_check_builder_step() {
  local bin="$BATS_TEST_TMPDIR/bin"
  CALLS="$BATS_TEST_TMPDIR/calls"
  mkdir -p "$bin" "$CALLS"
  rm -f "$CALLS/sudo"
  cat >"$bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "$1 $2" == "-u builder" ]] || exit 97
shift 2
echo "$*" >>"$CALLS/sudo"
case "$1" in
  true) exit "$TRUE_RC" ;;
  test) [[ " $REACH " == *" $2:$3 "* ]] ;;
  find)
    [[ -z "$WRITABLE" ]] || echo "$WRITABLE"
    exit "$FIND_RC"
    ;;
  env) tr ' ' '\n' <<<"$BUILDER_ENV" | sed 's/$/=x/' ;;
  *) exit 97 ;;
esac
EOF
  chmod +x "$bin/sudo"
  action_run add-builder "Check builder" >"$BATS_TEST_TMPDIR/step.sh"
  run env PATH="$bin:$PATH" CALLS="$CALLS" REACH="${REACH:-}" BUILDER_ENV="${BUILDER_ENV:-HOME PATH}" \
    WRITABLE="${WRITABLE:-}" FIND_RC="${FIND_RC:-0}" TRUE_RC="${TRUE_RC:-0}" \
    GITHUB_ENV=/fc/set_env GITHUB_PATH=/fc/add_path GITHUB_OUTPUT=/fc/set_output \
    GITHUB_STEP_SUMMARY=/fc/step_summary RUNNER_TEMP=/__w/_temp GITHUB_WORKSPACE=/__w/repo/repo \
    sh -e "$BATS_TEST_TMPDIR/step.sh"
}

@test "check-updates: Check builder passes when builder reaches nothing of the runner" {
  local expected=(true) path
  run_check_builder_step
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  for path in "${BUILDER_PATHS[@]}"; do
    expected+=("test -w $path")
  done
  expected+=("test -x /__t" "test -r /var/run/docker.sock" "test -w /var/run/docker.sock")
  expected+=("test -r /__w/repo/repo" "test -r /__w/repo/repo/README.md" "test -r /data")
  for path in "${BUILDER_READ_PATHS[@]}"; do
    expected+=("test -r $path")
  done
  expected+=("find /__w /__e /__t /github /__w/repo/repo/aurtomator ( -writable -print -quit ) -o ( -type d ( ! -readable -o ! -executable ) -prune )")
  expected+=(env)
  [ "$(cat "$CALLS/sudo")" = "$(printf '%s\n' "${expected[@]}")" ]
}

# Every test would pass when sudo itself fails
@test "check-updates: Check builder fails first thing when sudo cannot run a command as builder" {
  TRUE_RC=1 run_check_builder_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'sudo' could not run a command as 'builder'" ]
  [ "$(cat "$CALLS/sudo")" = true ]
}

@test "check-updates: Check builder fails when builder can write a file of the runner, after every test" {
  local path
  for path in "${BUILDER_PATHS[@]}"; do
    echo "$path"
    REACH="-w:$path" run_check_builder_step
    [ "$status" -eq 1 ]
    [ "$output" = "::error::'builder' passes 'test -w $path'" ]
    [ "$(wc -l <"$CALLS/sudo")" -eq 29 ]
  done
}

# Add builder searches no file under /__t, as builder cannot enter it
@test "check-updates: Check builder fails when builder can enter the tool cache" {
  REACH="-x:/__t" run_check_builder_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'builder' passes 'test -x /__t'" ]
}

# The event names the repository and the sender, and the step scripts and file commands hold
# what the steps before wrote
@test "check-updates: Check builder fails when builder can read the event, the home or the files of the steps" {
  local path
  for path in "${BUILDER_READ_PATHS[@]}"; do
    echo "$path"
    REACH="-r:$path" run_check_builder_step
    [ "$status" -eq 1 ]
    [ "$output" = "::error::'builder' passes 'test -r $path'" ]
  done
}

@test "check-updates: Check builder fails when builder can read the checkout or the artifacts" {
  local path
  for path in /__w/repo/repo /__w/repo/repo/README.md /data; do
    echo "$path"
    REACH="-r:$path" run_check_builder_step
    [ "$status" -eq 1 ]
    [ "$output" = "::error::'builder' passes 'test -r $path'" ]
  done
}

@test "check-updates: Check builder fails when builder can use the Docker socket" {
  local flag
  for flag in -r -w; do
    echo "$flag"
    REACH="$flag:/var/run/docker.sock" run_check_builder_step
    [ "$status" -eq 1 ]
    [ "$output" = "::error::'builder' passes 'test $flag /var/run/docker.sock'" ]
  done
}

# Such as a directory of the tool cache that no test above names
@test "check-updates: Check builder fails when builder can write anything in the runner directories" {
  WRITABLE=/__t/node/22.0.0 run_check_builder_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'builder' can write /__t/node/22.0.0" ]
}

@test "check-updates: Check builder fails when find cannot search the runner directories as builder" {
  FIND_RC=1 run_check_builder_step
  [ "$status" -eq 1 ]
  [ "$output" = "::error::'find' could not search /__w, /__e, /__t, /github and /__w/repo/repo/aurtomator as 'builder'" ]
}

@test "check-updates: Check builder fails when sudo passes a variable of the runner to builder" {
  local name
  for name in GITHUB_TOKEN ACTIONS_RUNTIME_TOKEN RUNNER_TEMP; do
    echo "$name"
    BUILDER_ENV="HOME $name PATH" run_check_builder_step
    [ "$status" -eq 1 ]
    [ "$output" = "::error::'sudo' passes $name to 'builder'" ]
  done
}

# Runs prepare-batch.sh for the packages $@ in $BATS_TEST_TMPDIR/ws, each with its YAML and its
# status, with the host commands of tests/helpers/fake-host.sh; FAKE_* shape the host
run_prepare_batch() {
  local ws="$BATS_TEST_TMPDIR/ws" host="$BATS_TEST_TMPDIR/host" cmd pkg real_timeout
  # PATH skips a file that cannot run, and the script would reach the sudo and docker of the host
  [ -x "$BATS_TEST_DIRNAME/helpers/fake-host.sh" ]
  real_timeout=$(command -v timeout)
  rm -rf "$ws" "$host" "$BATS_TEST_TMPDIR/status" "$BATS_TEST_TMPDIR/data" "$BATS_TEST_TMPDIR/scratch"
  mkdir -p "$ws/packages" "$host/bin" "$host/units" "$host/cgroup" "$BATS_TEST_TMPDIR/mode" "$BATS_TEST_TMPDIR/status" \
    "$BATS_TEST_TMPDIR/data"
  for cmd in sudo docker systemctl losetup mount umount mkfs.ext4 df nproc chown timeout cp flock nft; do
    ln -s "$BATS_TEST_DIRNAME/helpers/fake-host.sh" "$host/bin/$cmd"
  done
  [[ -n "${NO_CGROUP2:-}" ]] || : >"$host/cgroup/cgroup.controllers"
  # STALE_SLICE is the unit of aurtoslot1.slice that systemd read in an earlier job
  if [[ -n "${STALE_SLICE:-}" ]]; then
    mkdir -p "$host/loaded"
    printf '%s\n' "$STALE_SLICE" >"$host/loaded/aurtoslot1.slice"
  fi
  printf 'MemTotal: 16777216 kB\nMemAvailable: %s kB\n' "${FAKE_MEM_KB:-10485760}" >"$host/meminfo"
  for pkg in "$@"; do
    printf 'name: %s\n' "$pkg" >"$ws/packages/$pkg.yml"
    printf 'new_version: 2.0\n' >"$BATS_TEST_TMPDIR/status/$pkg"
  done
  printf '%s\t1.0\n' "$@" other >"$BATS_TEST_TMPDIR/status/_arches"
  run env -C "$ws" PATH="$host/bin:$PATH" FAKE_HOST="$host" FAKE_MODES="$BATS_TEST_TMPDIR/mode" \
    AURTOMATOR_CGROUP_ROOT="$host/cgroup" AURTOMATOR_MEMINFO="$host/meminfo" PACKAGES="$*" SLOTS="${SLOTS:-4}" IMAGE=prep \
    STATUSES="$BATS_TEST_TMPDIR/status" DATA="$BATS_TEST_TMPDIR/data" DEADLINE="${DEADLINE:-$((EPOCHSECONDS + 3600))}" \
    SCRATCH="$BATS_TEST_TMPDIR/scratch" GITHUB_REPOSITORY=owner/aur-packages \
    "$real_timeout" 60 "$BATS_TEST_DIRNAME/../scripts/prepare-batch.sh"
}

# Makes the container of package $1 run as $2 of tests/helpers/fake-host.sh
set_mode() {
  mkdir -p "$BATS_TEST_TMPDIR/mode"
  echo "$2" >"$BATS_TEST_TMPDIR/mode/$1"
}

# Prints the files under DATA/upload
uploaded() {
  (cd "$BATS_TEST_TMPDIR/data/upload" && find . -type f | LC_ALL=C sort)
}

@test "prepare-batch: fails, names what the host lacks and starts no container" {
  local host="$BATS_TEST_TMPDIR/host"
  NO_CGROUP2=1 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"cgroup v2"* ]]
  [ ! -e "$host/run-aurtomator-0.args" ]
  FAKE_DRIVER=cgroupfs run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"cgroupfs"* ]]
  [ ! -e "$host/run-aurtomator-0.args" ]
  FAKE_INFO_RC=1 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"docker info"* ]]
  [ ! -e "$host/run-aurtomator-0.args" ]
  FAKE_SUDO_RC=1 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"sudo"* ]]
  [ ! -e "$host/run-aurtomator-0.args" ]
  FAKE_DIO=0 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"direct I/O"* ]]
  [ ! -e "$host/run-aurtomator-0.args" ]
  FAKE_NO_SLICE=1 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"aurtoslot1.slice"* ]]
  [ ! -e "$host/run-aurtomator-0.args" ]
}

@test "prepare-batch: runs at most as many slots as CPUs and packages, and shares memory and disk among them" {
  local host="$BATS_TEST_TMPDIR/host"
  FAKE_NPROC=2 run_prepare_batch a b c
  [ "$status" -eq 0 ]
  # 10 GiB of MemAvailable less 2 GiB, and 24 GiB of free disk less 8 GiB, for 2 slots
  [ "$(cat "$host/units/aurtoslot1.slice")" = $'[Slice]\nMemoryAccounting=yes\nMemoryHigh=3221225472\nMemoryMax=4294967296\nMemorySwapMax=0\nCPUWeight=100' ]
  cmp "$host/units/aurtoslot1.slice" "$host/units/aurtoslot2.slice"
  [ ! -e "$host/units/aurtoslot3.slice" ]
  run awk '{ print $1 }' "$host/attached.log"
  [ "$output" = $'1048576\n8589934592\n8589934592\n8589934592' ]
  SLOTS=4 run_prepare_batch a
  [ "$status" -eq 0 ]
  [ "$(sed -n 's/^MemoryMax=//p' "$host/units/aurtoslot1.slice")" = 8589934592 ]
  [ ! -e "$host/units/aurtoslot2.slice" ]
}

@test "prepare-batch: fails when a share falls below its least size" {
  FAKE_MEM_KB=2097152 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/host/run-aurtomator-0.args" ]
  FAKE_FREE_MB=9000 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/host/run-aurtomator-0.args" ]
}

@test "prepare-batch: runs each package in a hardened container in the slice of its slot" {
  local host="$BATS_TEST_TMPDIR/host" i expected
  SLOTS=1 run_prepare_batch foo bar
  [ "$status" -eq 0 ]
  for i in 0 1; do
    expected=(--name "aurtomator-$i" --log-driver none --user 2000:2000 --read-only --tmpfs "/tmp:rw,noexec,nosuid,nodev,size=256m"
      --cap-drop ALL --security-opt no-new-privileges --init --pids-limit 1024 --network "aurtomator-$i"
      --cgroup-parent aurtoslot1.slice -e HOME=/work/home -e TMPDIR=/work/tmp -e GITHUB_REPOSITORY -w /work
      -v "$BATS_TEST_TMPDIR/scratch/p$i/disk/work:/work" -v "$(cd "$BATS_TEST_DIRNAME/.." && pwd):/opt/aurtomator:ro"
      prep bash -c)
    [ "$(head -n "${#expected[@]}" "$host/run-aurtomator-$i.args")" = "$(printf '%s\n' "${expected[@]}")" ]
    grep -qxF '/opt/aurtomator/scripts/check-all.sh --prepare handoff' "$host/run-aurtomator-$i.args"
    grep -q "^timeout --kill-after=10 420 docker run --name aurtomator-$i " "$host/calls.log"
    grep -qx "docker network create -o com.docker.network.bridge.name=aurto$i aurtomator-$i" "$host/calls.log"
    grep -qx "docker rm -f aurtomator-$i" "$host/calls.log"
    grep -qx "docker network rm aurtomator-$i" "$host/calls.log"
  done
}

@test "prepare-batch: drops what the bridges of the packages send to the cloud and the runner, before the first network" {
  local host="$BATS_TEST_TMPDIR/host" forward input
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  forward=$(sed -n '/chain forward {/,/}$/p' "$host/nft.rules" | tr -s ' \t' ' ')
  input=$(sed -n '/chain input {/,/}$/p' "$host/nft.rules" | tr -s ' \t' ' ')
  [[ "$forward" == *' hook forward '* && "$input" == *' hook input '* ]]
  [[ "$forward" == *'iifname "aurto*" ip daddr { 169.254.0.0/16, 168.63.129.16 } drop'* ]]
  [[ "$input" == *'iifname "aurto*" drop'* ]]
  [ "$(grep -c accept "$host/nft.rules")" -eq 2 ]
  [ "$(grep -m 1 -e '^nft -f -$' -e '^docker network create ' "$host/calls.log")" = "nft -f -" ]
}

@test "prepare-batch: fails and starts no container when nftables refuses its table" {
  FAKE_NFT_RC=1 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/host/run-aurtomator-0.args" ]
}

@test "prepare-batch: gives each container the files of its package alone" {
  local host="$BATS_TEST_TMPDIR/host"
  run_prepare_batch foo bar
  [ "$status" -eq 0 ]
  [ "$(cat "$host/inputs-foo")" = $'./.status/_arches\n./.status/foo\n./packages/foo.yml' ]
  [ "$(cat "$host/arches-foo")" = $'foo\t1.0' ]
  [ "$(cat "$host/inputs-bar")" = $'./.status/_arches\n./.status/bar\n./packages/bar.yml' ]
  [ "$(cat "$host/arches-bar")" = $'bar\t1.0' ]
}

@test "prepare-batch: puts each package on a disk of its own with direct I/O and removes it after" {
  local host="$BATS_TEST_TMPDIR/host"
  run_prepare_batch foo bar
  [ "$status" -eq 0 ]
  [ "$(grep -c '^losetup --find --show --direct-io=on .*/disk.img$' "$host/calls.log")" = 2 ]
  # Root reserves no blocks, and work/ belongs to the user of the container
  grep -qxF "mkfs.ext4 -q -F -m 0 -E root_owner=2000:2000 $BATS_TEST_TMPDIR/scratch/p0/disk.img" "$host/calls.log"
  [ "$(grep -c '^mount -o nosuid,nodev /dev/loop[0-9]* .*/disk$' "$host/calls.log")" = 2 ]
  [ "$(grep -c '^umount .*/disk$' "$host/calls.log")" = 2 ]
  # The two disks and the loop device of the start check
  [ "$(grep -c '^losetup -d /dev/loop' "$host/calls.log")" = 3 ]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/scratch")" ]
}

@test "prepare-batch: hands over the files of every package of the batch" {
  run_prepare_batch foo bar
  [ "$status" -eq 0 ]
  run uploaded
  [ "$output" = "./prepared/bar/.SRCINFO
./prepared/bar/PKGBUILD
./prepared/bar/base
./prepared/foo/.SRCINFO
./prepared/foo/PKGBUILD
./prepared/foo/base
./status/bar
./status/foo" ]
  [ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")" = "new_version: 2.0" ]
}

# The step after the script moves the upload as the runner user, which needs write access to it
@test "prepare-batch: writes the upload as the runner user, statuses of the host included" {
  set_mode bar oom
  run_prepare_batch foo bar
  [ "$status" -eq 0 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/bar")" == *memory* ]]
  run grep -F "$BATS_TEST_TMPDIR/data/upload" "$BATS_TEST_TMPDIR/host/calls.log"
  [ "$status" -eq 1 ]
}

@test "prepare-batch: writes the output of a package to its own disk and prints its first 16 MiB" {
  set_mode foo loud
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/host/stdout-foo")" = "$BATS_TEST_TMPDIR/scratch/p0/disk/log" ]
  # The 17 MiB line of the package, cut where the job log ends its output
  [ "$(printf '%s\n' "$output" | awk '{ if (length($0) > m) m = length($0) } END { print m }')" = 16777216 ]
  [[ "$output" != *"second line of foo"* ]]
}

# Packages can print lines like the peaks line of the container, also right before it without a newline
@test "prepare-batch: takes the peaks from the end of the last line of the output" {
  set_mode foo glued-peaks
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  printf '%s\n' "${lines[@]}" | grep -qx 'aurtomator-peaks 1 2'
  printf '%s\n' "${lines[@]}" | grep -qx 'x aurtomator-peaks 5 5'
  [[ "$output" == *"at most 3 MiB of memory and 7 processes"* ]]
}

# The cut ends in output of the package, which can look like the peaks line of the container
@test "prepare-batch: keeps the last line of the first 16 MiB of the output of a package" {
  set_mode foo cut-peaks
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  printf '%s\n' "${lines[@]}" | grep -qx 'aurtomator-peaks 5 5'
  [[ "$output" != *"more of foo"* ]]
  # The figures come from the peaks line of the container, 3145728 bytes
  [[ "$output" == *"'foo'"*" 3 MiB"* ]]
}

@test "prepare-batch: takes the peaks from the end of an output of exactly 16 MiB" {
  set_mode foo edge-log
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  [ -z "$(printf '%s\n' "${lines[@]}" | grep -x 'aurtomator-peaks 3145728 7')" ]
  printf '%s\n' "${lines[@]}" | grep -qx 'second line of foo'
  [[ "$output" == *"at most 3 MiB of memory and 7 processes"* ]]
}

@test "prepare-batch: prints the output of each package as one group with workflow commands stopped" {
  local line pkg="" open=0 stopped=0 token="" seen=()
  run_prepare_batch foo bar baz
  [ "$status" -eq 0 ]
  for line in "${lines[@]}"; do
    case "$line" in
      "::group::"*)
        [ "$open" -eq 0 ]
        open=1 pkg=${line#::group::}
        seen+=("$pkg")
        ;;
      "::stop-commands::"*)
        [ "$open" -eq 1 ]
        stopped=1 token=${line#::stop-commands::}
        ;;
      "::$token::")
        stopped=0
        ;;
      "::endgroup::")
        [ "$stopped" -eq 0 ]
        open=0
        ;;
      "::error::line of "* | "second line of "*)
        [ "$stopped" -eq 1 ]
        [ "${line##* }" = "$pkg" ]
        ;;
    esac
  done
  [ "$open" -eq 0 ]
  [ "$(printf '%s\n' "${seen[@]}" | LC_ALL=C sort | paste -sd ' ')" = "bar baz foo" ]
  # The memory peak that the container read, 3145728 bytes
  [[ "$output" == *"'foo'"*" 3 MiB"* ]]
}

@test "prepare-batch: shows in the group of a package its output alone" {
  local group token
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  group=$(sed -n '/^::group::foo$/,/^::endgroup::$/p' <<<"$output")
  token=$(sed -n 's/^::stop-commands:://p' <<<"$group")
  [[ "$token" =~ ^[0-9a-f]{32}$ ]]
  [ "$group" = "::group::foo
::stop-commands::$token
::error::line of foo
second line of foo
::$token::
::endgroup::" ]
}

@test "prepare-batch: keeps the lines of a package from opening or closing a group in the job log" {
  set_mode foo forged-group
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  # The runner also ends a line at a carriage return
  [[ "$output" == *$'\nsecond line of foo\n# #[endgroup]\n \t# #[group]other\nx\r# #[error]y\r# #[group]z\n'* ]]
  [[ "$output" != *"##["* ]]
}

@test "prepare-batch: shows the lines of peaks that a package prints itself" {
  local group
  set_mode foo own-peaks
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  group=$(sed -n '/^::group::foo$/,/^::endgroup::$/p' <<<"$output")
  [[ "$group" == *$'\nsecond line of foo\naurtomator-peaks 1 2\n::'* ]]
  [[ "$group" != *"3145728"* ]]
}

@test "prepare-batch: shows the last line of a package whose output ends with no newline" {
  set_mode foo no-newline
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nsecond line of foo\n'* && "$output" != *"of fooaurtomator-peaks"* ]]
  [[ "$(grep -F "'foo': " <<<"$output")" == *", at most 3 MiB of memory and 7 processes"* ]]
}

@test "prepare-batch: starts no package whose time limit ends past the deadline, and gives it a status" {
  DEADLINE=$((EPOCHSECONDS + 60)) run_prepare_batch foo bar
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/host/run-aurtomator-0.args" ]
  [ ! -e "$BATS_TEST_TMPDIR/host/run-aurtomator-1.args" ]
  run uploaded
  [ "$output" = $'./status/bar\n./status/foo' ]
  [[ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")" == "update_failed: "*"time"* ]]
  # The issues job takes these updates as waiting for a later run
  # shellcheck disable=SC2016 # bash -c expands $1 and $2
  run bash -c 'source "$1" && waiting_updates "$2"' _ "$BATS_TEST_DIRNAME/../scripts/lib/issue.sh" "$BATS_TEST_TMPDIR/data/upload/status"
  [ "$status" -eq 0 ]
  [ "$output" = $'bar\nfoo' ]
}

@test "prepare-batch: gives a package killed for memory a status and goes on" {
  set_mode foo oom
  SLOTS=1 run_prepare_batch foo bar
  [ "$status" -eq 0 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")" == "update_failed: "*"memory"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/bar")" = "new_version: 2.0" ]
  # The slice of the slot counts the kill of foo, which bar did not cause
  [[ "$(grep -F "'bar': " <<<"$output")" != *"OOM kills"* ]]
}

@test "prepare-batch: gives a package past its time limit a status and removes its container" {
  set_mode foo hang
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")" == "update_failed: "*"time"* ]]
  grep -qx 'docker rm -f aurtomator-0' "$BATS_TEST_TMPDIR/host/calls.log"
}

# hand-over.sh reads the disk of a package only once no process of the package is left
@test "prepare-batch: hands over nothing of a package whose container Docker cannot remove" {
  FAKE_STUCK=aurtomator-0 SLOTS=1 run_prepare_batch foo bar
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'foo'"* ]]
  [ "$(grep -c '^umount ' "$BATS_TEST_TMPDIR/host/calls.log")" -eq 2 ]
  # The directory of a failed package stays for a look, without its unmounted disk
  [ -d "$BATS_TEST_TMPDIR/scratch/p0" ]
  [ ! -e "$BATS_TEST_TMPDIR/scratch/p0/disk.img" ]
  run uploaded
  [ "$output" = "./prepared/bar/.SRCINFO
./prepared/bar/PKGBUILD
./prepared/bar/base
./status/bar" ]
}

@test "prepare-batch: gives a package that filled its disk a status" {
  set_mode foo full
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")" == "update_failed: "*"disk"* ]]
}

# The issues of failed packages get a comment when the status of a package changes, and the
# shares change with the runner of each run
@test "prepare-batch: gives a package killed for memory or with a full disk one status at any share" {
  local mode first
  for mode in oom full; do
    set_mode foo "$mode"
    FAKE_MEM_KB=10485760 FAKE_FREE_MB=24576 run_prepare_batch foo
    [ "$status" -eq 0 ]
    first=$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")
    FAKE_MEM_KB=10481664 FAKE_FREE_MB=24572 run_prepare_batch foo
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")" = "$first" ]
  done
}

# Names go into paths under DATA/upload and into the groups of the log
@test "prepare-batch: fails on a batch, a SLOTS or a DEADLINE it cannot use, before it calls the host" {
  local host="$BATS_TEST_TMPDIR/host"
  run_prepare_batch " "
  [ "$status" -eq 1 ]
  [ ! -e "$host/calls.log" ]
  run_prepare_batch foo ../foo
  [ "$status" -eq 1 ]
  [ ! -e "$host/calls.log" ]
  SLOTS=0 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [ ! -e "$host/calls.log" ]
  DEADLINE=soon run_prepare_batch foo
  [ "$status" -eq 1 ]
  [ ! -e "$host/calls.log" ]
}

# Processes that a package leaves can print a line of peaks as well, and the line of the package
# comes after the token that stops workflow commands
@test "prepare-batch: takes the peaks of a package from numbers alone" {
  local line
  set_mode foo forged-peaks
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  line=$(grep -F "'foo': " <<<"$output")
  [[ "$line" == *" 7 processes"* && "$line" != *forged* ]]
}

@test "prepare-batch: leaves the disk out of the line of a package when df gives no numbers" {
  local df line
  for df in "- 1048576" "2048 -"; do
    FAKE_DF=$df run_prepare_batch foo
    [ "$status" -eq 0 ]
    line=$(grep -F "'foo': " <<<"$output")
    [[ "$line" == *" 7 processes" ]]
  done
}

@test "prepare-batch: keeps the status that check-all.sh wrote" {
  set_mode foo oom-status
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")" = "update_failed: written by check-all.sh" ]
}

@test "prepare-batch: fails when check-all.sh fails on its own, after every package ran and handed over" {
  set_mode foo fail
  SLOTS=1 run_prepare_batch foo bar
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'foo': check-all.sh exited with 1"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")" = "update_failed: broken" ]
  [ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/bar")" = "new_version: 2.0" ]
}

# docker exits 125, 126 or 127 on an error of its own, before the container runs check-all.sh
@test "prepare-batch: names docker run when the container of a package does not start" {
  set_mode foo no-start
  SLOTS=1 run_prepare_batch foo bar
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'foo': docker run exited with 125"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/bar")" = "new_version: 2.0" ]
}

# The disk of each package holds the files of builder, and the log of the runner user
@test "prepare-batch: keeps the files of each package from other users" {
  local host="$BATS_TEST_TMPDIR/host" work="$BATS_TEST_TMPDIR/scratch/p0/disk/work"
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$BATS_TEST_TMPDIR/scratch")" = 711 ]
  # The disk, its log, and the home and tmp of builder while the container runs
  [ "$(cat "$host/modes-foo")" = "711 600 700 700" ]
  grep -qxF "chown builder:builder $work/home $work/tmp" "$host/calls.log"
}

# check-all.sh ends with 0 after the failures it records, and timeout ends with 137 when it has to
# kill docker past the limit
@test "prepare-batch: gives a status for the end of a container alone" {
  set_mode foo slow
  set_mode bar oom-ok
  SLOTS=1 AURTOMATOR_PREPARE_LIMIT=1 run_prepare_batch foo bar
  [ "$status" -eq 0 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/foo")" == "update_failed: "*"time"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/data/upload/status/bar")" = "new_version: 2.0" ]
  [[ "$output" == *"✅  'bar': status new_version,"* ]]
}

@test "prepare-batch: warns about a package whose status is a failure or missing" {
  set_mode foo failed-status
  set_mode bar no-status
  run_prepare_batch foo bar
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠️  'foo': status update_failed,"* ]]
  [[ "$output" == *"⚠️  'bar': status missing,"* ]]
}

@test "prepare-batch: reads the key of a status without a colon" {
  set_mode foo bare-status
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅  'foo': status up_to_date,"* ]]
}

# Package code writes its own status, and the line of the package prints the key after workflow commands start again
@test "prepare-batch: takes no key from a status line with other text around it" {
  set_mode foo own-status
  set_mode bar own-status
  printf 'up\r::error::forged\n' >"$BATS_TEST_TMPDIR/mode/foo.status"
  printf 'x\r##[group]forged\n' >"$BATS_TEST_TMPDIR/mode/bar.status"
  run_prepare_batch foo bar
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠️  'foo': status missing,"* && "$output" == *"⚠️  'bar': status missing,"* ]]
}

@test "prepare-batch: fails when Hand over or the copy of its upload fails" {
  FAKE_HANDOVER_RC=1 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'foo': Hand over failed"* ]]
  FAKE_CP_RC=1 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'foo': Hand over failed"* ]]
  [ -d "$BATS_TEST_TMPDIR/scratch/p0" ]
  [ ! -e "$BATS_TEST_TMPDIR/scratch/p0/disk.img" ]
}

# The runner reads workflow commands of the host after the token
@test "prepare-batch: fails when the disk of a package stays mounted, and shows why after the output of the package" {
  local group token
  FAKE_UMOUNT_RC=1 run_prepare_batch foo
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::'foo': removing its disk failed"* ]]
  [ -d "$BATS_TEST_TMPDIR/scratch/p0" ]
  group=$(sed -n '/^::group::foo$/,/^::endgroup::$/p' <<<"$output")
  token=$(sed -n 's/^::stop-commands:://p' <<<"$group")
  [[ "$group" == *$'\nsecond line of foo\n::'"$token"$'::\numount: target is busy\n::endgroup::' ]]
}

@test "prepare-batch: fails when a slot stops on an error of its own" {
  set_mode foo no-log
  run_prepare_batch foo
  [ "$status" -eq 1 ]
}

# Each slot takes packages until none is left, and prints the group of each
@test "prepare-batch: takes the next package and prints a group under locks that the slots share" {
  local host="$BATS_TEST_TMPDIR/host"
  SLOTS=2 run_prepare_batch foo bar baz
  [ "$status" -eq 0 ]
  [ "$(grep -cx 'flock 8' "$host/calls.log")" -eq 5 ]
  [ "$(grep -cx 'flock 9' "$host/calls.log")" -eq 3 ]
}

# systemd reads a unit file again only after daemon-reload, and a runner can keep the slices of an
# earlier job
@test "prepare-batch: starts each slice with the unit it writes" {
  STALE_SLICE=$'[Slice]\nMemoryMax=1' run_prepare_batch foo
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/host/cgroup/aurtoslot1.slice/memory.max")" = 8589934592 ]
}

# The peaks line of the container comes last, and a line of the package more than 4 KiB before it
# is no figure
@test "prepare-batch: takes the peaks from the end of the output alone" {
  set_mode foo early-peaks
  run_prepare_batch foo
  [ "$status" -eq 0 ]
  [[ "$(grep -F "'foo': " <<<"$output")" == *", at most 3 MiB of memory and 7 processes"* ]]
}
