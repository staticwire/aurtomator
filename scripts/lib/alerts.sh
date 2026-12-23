#!/usr/bin/env bash
#
# alerts.sh - The alerts of a package YAML
#
# Sourced by lib.sh.

# Succeeds when one alert condition fires on the step from current to the new version: the new
# version meets it and current does not, and without current nothing fires
# Args: $1=when, from or match, $2=its value, $3=current, $4=new version
# Returns: 0=fires, 1=does not, 2=an unknown condition or a match bash cannot compile, with or
#          without current, 3=vercmp failed
alert_fires() {
  local kind="$1" value="$2" current="$3" latest="$4" old new order
  [[ "$kind" =~ ^(when|from|match)$ ]] || return 2
  [[ "$kind" != match ]] || ere_valid "$value" || return 2
  [[ -n "$current" ]] || return 1
  case "$kind" in
    when)
      [[ "$current" =~ [0-9]+ ]] || return 1
      old="${BASH_REMATCH[0]}"
      [[ "$latest" =~ [0-9]+ ]] || return 1
      new="${BASH_REMATCH[0]}"
      order=$(vercmp "$new" "$old") || return 3
      ((order > 0))
      ;;
    from)
      order=$(vercmp "$current" "$value") || return 3
      ((order < 0)) || return 1
      order=$(vercmp "$latest" "$value") || return 3
      ((order >= 0))
      ;;
    *) [[ "$latest" =~ $value && ! "$current" =~ $value ]] ;;
  esac
}

# Print the note of alert $2 of package file $1; fails when it is not one line of text without tabs,
# since it goes into one log line and one line of _alerts, whose fields tabs separate
alert_note() {
  local note
  note=$(pkg_get "$1" ".alerts[$2].note | select(tag == \"!!str\")")
  [[ -n "$note" && "$note" != *$'\t'* ]] && ! has_control "$note" || return 1
  printf '%s\n' "$note"
}

# Print the error for a note of alert $2 of package file $1 that alert_note refuses; YAML reads
# a bare number, boolean or date as another type than text
alert_note_error() {
  local value
  value=$(pkg_get "$1" ".alerts[$2].note | select(tag == \"!!str\")") || value=""
  if [[ "$value" == *$'\t'* ]]; then
    echo 'must be one line of text without tabs'
    return
  fi
  value=$(pkg_get "$1" ".alerts[$2].note | select(tag == \"!!int\" or tag == \"!!float\" or tag == \"!!bool\" or tag == \"!!timestamp\")")
  printf 'must be one line of text%s\n' "${value:+: put $value in quotes}"
}

# Print the alerts of package file $1 from current $2 to version $3 in file order, as hold or notice, a tab and
# the note, or fail on a broken rule; $4 offline skips requires rules, held those without hold, requires the rest
fired_alerts() {
  local rc=0
  if [[ -n "${AURTOMATOR_RUN_CACHE:-}" ]]; then
    _fired_alerts "$@"
    return
  fi
  local -x AURTOMATOR_RUN_CACHE
  AURTOMATOR_RUN_CACHE=$(mktemp -d) || return 1
  _fired_alerts "$@" || rc=$?
  rm -rf "$AURTOMATOR_RUN_CACHE"
  return "$rc"
}

_fired_alerts() {
  local file="$1" current="$2" latest="$3" offline="${4:-}" count i kind value rc action note change hold strategy source has_note
  local -A listed=()
  PY_STATE=""
  count=$(pkg_get "$file" '.alerts | length') || return 1
  for ((i = 0; i < count; i++)); do
    kind=$(pkg_get "$file" ".alerts[$i] | [keys[] | select(. == \"when\" or . == \"from\" or . == \"match\" or . == \"requires\")] | join(\" \")") || return 1
    if [[ ! "$kind" =~ ^(when|from|match|requires)$ ]]; then
      log_err "'alerts[$i]' must hold exactly one of 'when', 'from', 'match', 'requires'"
      return 1
    fi
    value=$(pkg_get "$file" ".alerts[$i].$kind") || return 1
    hold=$(pkg_bool "$file" ".alerts[$i].hold") || return 1
    if [[ "$kind" == when && "$value" != major ]]; then
      log_err "'alerts[$i].when' must be 'major', got '$value'"
      return 1
    fi
    if [[ "$kind" == requires ]]; then
      if [[ "$value" != changed && "$value" != unmet && "$value" != imports ]]; then
        log_err "'alerts[$i].requires' must be 'changed', 'unmet' or 'imports', got '$value'"
        return 1
      fi
      strategy=$(pkg_get "$file" .strategy) || return 1
      source=""
      [[ "$strategy" =~ ^(pypi|rubygems)$ ]] ||
        source=$(pkg_get "$file" '(.python | select(tag == "!!map") | .pypi // .pyproject) // (.ruby | select(tag == "!!map") | .gem) // ""') ||
        return 1
      if [[ ! "$strategy" =~ ^(pypi|rubygems)$ && -z "$source" ]]; then
        log_err "'alerts[$i].requires' needs strategy 'pypi' or 'rubygems', 'python.pypi', 'python.pyproject' or 'ruby.gem'"
        return 1
      fi
      note=""
      has_note=$(pkg_get "$file" ".alerts[$i] | has(\"note\")") || return 1
      if [[ "$has_note" == true ]] && ! note=$(alert_note "$file" "$i"); then
        log_err "'alerts[$i].note' $(alert_note_error "$file" "$i")"
        return 1
      fi
      listed[$value]=1
      _fired_requires "$value" "$hold" "$note" || return 1
      continue
    fi
    if ! note=$(alert_note "$file" "$i"); then
      log_err "'alerts[$i].note' $(alert_note_error "$file" "$i")"
      return 1
    fi
    rc=0
    alert_fires "$kind" "$value" "$current" "$latest" || rc=$?
    if ((rc == 2)); then
      log_err "'alerts[$i].match' must be a non-empty ERE that bash accepts: $value"
      return 1
    fi
    ((rc != 3)) || return 1
    ((rc == 0)) && [[ "$offline" != requires ]] || continue
    action=notice
    [[ "$hold" != true ]] || action=hold
    [[ "$offline" != held || "$action" == hold ]] || continue
    printf '%s\t%s\n' "$action" "$note"
  done
  for value in changed unmet imports; do
    [[ -n "${listed[$value]:-}" ]] || _fired_requires "$value" "" "" || return 1
  done
}

# Print the line of requires rule $1, with hold $2 and note $3, for the call of _fired_alerts: prepare runs
# changed with hold alone, and unmet and imports run in the check
_fired_requires() {
  local value=$1 hold=$2 note=$3 lines="" part action joined line
  [[ "$offline" != offline ]] || return 0
  [[ "$offline" != held || ("$value" == changed && "$hold" == true) ]] || return 0
  _requires_state || return 1
  if [[ "$PY_STATE" == ready ]]; then
    part=$(_python_rule "$value") || return 1
    lines+="${part:+$part$'\n'}"
  fi
  if [[ "$RB_STATE" == ready ]]; then
    part=$(_ruby_rule "$value") || return 1
    lines+="${part:+$part$'\n'}"
  fi
  [[ -n "$lines" ]] || return 0
  action=notice
  [[ "$hold" != true || $'\n'"$lines" != *$'\nhold\t'* ]] || action=hold
  joined=""
  while IFS=$'\t' read -r _ line; do
    [[ -z "$line" ]] || joined+="${joined:+; }$line"
  done <<<"$lines"
  # Text of upstream and the AUR: a tab would split the line, and a terminal acts on control characters
  joined=$(printf '%s' "$joined" | LC_ALL=C sed 's/[\x01-\x1f\x7f]/ /g; s/\xc2[\x80-\x9f]/ /g') || return 1
  printf '%s\t%s\n' "$action" "${note:+$note: }$joined"
}

# Print the seconds, from 1 to $1, that RULES_DEADLINE, epoch seconds, leaves the imports rule; $1 without one.
# check-all.sh sets it 10 s before the time limit of the rules, so imports ends in a note and changed and unmet go out.
rules_seconds() {
  local left
  if [[ ! "${RULES_DEADLINE:-}" =~ ^[0-9]+$ ]]; then
    echo "$1"
    return 0
  fi
  left=$((10#$RULES_DEADLINE - EPOCHSECONDS))
  ((left > 0)) || left=1
  ((left < $1)) || left=$1
  echo "$left"
}

# Succeed past RULES_DEADLINE
rules_late() {
  [[ "${RULES_DEADLINE:-}" =~ ^[0-9]+$ ]] && ((EPOCHSECONDS >= 10#$RULES_DEADLINE))
}

# Print the note of an imports rule that ran past RULES_DEADLINE
imports_late_note() {
  printf 'notice\timports: not read within the time of the rules\n'
}

# Print the lines of hold or notice, a tab and the note, of requires rule $1 on the Python side; changed
# compares the release of current, which pkgver_format, pkgver_dash and newest change
_python_rule() {
  local change format dash
  if [[ "$1" == changed ]]; then
    [[ -n "$current" && "$PY_SOURCE" == pypi && -z "${PY_NEWEST:-}" ]] || return 0
    format=$(pkg_get "$file" '.pkgver_format // ""') && dash=$(pkgver_dash "$file") || return 1
    [[ -z "$format" && -z "$dash" ]] || return 0
    change=$(requires_change "$file" "$current" "$latest" "$PY_PROJECT") || return 1
    [[ -z "$change" ]] || printf 'hold\t%s\n' "$change"
    return 0
  fi
  "python_$1" "$file" "$REQ_SRCINFO" "$PY_PROJECT" "$PY_VERSION"
}

# Print the lines of requires rule $1 on the side of gems, as _python_rule does
_ruby_rule() {
  local change format dash
  case $1 in
    changed)
      [[ -n "$current" ]] || return 0
      format=$(pkg_get "$file" '.pkgver_format // ""') && dash=$(pkgver_dash "$file") || return 1
      [[ -z "$format" && -z "$dash" ]] || return 0
      change=$(ruby_change "$file" "$RB_GEM" "$current" "$latest") || return 1
      [[ -z "$change" ]] || printf 'hold\t%s\n' "$change"
      ;;
    unmet) ruby_unmet "$file" "$REQ_SRCINFO" "$RB_GEM" "$RB_VERSION" ;;
    imports) ruby_imports "$file" "$REQ_SRCINFO" "$RB_GEM" "$RB_VERSION" ;;
  esac
}

# Print yes when the requires rules run for package file $1, as a pkgname of its AUR .SRCINFO has Python
# or Ruby in depends that python: none or ruby: none does not turn off, and no otherwise; fail on the AUR
requires_needed() {
  local name srcinfo pkgname text python ruby rc=0
  local -a pkgnames
  name=$(package_name "$1") || return 1
  srcinfo=$(aur_srcinfo "$name") || rc=$?
  if ((rc == 3)); then
    echo no
    return 0
  fi
  ((rc == 0)) || return 1
  text=$(srcinfo_pkgnames "$srcinfo") || return 1
  text_lines pkgnames "$text"
  for pkgname in "${pkgnames[@]}"; do
    python=$(pkgname_has_python "$srcinfo" "$pkgname") || return 1
    ruby=$(pkgname_has_ruby "$srcinfo" "$pkgname") || return 1
    if { [[ -n "$python" ]] && ! _requires_off "$1" python; } ||
      { [[ -n "$ruby" ]] && ! _requires_off "$1" ruby; }; then
      echo yes
      return 0
    fi
  done
  echo no
}

# Print a line of the name and python or ruby for each package file of $@ whose AUR depends hold that
# language and whose YAML names no source of its requirements; fail when the AUR cannot be read
requirements_missing() {
  local list name needed file stem python ruby srcinfo pkgname has_python has_ruby text row rc=0
  local -a regular=() names=() rows pkgnames
  local -A files=() python_of=() ruby_of=()
  list=$(download_temp) || return 1
  for file in "$@"; do
    [[ ! -f "$file" || -L "$file" ]] || regular+=("$file")
  done
  # One yq call reads the names of all packages; a name that differs from its file names none
  text=$(package_rows '[filename, .name // ""] | map(tostring) | join("\t")' "${regular[@]}") || return 1
  text_lines rows "$text"
  for row in "${rows[@]}"; do
    IFS=$'\t' read -r file name <<<"$row"
    stem=${file##*/}
    [[ "$name" == "${stem%.yml}" ]] || continue
    is_package_name "$name" || continue
    files[$name]=$file
    printf '%s\n' "$name"
  done >"$list"
  # Without names the AUR has nothing to screen
  if [[ ! -s "$list" ]]; then
    rm -f -- "$list"
    return 0
  fi
  needed=$(aur_screen "$list") || rc=$?
  rm -f -- "$list"
  ((rc == 0)) || return 1
  needed=$(LC_ALL=C sort <<<"$needed") || return 1
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    file=${files[$name]}
    python=1 ruby=1
    ! python_keyed "$file" || python=""
    ! ruby_keyed "$file" || ruby=""
    [[ -n "$python$ruby" ]] || continue
    names+=("$name")
    python_of[$name]=$python ruby_of[$name]=$ruby
  done <<<"$needed"
  aur_srcinfo_each "${names[@]}" || return 1
  for name in "${names[@]}"; do
    python=${python_of[$name]} ruby=${ruby_of[$name]}
    rc=0
    srcinfo=$(aur_srcinfo "$name") || rc=$?
    ((rc != 3)) || continue
    ((rc == 0)) || return 1
    has_python="" has_ruby=""
    text=$(srcinfo_pkgnames "$srcinfo") || return 1
    text_lines pkgnames "$text"
    for pkgname in "${pkgnames[@]}"; do
      [[ -z "$python" ]] || has_python+=$(pkgname_has_python "$srcinfo" "$pkgname") || return 1
      [[ -z "$ruby" ]] || has_ruby+=$(pkgname_has_ruby "$srcinfo" "$pkgname") || return 1
    done
    [[ -z "$has_python" ]] || printf '%s\tpython\n' "$name"
    [[ -z "$has_ruby" ]] || printf '%s\truby\n' "$name"
  done
}

# Succeed when the requires rules can read the requirements of package file $1 at its current version, as
# the check of a new version reads them; fail with the message of that check otherwise
requires_check() {
  local rc=0
  if [[ -n "${AURTOMATOR_RUN_CACHE:-}" ]]; then
    _requires_check "$1"
    return
  fi
  local -x AURTOMATOR_RUN_CACHE
  AURTOMATOR_RUN_CACHE=$(mktemp -d) || return 1
  _requires_check "$1" || rc=$?
  rm -rf "$AURTOMATOR_RUN_CACHE"
  return "$rc"
}

_requires_check() {
  local file=$1 latest rc=0
  PY_STATE=""
  latest=$(requires_version "$file") || rc=$?
  ((rc != 3)) || return 0
  ((rc == 0)) || return 1
  _requires_state || return 1
  # python.pyproject reads the requirements in _requires_state
  if [[ "$PY_STATE" == ready && -z "$PY_HEADERS" ]]; then
    pypi_metadata "$PY_PROJECT" "$PY_VERSION" >/dev/null || return 1
  fi
  if [[ "$RB_STATE" == ready ]]; then
    gem_release "$RB_GEM" "$RB_VERSION" || return 1
  fi
}

# Print the version of package file $1 whose requirements requires_check reads: current, or pkgver of
# its AUR .SRCINFO; exit 3 when the AUR lacks the package
requires_version() {
  local version name srcinfo rc=0
  version=$(pkg_get "$1" '.current // ""') || return 1
  if [[ -z "$version" ]]; then
    name=$(package_name "$1") || return 1
    srcinfo=$(aur_srcinfo "$name") || rc=$?
    ((rc == 0 || rc == 3)) || rc=1
    ((rc == 0)) || return "$rc"
    version=$(srcinfo_pkgver "$srcinfo") || return 1
  fi
  printf '%s\n' "$version"
}

# Print the lines of the requires rules of package file $1 at the version that requires_check reads, as
# fired_alerts prints them, in run cache AURTOMATOR_RUN_CACHE; exit 4 when no rule applies to the package
requires_rules() {
  local version rc=0
  version=$(requires_version "$1") || rc=$?
  ((rc != 3)) || return 4
  ((rc == 0)) || return 1
  fired_alerts "$1" "" "$version" requires || return 1
  [[ "$PY_STATE" == ready || "${RB_STATE:-}" == ready ]] || return 4
}

# Succeed when key $2, python or ruby, of package file $1 is none
_requires_off() {
  local value
  value=$(pkg_get "$1" ".$2 | select(tag == \"!!str\")") || return 1
  [[ "$value" == none ]]
}

# Set REQ_SRCINFO, PY_STATE and RB_STATE once per call of _fired_alerts: a state is ready when the AUR
# .SRCINFO has a pkgname with that language in depends and a source of requirements, none otherwise
_requires_state() {
  local name rc=0 pkgname python="" ruby="" format version text
  local -a pkgnames
  [[ -z "$PY_STATE" ]] || return 0
  PY_STATE=none RB_STATE=none
  name=$(package_name "$file") || return 1
  REQ_SRCINFO=$(aur_srcinfo "$name") || rc=$?
  ((rc != 3)) || return 0
  ((rc == 0)) || return 1
  text=$(srcinfo_pkgnames "$REQ_SRCINFO") || return 1
  text_lines pkgnames "$text"
  for pkgname in "${pkgnames[@]}"; do
    python+=$(pkgname_has_python "$REQ_SRCINFO" "$pkgname") || return 1
    ruby+=$(pkgname_has_ruby "$REQ_SRCINFO" "$pkgname") || return 1
  done
  [[ -n "$python$ruby" ]] || return 0
  # The check gives the version after pkgver_format, and the sources take the upstream version
  version=$latest
  format=$(pkg_get "$file" '.pkgver_format // ""')
  if [[ -n "$format" ]]; then
    version=$(_unformat_version "$latest" "$format")
    if [[ -z "$version" ]]; then
      log_err "packages/${file##*/}: version $latest does not fit 'pkgver_format' '$format'"
      return 1
    fi
  fi
  if [[ -n "$python" ]]; then
    python_source "$file" "$version" "$REQ_SRCINFO" || return 1
    [[ "$PY_SOURCE" == none ]] || PY_STATE=ready
  fi
  if [[ -n "$ruby" ]]; then
    ruby_source "$file" "$version" || return 1
    [[ "$RB_SOURCE" == none ]] || RB_STATE=ready
  fi
}
